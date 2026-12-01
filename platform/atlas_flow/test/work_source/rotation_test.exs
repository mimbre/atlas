defmodule AtlasFlow.WorkSource.RotationTest.Answers do
  @moduledoc false
  # Whether a credential is current, as Dispatch asks it when it grants: the next answer of
  # a list the test sets (`set/1`), true once it is used up; each question is sent to the test.
  def set(answers, test), do: :persistent_term.put(__MODULE__, {answers, test})

  def current?(runtime, sha) do
    {answers, test} = :persistent_term.get(__MODULE__)
    send(test, {:current?, runtime, sha})

    case answers do
      [answer | rest] ->
        :persistent_term.put(__MODULE__, {rest, test})
        answer

      [] ->
        true
    end
  end
end

defmodule AtlasFlow.WorkSource.RotationTest do
  # IS-Atlas-116/148: a new credential (B) replaces a Runtime's old one (A) while A stays
  # admitted, by Flow, Code's Git endpoint and the Bus link, for as long as the machinery keeps
  # it as the previous one: no poll, lease, time or core restart ends it. Only its supervisor
  # does, by clearing the previous digests (`atlas runtime install --retire-old`, or
  # `--revoke-old`): A is refused from the next read, live lease or not. Through the listener,
  # on FakeFacts with Dispatch and Delivery; asserted on statuses and digests.
  use ExUnit.Case, async: false
  @moduletag :capture_log

  alias AtlasFlow.Backend.{Listener, Router}
  alias AtlasFlow.{Dispatch, FakeFacts}
  alias AtlasFlow.FakeFacts.Leasing, as: L
  alias AtlasFlow.WorkSource.{Credentials, Registered}

  @runtime "new-mac"
  @old "token-of-the-running-runtime"
  @new "token-of-the-restarted-runtime"
  @bus_old Credentials.token_sha256("bus-old")
  @bus_new Credentials.token_sha256("bus-new")
  @slot %{"deep_coding" => 1}

  setup do
    dir = Path.join(System.tmp_dir!(), "rotation-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    ctx = L.start(dir)
    FakeFacts.put("clerk", %{"key" => "ada"})
    machinery(%{"credential_sha256" => sha(@old), "bus_credential_sha256" => @bus_old})
    registered(ctx)
  end

  defp sha(token), do: Credentials.token_sha256(token)
  defp raw(hex), do: Base.decode16!(hex, case: :lower)

  defp machinery(values) do
    FakeFacts.put("machinery", %{
      "key" => @runtime,
      "values" => Map.put(values, "name", @runtime),
      "links" => %{"runs_for" => ["ada"]},
      "version" => 1
    })
  end

  # `atlas runtime install --new-credential`: B, with A kept as the previous one.
  defp rotate(ctx) do
    machinery(%{
      "credential_sha256" => sha(@new),
      "bus_credential_sha256" => @bus_new,
      "previous_credential_sha256" => sha(@old),
      "previous_bus_credential_sha256" => @bus_old
    })

    :ok = Registered.refresh(ctx.table)
  end

  # `--retire-old` (or `--revoke-old`): the previous digests cleared.
  defp retire(ctx) do
    machinery(%{"credential_sha256" => sha(@new), "bus_credential_sha256" => @bus_new})
    :ok = Registered.refresh(ctx.table)
  end

  # The registered credentials as Flow keeps them, read from FakeFacts through the Bus; a
  # second call is a core restart.
  defp registered(ctx) do
    if ctx[:table], do: stop_supervised!(Registered)
    start_supervised!({Registered, ttl: 3_600_000})
    :ok = Registered.refresh()

    Map.merge(ctx, %{
      table: Registered,
      state: %{credentials: %{}, registered: Registered, router: Router.init([])}
    })
  end

  defp request(ctx, token, method, path, body, headers) do
    Plug.Test.conn(method, path, JSON.encode!(body))
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> then(
      &Enum.reduce(headers, &1, fn {k, v}, conn -> Plug.Conn.put_req_header(conn, k, v) end)
    )
    |> Plug.Conn.put_req_header("authorization", "Bearer " <> token)
    |> Listener.call(ctx.state)
  end

  # `{status, body}` of a poll with `token`, by a Runtime that takes lease capabilities.
  defp poll(ctx, token, holdings, offer \\ %{}) do
    body = L.poll_input(@runtime, holdings, offer)
    conn = request(ctx, token, :post, "/v1/poll", body, [{"lease-capabilities", "true"}])
    {conn.status, if(conn.status == 200, do: JSON.decode!(conn.resp_body))}
  end

  # A report presenting the lease's capability (`L.capability/1`, as Dispatch granted it).
  defp report(ctx, token, lease, revision, report) do
    request(
      ctx,
      token,
      :post,
      "/v1/leases/#{lease}/reports",
      %{revision: revision, report: report},
      [{"lease-capability", L.capability(lease)}]
    ).status
  end

  # Task `bin`'s lease, granted to a poll with `token` and accepted.
  defp granted(ctx, token, bin) do
    L.supervised_task(bin, "ada")
    Dispatch.resync()
    {200, %{"leases" => [%{"lease_id" => lease}]}} = poll(ctx, token, [], @slot)
    assert report(ctx, token, lease, 1, %{state: :accepted}) == 200
    lease
  end

  defp end_lease(ctx, token, lease) do
    assert report(ctx, token, lease, 2, %{state: :started}) == 200
    ended = L.ended(nil, kind: :failed, reason: "time_limit")
    assert report(ctx, token, lease, 3, ended) == 200
    :ok = Dispatch.sweep()
  end

  # A admitted by Flow (its poll renews what it holds), Code's Git endpoint and the Bus link.
  defp assert_old_admitted(ctx, holdings) do
    assert {200, %{"lease_lost" => []}} = poll(ctx, @old, holdings)
    assert Registered.runtime_digests(ctx.table)[@runtime] == [raw(sha(@new)), raw(sha(@old))]
    assert Registered.bus_digests(ctx.table)[@runtime] == [raw(@bus_new), raw(@bus_old)]
  end

  defp assert_old_refused(ctx) do
    assert {401, _} = poll(ctx, @old, [])
    assert Registered.runtime_digests(ctx.table)[@runtime] == [raw(sha(@new))]
    assert Registered.bus_digests(ctx.table)[@runtime] == [raw(@bus_new)]
  end

  test "after a rotation A stays admitted, whatever B does, until it is retired", ctx do
    first = granted(ctx, @old, "B-1")
    rotate(ctx)
    assert_old_admitted(ctx, [first])

    # B is admitted and given work; its polls, holding everything there is, end nothing.
    second = granted(ctx, @new, "B-2")
    assert {200, %{"lease_lost" => []}} = poll(ctx, @new, [first, second])
    assert_old_admitted(ctx, [first])

    # A settles what it holds; with nothing left of A's, and after a core restart, A stays.
    end_lease(ctx, @old, first)
    assert {200, _} = poll(ctx, @new, [second])
    ctx = registered(ctx)
    assert_old_admitted(ctx, [])

    # Its supervisor retires A: refused from the next read on, also after a core restart.
    retire(ctx)
    assert_old_refused(ctx)
    assert {200, %{"lease_lost" => []}} = poll(ctx, @new, [second])
    ctx = registered(ctx)
    assert_old_refused(ctx)
  end

  test "during the overlap A settles what it holds but is granted no new work; B is", ctx do
    held = granted(ctx, @old, "B-1")
    rotate(ctx)

    # Work is ready and A offers a slot: nothing for it, and its poll is not held open for it.
    L.supervised_task("B-2", "ada")
    Dispatch.resync()
    assert {200, %{"leases" => [], "lease_lost" => []}} = poll(ctx, @old, [held], @slot)

    # B, offering the same slot, is granted it.
    assert {200, %{"leases" => [%{"lease_id" => _}]}} = poll(ctx, @new, [], @slot)

    # A's own lease still settles with A.
    end_lease(ctx, @old, held)
  end

  # A Task's poll, once Dispatch holds it open.
  defp held_open(ctx, token) do
    held = Task.async(fn -> poll(ctx, token, [], @slot) end)

    AtlasTestAwait.until(
      fn ->
        {:current_stacktrace, stack} = Process.info(held.pid, :current_stacktrace)
        Enum.any?(stack, &match?({:gen, :do_call, _, _}, &1))
      end,
      wake: {:trace, Dispatch}
    )

    held
  end

  for change <- [:rotated, :revoked] do
    test "A's poll held open before its credential was #{change} is granted nothing", ctx do
      :ok = stop_supervised(Dispatch)
      L.start_dispatch(ctx.clock, poll_wait: 25_000)
      held = held_open(ctx, @old)

      case unquote(change) do
        :rotated ->
          rotate(ctx)

        :revoked ->
          machinery(%{"credential_sha256" => sha(@new), "bus_credential_sha256" => @bus_new})
          :ok = Registered.refresh(ctx.table)
      end

      # Work becomes ready while A's poll is held: Dispatch checks A's credential again.
      L.supervised_task("B-1", "ada")
      Dispatch.ready("TK-B-1-1")
      L.advance(ctx, 25)
      assert {200, %{"leases" => []}} = Task.await(held)

      # B's poll is granted it.
      assert {200, %{"leases" => [%{"lease_id" => _}]}} = poll(ctx, @new, [], @slot)
    end
  end

  # The credential replaced while Dispatch grants a poll: after each lease is written to its
  # task fact, before it is disclosed, Dispatch asks again.
  for {what, answers, written} <- [
        {"during the first lease's write", [true, false], 1},
        {"between two grants of one poll", [true, true, false], 2},
        {"before the batch is answered", [true, true, true, false], 2}
      ] do
    test "a credential replaced #{what} is disclosed no lease of the batch", ctx do
      alias AtlasFlow.WorkSource.RotationTest.Answers
      :ok = stop_supervised(Dispatch)
      L.start_dispatch(ctx.clock, registered: Answers)
      Answers.set(unquote(answers), self())
      for bin <- ["B-1", "B-2"], do: L.supervised_task(bin, "ada")
      Dispatch.resync()

      # Nothing of the batch is disclosed: every lease written for it is ended lost.
      assert {200, %{"leases" => []}} = poll(ctx, @old, [], %{"deep_coding" => 2})
      for _ <- unquote(answers), do: assert_received({:current?, @runtime, _})

      undisclosed =
        for bin <- ["B-1", "B-2"],
            fact = FakeFacts.get("task", "TK-#{bin}-1"),
            fact["values"]["lease_end_cause"] == "credential_replaced",
            do: fact["values"]["lease_state"]

      assert undisclosed == List.duplicate("lost", unquote(written))
    end
  end

  test "retiring (or revoking) the previous digests refuses A at once, live lease or not",
       ctx do
    lease = granted(ctx, @old, "B-1")
    rotate(ctx)
    assert_old_admitted(ctx, [lease])

    retire(ctx)
    assert_old_refused(ctx)
    assert report(ctx, @old, lease, 2, %{state: :started}) == 401
  end

  test "a previous credential stands only next to a current one", ctx do
    rotate(ctx)
    assert_old_admitted(ctx, [])

    machinery(%{
      "previous_credential_sha256" => sha(@old),
      "previous_bus_credential_sha256" => @bus_old
    })

    :ok = Registered.refresh(ctx.table)
    assert {401, _} = poll(ctx, @old, [])
    assert {401, _} = poll(ctx, @new, [])
    assert Registered.runtime_digests(ctx.table) == %{}
    assert Registered.bus_digests(ctx.table) == %{}
  end
end
