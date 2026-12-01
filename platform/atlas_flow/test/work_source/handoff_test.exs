defmodule AtlasFlow.WorkSource.HandoffTest do
  # IS-Atlas-116/148: a new credential (B) replaces a Runtime's old one (A) only once a poll
  # with B holds every lease A may still hold, so nothing is left that only A could settle,
  # and the Bus has had no link with A's Bus credential for longer than a link reconnects.
  # Until then A is admitted by Flow, Code's Git endpoint and the Bus link, and its reports
  # land; the overlap's end (`previous_until`) refuses A only once it holds no live lease;
  # clearing the previous digests (`--revoke-old`) refuses it at once. Through the listener,
  # on FakeFacts with Dispatch and Delivery; asserted on statuses, digests and stored values.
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
  @until "2026-12-02T12:00:00Z"
  @slot %{"deep_coding" => 1}

  setup do
    dir = Path.join(System.tmp_dir!(), "handoff-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    ctx = L.start(dir)
    FakeFacts.put("clerk", %{"key" => "ada"})
    machinery(%{"credential_sha256" => sha(@old), "bus_credential_sha256" => @bus_old})
    {:ok, wall} = Agent.start_link(fn -> ms("2026-12-01T12:00:00Z") end)
    ctx = Map.put(ctx, :wall, wall)
    registered(ctx)
  end

  defp sha(token), do: Credentials.token_sha256(token)
  defp raw(hex), do: Base.decode16!(hex, case: :lower)
  defp ms(iso), do: iso |> DateTime.from_iso8601() |> elem(1) |> DateTime.to_unix(:millisecond)

  defp machinery(values) do
    FakeFacts.put("machinery", %{
      "key" => @runtime,
      "values" => Map.put(values, "name", @runtime),
      "links" => %{"runs_for" => ["ada"]},
      "version" => 1
    })
  end

  # `atlas runtime install --new-credential`: B, with A overlapping it until `until`.
  defp rotate(ctx, until \\ @until) do
    machinery(%{
      "credential_sha256" => sha(@new),
      "bus_credential_sha256" => @bus_new,
      "previous_credential_sha256" => sha(@old),
      "previous_bus_credential_sha256" => @bus_old,
      "previous_until" => until
    })

    :ok = Registered.refresh(ctx.table)
  end

  # The registered credentials as Flow keeps them, under the name Dispatch asks, read from
  # FakeFacts through the Bus; a second call is a core restart. `opts`: Registered's.
  defp registered(ctx, opts \\ []) do
    if ctx[:table], do: stop_supervised!(Registered)
    wall = fn -> Agent.get(ctx.wall, & &1) end
    start_supervised!({Registered, [ttl: 3_600_000, wall: wall] ++ opts})
    :ok = Registered.refresh()
    router = Router.init([])

    Map.merge(ctx, %{
      table: Registered,
      state: %{credentials: %{}, registered: Registered, router: router}
    })
  end

  defp request(ctx, token, method, path, body \\ nil, headers \\ []) do
    conn = Plug.Test.conn(method, path, body && JSON.encode!(body))

    conn =
      if body,
        do: Plug.Conn.put_req_header(conn, "content-type", "application/json"),
        else: conn

    headers
    |> Enum.reduce(conn, fn {name, value}, conn -> Plug.Conn.put_req_header(conn, name, value) end)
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

  # Task `bin`'s lease, granted to A's poll before the rotation and accepted.
  defp held_by_a(ctx, bin) do
    L.supervised_task(bin, "ada")
    Dispatch.resync()
    {200, %{"leases" => [%{"lease_id" => lease}]}} = poll(ctx, @old, [], @slot)
    assert report(ctx, @old, lease, 1, %{state: :accepted}) == 200
    lease
  end

  defp end_lease(ctx, token, lease) do
    assert report(ctx, token, lease, 2, %{state: :started}) == 200
    ended = L.ended(nil, kind: :failed, reason: "time_limit")
    assert report(ctx, token, lease, 3, ended) == 200
    # Delivery stored it done: the sweep lets Dispatch's lease go.
    :ok = Dispatch.sweep()
  end

  # A admitted by Flow (its poll renews what it holds), Code's Git endpoint and the Bus link.
  defp assert_old_admitted(ctx, holdings) do
    assert {200, %{"lease_lost" => []}} = poll(ctx, @old, holdings)
    assert raw(sha(@old)) in Registered.runtime_digests(ctx.table)[@runtime]
    assert raw(@bus_old) in Registered.bus_digests(ctx.table)[@runtime]
  end

  defp assert_old_refused(ctx) do
    assert {401, _} = poll(ctx, @old, [])
    assert Registered.runtime_digests(ctx.table)[@runtime] == [raw(sha(@new))]
    assert Registered.bus_digests(ctx.table)[@runtime] == [raw(@bus_new)]
  end

  for trigger <- [:validation_request, :second_machine, :holdings_missing_a_lease] do
    test "B's #{trigger} hands nothing off while A holds live leases", ctx do
      first = held_by_a(ctx, "B-1")
      second = held_by_a(ctx, "B-2")
      rotate(ctx)

      case unquote(trigger) do
        # Any request with B that is no poll: here a blob it is not given.
        :validation_request ->
          assert request(ctx, @new, :get, "/v1/leases/#{first}/blobs/#{sha("x")}").status == 404

        # B on another Mac: it holds none of A's leases.
        :second_machine ->
          assert {200, _} = poll(ctx, @new, [])

        :holdings_missing_a_lease ->
          assert {200, _} = poll(ctx, @new, [first])
      end

      assert_old_admitted(ctx, [first, second])
      assert FakeFacts.get("machinery", @runtime)["values"]["handed_off_sha256"] == nil
    end
  end

  test "B claiming A's lease ids read from Facts, without their capabilities, hands nothing off",
       ctx do
    first = held_by_a(ctx, "B-1")
    rotate(ctx)
    # Any linked Runtime reads the lease id in the task fact.
    assert FakeFacts.get("task", "TK-B-1-1")["values"]["lease_id"] == first
    assert {200, _} = poll(ctx, @new, [%{lease_id: first, state: :running}])
    assert_old_admitted(ctx, [first])
    assert FakeFacts.get("machinery", @runtime)["values"]["handed_off_sha256"] == nil
  end

  test "A's held leases settle with A; a B poll holding every live lease hands off, durably",
       ctx do
    first = held_by_a(ctx, "B-1")
    second = held_by_a(ctx, "B-2")
    rotate(ctx)
    assert {200, _} = poll(ctx, @new, [second])
    assert_old_admitted(ctx, [first, second])

    # A's in-flight ended report lands; then B, restarted with A's records, holds the rest.
    end_lease(ctx, @old, first)
    assert {200, %{"lease_lost" => []}} = poll(ctx, @new, [second])

    assert FakeFacts.get("machinery", @runtime)["values"]["handed_off_sha256"] == sha(@new)
    assert_old_refused(ctx)

    # B settles what it took over; a core restart reads the handoff from Facts.
    end_lease(ctx, @new, second)
    ctx = registered(ctx)
    assert_old_refused(ctx)
    assert {200, _} = poll(ctx, @new, [])
  end

  test "while the handoff cannot be recorded B is admitted and A keeps its overlap", ctx do
    lease = held_by_a(ctx, "B-1")
    rotate(ctx)
    :ok = GenServer.call(FakeFacts, {:refuse_write, "machinery", @runtime})

    assert {200, %{"lease_lost" => []}} = poll(ctx, @new, [lease])
    assert_old_admitted(ctx, [lease])

    :ok = GenServer.call(FakeFacts, {:allow_write, "machinery", @runtime})
    assert {200, _} = poll(ctx, @new, [lease])
    assert_old_refused(ctx)
  end

  test "during the overlap the old credential is granted no new work; the new one is", ctx do
    lease = held_by_a(ctx, "B-1")
    rotate(ctx)
    L.supervised_task("B-2", "ada")
    Dispatch.resync()

    assert {200, %{"leases" => []}} = poll(ctx, @old, [lease], @slot)
    assert {200, %{"leases" => [%{"lease_id" => _}]}} = poll(ctx, @new, [], @slot)
    assert_old_admitted(ctx, [lease])
  end

  test "A's poll held open since before the rotation is granted nothing, and the handoff answers it",
       ctx do
    :ok = stop_supervised(Dispatch)
    L.start_dispatch(ctx.clock, poll_wait: 25_000)

    held = Task.async(fn -> poll(ctx, @old, [], @slot) end)

    AtlasTestAwait.until(fn -> Map.has_key?(:sys.get_state(Dispatch).parked, @runtime) end,
      wake: {:trace, Dispatch}
    )

    rotate(ctx)
    L.supervised_task("B-1", "ada")
    Dispatch.ready("TK-B-1-1")
    :sys.get_state(Dispatch)

    # A holds no lease: B's poll hands off, and A's held poll is answered empty.
    assert {200, %{"leases" => []}} = poll(ctx, @new, [])
    assert {200, %{"leases" => []}} = Task.await(held)
    assert_old_refused(ctx)
    assert {200, %{"leases" => [%{"lease_id" => _}]}} = poll(ctx, @new, [], @slot)
  end

  test "past previous_until A stays admitted while it holds a live lease, and only then",
       ctx do
    lease = held_by_a(ctx, "B-1")
    rotate(ctx)
    Agent.update(ctx.wall, fn _ -> ms(@until) end)
    assert_old_admitted(ctx, [lease])

    end_lease(ctx, @old, lease)
    assert_old_refused(ctx)

    # New work for B does not revive A.
    L.supervised_task("B-2", "ada")
    Dispatch.resync()
    assert {200, %{"leases" => [%{"lease_id" => _}]}} = poll(ctx, @new, [], @slot)
    assert_old_refused(ctx)
  end

  test "clearing the previous digests (--revoke-old) refuses A at once, live lease or not",
       ctx do
    lease = held_by_a(ctx, "B-1")
    rotate(ctx)
    assert_old_admitted(ctx, [lease])

    machinery(%{"credential_sha256" => sha(@new), "bus_credential_sha256" => @bus_new})
    :ok = Registered.refresh(ctx.table)
    assert_old_refused(ctx)
  end

  # Whether A's Bus link is gone, as the link server answers it (`presence`); each question is
  # sent to the test.
  defp with_presence(ctx, answer) do
    test = self()

    registered(ctx,
      presence: fn machine, digests ->
        send(test, {:presence, machine, digests})
        answer.()
      end
    )
  end

  test "while A's Bus link is there, or was within its reconnect grace, no poll hands off",
       ctx do
    {:ok, gone} = Agent.start_link(fn -> false end)
    ctx = with_presence(ctx, fn -> Agent.get(gone, & &1) end)
    lease = held_by_a(ctx, "B-1")
    rotate(ctx)
    end_lease(ctx, @old, lease)

    # A holds no lease, but its process may still report over its link: B's poll (from this
    # machine or another) hands nothing off.
    assert {200, _} = poll(ctx, @new, [])
    assert_received {:presence, @runtime, [old_bus]}
    assert old_bus == raw(@bus_old)
    assert Registered.hand_off(ctx.table, @runtime, sha(@new)) == {:error, :old_link}
    assert_old_admitted(ctx, [])
    assert FakeFacts.get("machinery", @runtime)["values"]["handed_off_sha256"] == nil

    # A's link gone past its grace: the next such poll hands off.
    Agent.update(gone, fn _ -> true end)
    assert {200, _} = poll(ctx, @new, [])
    assert FakeFacts.get("machinery", @runtime)["values"]["handed_off_sha256"] == sha(@new)
    assert_old_refused(ctx)
  end

  # A turn of the Runtime's in Facts (`running` until `lease_until`), as its Lifecycle
  # reports native turns over its Bus link.
  defp native_turn(state, lease_until) do
    FakeFacts.put("turn", %{
      "key" => "TU-#{@runtime}-native",
      "values" => %{"machine" => @runtime, "state" => state, "lease_until" => lease_until}
    })
  end

  test "a partitioned A's unsettled native turn holds the handoff off, and the deadline too",
       ctx do
    ctx = with_presence(ctx, fn -> true end)
    # A runs a native turn, then loses its link (partitioned for longer than the grace); it
    # holds no lease. B's poll from elsewhere must not retire A: it may still report the turn.
    native_turn("running", "2026-12-02T13:00:00Z")
    rotate(ctx)
    assert {200, _} = poll(ctx, @new, [])
    assert Registered.hand_off(ctx.table, @runtime, sha(@new)) == {:error, :turns}
    assert FakeFacts.get("machinery", @runtime)["values"]["handed_off_sha256"] == nil
    assert_old_admitted(ctx, [])

    # Past previous_until, no lease, no link: still admitted while the turn is unsettled.
    Agent.update(ctx.wall, fn _ -> ms(@until) end)
    :ok = Registered.refresh(ctx.table)
    assert_old_admitted(ctx, [])

    # The turn ended (A reported it): the next B poll hands off.
    Agent.update(ctx.wall, fn _ -> ms("2026-12-01T12:00:00Z") end)
    native_turn("ended", nil)
    :ok = Registered.refresh(ctx.table)
    assert {200, _} = poll(ctx, @new, [])
    assert FakeFacts.get("machinery", @runtime)["values"]["handed_off_sha256"] == sha(@new)
    assert_old_refused(ctx)
  end

  for {what, answer} <- [
        raise: quote(do: fn -> raise "the link server is down" end),
        exit: quote(do: fn -> exit(:noproc) end),
        no_boolean: quote(do: fn -> :unknown end)
      ] do
    test "when the link server cannot tell (#{what}) nothing is handed off", ctx do
      ctx = with_presence(ctx, unquote(answer))
      rotate(ctx)
      assert {200, _} = poll(ctx, @new, [])
      assert_received {:presence, @runtime, _}
      assert_old_admitted(ctx, [])
      assert FakeFacts.get("machinery", @runtime)["values"]["handed_off_sha256"] == nil
    end
  end

  test "without a replaced Bus credential there is no old link to wait for", ctx do
    ctx = with_presence(ctx, fn -> false end)

    machinery(%{
      "credential_sha256" => sha(@new),
      "bus_credential_sha256" => @bus_old,
      "previous_credential_sha256" => sha(@old),
      "previous_until" => @until
    })

    :ok = Registered.refresh(ctx.table)
    assert {200, _} = poll(ctx, @new, [])
    refute_received {:presence, _, _}
    assert FakeFacts.get("machinery", @runtime)["values"]["handed_off_sha256"] == sha(@new)
    assert {401, _} = poll(ctx, @old, [])
  end
end
