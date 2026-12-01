defmodule AtlasFlow.WorkSource.RegisteredTest do
  # IS-Atlas-116: a Runtime installed through Control is admitted by the credential
  # registered on its machinery fact (credential_sha256, runs_for), next to the core
  # secret's, without a restart; and its polls show it linked (runtime_build,
  # runtime_incarnation). Asserted on clients, statuses and stored values.
  use ExUnit.Case, async: false
  @moduletag :capture_log

  alias AtlasFlow.Backend.{Listener, Router}
  alias AtlasFlow.{FakeFacts, WorkSource}
  alias AtlasFlow.FakeFacts.Leasing, as: L
  alias AtlasFlow.WorkSource.{Configuration, Credentials, Registered}

  @token "token-of-the-new-mac"
  @sha Credentials.token_sha256(@token)

  defp ms(iso), do: iso |> DateTime.from_iso8601() |> elem(1) |> DateTime.to_unix(:millisecond)

  defp machinery(key, values, links),
    do: %{"key" => key, "values" => values, "links" => links, "version" => 1}

  # Started without the Bus, its timer an hour off: the test reads with refresh/1.
  defp start(read) do
    name = :"registered-#{System.unique_integer([:positive])}"
    start_supervised!({Registered, name: name, read: read, ttl: 3_600_000, endpoint: nil})
    :ok = Registered.refresh(name)
    name
  end

  # A read that answers what the test's process dictionary-free agent holds.
  defp facts_read(agent) do
    fn "machinery", %{"linked" => %{}, "plain" => true} ->
      case Agent.get(agent, & &1) do
        :down -> %{"error" => "unavailable"}
        facts -> %{"facts" => facts}
      end
    end
  end

  test "a machinery with a credential digest and one supervisor is a credential" do
    facts = [
      machinery("new-mac", %{"name" => "new-mac", "credential_sha256" => @sha}, %{
        "runs_for" => ["ada"]
      }),
      # No supervisor, a malformed digest, or none at all: no credential.
      machinery("orphan", %{"credential_sha256" => @sha}, %{}),
      machinery("upper", %{"credential_sha256" => String.upcase(@sha)}, %{"runs_for" => ["ada"]}),
      machinery("mini", %{"name" => "mini"}, %{"runs_for" => ["ada"]})
    ]

    assert Registered.from_facts(facts) == %{
             "new-mac" => %{holder: "ada", token_sha256: @sha}
           }
  end

  test "a machinery's Bus link digest is its own: read with the credentials, under the same rules" do
    bus = Credentials.token_sha256("bus-token-of-the-new-mac")

    {:ok, agent} =
      Agent.start_link(fn ->
        [
          machinery("new-mac", %{"credential_sha256" => @sha, "bus_credential_sha256" => bus}, %{
            "runs_for" => ["ada"]
          }),
          # A Bus digest alone is no work source credential, and the other way round.
          machinery("bus-only", %{"bus_credential_sha256" => bus}, %{"runs_for" => ["ada"]}),
          machinery("source-only", %{"credential_sha256" => @sha}, %{"runs_for" => ["ada"]}),
          # No supervisor or a malformed digest: none.
          machinery("orphan", %{"bus_credential_sha256" => bus}, %{}),
          machinery("upper", %{"bus_credential_sha256" => String.upcase(bus)}, %{
            "runs_for" => ["ada"]
          }),
          # The work source's secret names mini: that is no word about its Bus link, whose
          # own secret wins in the link server.
          machinery("mini", %{"bus_credential_sha256" => bus}, %{"runs_for" => ["ada"]})
        ]
      end)

    {:ok, clock} = Agent.start_link(fn -> 0 end)
    name = :"registered-#{System.unique_integer([:positive])}"

    start_supervised!(
      {Registered,
       name: name,
       read: facts_read(agent),
       ttl: 3_600_000,
       max_age: 30_000,
       exclude: ["mini"],
       clock: fn -> Agent.get(clock, & &1) end,
       endpoint: nil}
    )

    :ok = Registered.refresh(name)
    raw = Base.decode16!(bus, case: :lower)

    assert Registered.bus_digests(name) == %{
             "new-mac" => [raw],
             "bus-only" => [raw],
             "mini" => [raw]
           }

    assert Map.keys(Registered.credentials(name)) |> Enum.sort() == ["new-mac", "source-only"]

    # Cleared in Facts: gone at the next read.
    Agent.update(agent, fn _ ->
      [machinery("new-mac", %{"bus_credential_sha256" => ""}, %{"runs_for" => ["ada"]})]
    end)

    :ok = Registered.refresh(name)
    assert Registered.bus_digests(name) == %{}

    # While Facts is down they expire with the credentials, max_age after the last read.
    Agent.update(agent, fn _ ->
      [machinery("new-mac", %{"bus_credential_sha256" => bus}, %{"runs_for" => ["ada"]})]
    end)

    :ok = Registered.refresh(name)
    Agent.update(agent, fn _ -> :down end)
    Agent.update(clock, &(&1 + 30_000))
    :ok = Registered.refresh(name)
    assert Registered.bus_digests(name) == %{"new-mac" => [raw]}
    Agent.update(clock, &(&1 + 1))
    assert Registered.bus_digests(name) == %{}
  end

  test "without its table there are no Bus digests" do
    assert Registered.bus_digests(:"no-such-table-#{System.unique_integer([:positive])}") == %{}
  end

  test "read when it starts and on each refresh, never by a caller; while Facts is down the last ones stay" do
    {:ok, agent} = Agent.start_link(fn -> [] end)
    test = self()

    read = fn kind, content ->
      send(test, {:read, self()})
      facts_read(agent).(kind, content)
    end

    name = start(read)
    server = Process.whereis(name)
    assert_received {:read, ^server}
    assert_received {:read, ^server}
    assert Registered.credentials(name) == %{}

    # Registered meanwhile: seen at the next read, not before; a caller does not read.
    Agent.update(agent, fn _ ->
      [machinery("new-mac", %{"credential_sha256" => @sha}, %{"runs_for" => ["ada"]})]
    end)

    assert Registered.credentials(name) == %{}
    refute_received {:read, _}
    :ok = Registered.refresh(name)
    assert_received {:read, ^server}
    assert %{"new-mac" => %{holder: "ada"}} = Registered.credentials(name)
    assert Registered.runtime_digests(name) == %{"new-mac" => [:crypto.hash(:sha256, @token)]}

    Agent.update(agent, fn _ -> :down end)
    :ok = Registered.refresh(name)
    assert %{"new-mac" => _} = Registered.credentials(name)

    # Cleared: turned away at the next read.
    Agent.update(agent, fn _ -> [] end)
    :ok = Registered.refresh(name)
    assert Registered.credentials(name) == %{}
  end

  test "its timer reads again every ttl" do
    test = self()
    read = fn _kind, _content -> send(test, :read) && %{"facts" => []} end
    name = :"registered-#{System.unique_integer([:positive])}"
    start_supervised!({Registered, name: name, read: read, ttl: 20, endpoint: nil})

    for _ <- 1..3, do: assert_receive(:read)
  end

  test "a revocation it cannot read is honoured after max_age: during a Facts outage none stay" do
    {:ok, agent} =
      Agent.start_link(fn ->
        [machinery("new-mac", %{"credential_sha256" => @sha}, %{"runs_for" => ["ada"]})]
      end)

    {:ok, clock} = Agent.start_link(fn -> 0 end)
    pass = fn ms -> Agent.update(clock, &(&1 + ms)) end
    name = :"registered-#{System.unique_integer([:positive])}"

    start_supervised!(
      {Registered,
       name: name,
       read: facts_read(agent),
       ttl: 3_600_000,
       max_age: 30_000,
       clock: fn -> Agent.get(clock, & &1) end,
       endpoint: nil}
    )

    :ok = Registered.refresh(name)
    assert %{"new-mac" => _} = Registered.credentials(name)

    # The digest is cleared in Facts, but Facts stops answering before the next read.
    Agent.update(agent, fn _ -> :down end)
    pass.(10_000)
    :ok = Registered.refresh(name)
    assert %{"new-mac" => _} = Registered.credentials(name)
    pass.(20_000)
    assert %{"new-mac" => _} = Registered.credentials(name)

    # Past max_age since the last read: none, for Flow and Code alike, however long it lasts.
    pass.(1)
    assert Registered.credentials(name) == %{}
    assert Registered.runtime_digests(name) == %{}
    pass.(3_600_000)
    :ok = Registered.refresh(name)
    assert Registered.credentials(name) == %{}

    # Facts answers again, with the digest cleared: still none.
    Agent.update(agent, fn _ ->
      [machinery("new-mac", %{"credential_sha256" => ""}, %{"runs_for" => ["ada"]})]
    end)

    :ok = Registered.refresh(name)
    assert Registered.credentials(name) == %{}
  end

  test "a machinery the core secret names is no registered credential, for Flow or Code" do
    {:ok, agent} =
      Agent.start_link(fn ->
        [
          machinery("mini", %{"credential_sha256" => @sha}, %{"runs_for" => ["ada"]}),
          machinery("new-mac", %{"credential_sha256" => Credentials.token_sha256("other")}, %{
            "runs_for" => ["ada"]
          })
        ]
      end)

    name = :"registered-#{System.unique_integer([:positive])}"

    start_supervised!(
      {Registered,
       name: name, read: facts_read(agent), ttl: 3_600_000, exclude: ["mini"], endpoint: nil}
    )

    :ok = Registered.refresh(name)
    assert Map.keys(Registered.credentials(name)) == ["new-mac"]
    assert Registered.runtime_digests(name) == %{"new-mac" => [:crypto.hash(:sha256, "other")]}
  end

  test "by default it excludes the Runtime ids of the core secret" do
    env = "REGISTERED_TEST_CREDENTIALS_#{System.unique_integer([:positive])}"
    old = Application.get_env(:atlas_flow, :work_source)
    Application.put_env(:atlas_flow, :work_source, credentials_env: env)
    System.put_env(env, JSON.encode!(%{"mini" => %{"holder" => "bea", "token_sha256" => @sha}}))

    on_exit(fn ->
      System.delete_env(env)

      if old,
        do: Application.put_env(:atlas_flow, :work_source, old),
        else: Application.delete_env(:atlas_flow, :work_source)
    end)

    {:ok, agent} =
      Agent.start_link(fn ->
        [machinery("mini", %{"credential_sha256" => @sha}, %{"runs_for" => ["ada"]})]
      end)

    name = :"registered-#{System.unique_integer([:positive])}"

    start_supervised!(
      {Registered, name: name, read: facts_read(agent), ttl: 3_600_000, endpoint: nil}
    )

    :ok = Registered.refresh(name)
    assert Registered.credentials(name) == %{}
    assert Registered.runtime_digests(name) == %{}
  end

  test "without its table there are none" do
    assert Registered.credentials(:no_such_table) == %{}
    assert Registered.runtime_digests(:no_such_table) == %{}
  end

  describe "the listener" do
    defmodule Source do
      @moduledoc "Tells the test who polled."
      def poll(client, _input, opts) do
        send(opts[:test], {:poll, client})

        {:polled,
         %{leases: [], cancel: [], lease_lost: [], timing: %{lease_ttl: 900, poll_max: 25}}}
      end
    end

    defp poll(state, token) do
      body = JSON.encode!(%{"runtime_id" => "x", "offer" => %{}, "holdings" => []})

      Plug.Test.conn(:post, "/v1/poll", body)
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> token)
      |> Listener.call(state)
    end

    test "a token the secret does not know is looked up among the registered ones" do
      {:ok, agent} =
        Agent.start_link(fn ->
          [machinery("new-mac", %{"credential_sha256" => @sha}, %{"runs_for" => ["ada"]})]
        end)

      name = start(facts_read(agent))
      static = %{"mini" => %{holder: "bea", token_sha256: Credentials.token_sha256("tok-mini")}}
      router = Router.init(source: Source, source_opts: [test: self()])
      state = %{credentials: static, registered: name, router: router}

      poll(state, @token)
      assert_received {:poll, {"new-mac", "ada"}}

      poll(state, "tok-mini")
      assert_received {:poll, {"mini", "bea"}}

      assert poll(state, "someone-else").status == 401
      refute_received {:poll, _}

      # Without the registered table only the secret's are admitted.
      assert poll(%{state | registered: nil}, @token).status == 401
    end

    test "a new credential overlaps the old one until the Runtime uses it, or until previous_until" do
      new = "token-of-the-restarted-mac"
      bus_old = Credentials.token_sha256("bus-old")
      bus_new = Credentials.token_sha256("bus-new")
      new_sha = Credentials.token_sha256(new)

      # Facts as the test keeps it: the machinery, and Flow's handoff written into it.
      overlap = fn until, handed_off ->
        [
          machinery(
            "new-mac",
            %{
              "credential_sha256" => new_sha,
              "bus_credential_sha256" => bus_new,
              "previous_credential_sha256" => @sha,
              "previous_bus_credential_sha256" => bus_old,
              "previous_until" => until,
              "handed_off_sha256" => handed_off
            },
            %{"runs_for" => ["ada"]}
          )
        ]
      end

      {:ok, agent} = Agent.start_link(fn -> overlap.("2026-12-02T12:00:00Z", nil) end)
      {:ok, wall} = Agent.start_link(fn -> ms("2026-12-01T12:00:00Z") end)
      {:ok, facts_up} = Agent.start_link(fn -> true end)
      test = self()

      hand_off = fn runtime, sha ->
        send(test, {:hand_off, runtime})

        if Agent.get(facts_up, & &1) do
          Agent.update(agent, fn _ -> overlap.("2026-12-02T12:00:00Z", sha) end)
          :ok
        else
          :error
        end
      end

      registered = fn ->
        name = :"registered-#{System.unique_integer([:positive])}"

        start_supervised!(
          {Registered,
           name: name,
           read: facts_read(agent),
           ttl: 3_600_000,
           wall: fn -> Agent.get(wall, & &1) end,
           hand_off: hand_off,
           endpoint: nil},
          id: name
        )

        :ok = Registered.refresh(name)
        name
      end

      name = registered.()
      router = Router.init(source: Source, source_opts: [test: self()])
      state = %{credentials: %{}, registered: name, router: router}
      raw = &Base.decode16!(&1, case: :lower)

      # The running Runtime still holds the old ones: admitted, for Flow, Code and the Bus.
      poll(state, @token)
      assert_received {:poll, {"new-mac", "ada"}}

      assert Enum.sort(Registered.runtime_digests(name)["new-mac"]) ==
               Enum.sort([raw.(new_sha), raw.(@sha)])

      assert Enum.sort(Registered.bus_digests(name)["new-mac"]) ==
               Enum.sort([raw.(bus_new), raw.(bus_old)])

      # The new credential while Facts cannot record the handoff: refused, nothing changes.
      Agent.update(facts_up, fn _ -> false end)
      assert poll(state, new).status == 401
      assert_received {:hand_off, "new-mac"}
      poll(state, @token)
      assert_received {:poll, {"new-mac", "ada"}}

      # Recorded: the handoff, after which the old ones are refused everywhere.
      Agent.update(facts_up, fn _ -> true end)
      poll(state, new)
      assert_received {:hand_off, "new-mac"}
      assert_received {:poll, {"new-mac", "ada"}}
      assert poll(state, @token).status == 401
      refute_received {:poll, _}
      assert Registered.runtime_digests(name)["new-mac"] == [raw.(new_sha)]
      assert Registered.bus_digests(name)["new-mac"] == [raw.(bus_new)]

      # A core restart (a new table reading Facts): the old ones stay refused.
      restarted = registered.()
      assert poll(%{state | registered: restarted}, @token).status == 401
      assert Registered.bus_digests(restarted)["new-mac"] == [raw.(bus_new)]
      refute_received {:hand_off, _}

      # Without a handoff the old ones end at previous_until.
      Agent.update(agent, fn _ -> overlap.("2026-12-02T12:00:00Z", nil) end)
      other = registered.()
      state = %{state | registered: other}
      poll(state, @token)
      assert_received {:poll, {"new-mac", "ada"}}
      Agent.update(wall, fn _ -> ms("2026-12-02T12:00:00Z") end)
      assert poll(state, @token).status == 401
      assert Registered.bus_digests(other)["new-mac"] == [raw.(bus_new)]

      # A malformed previous_until is no overlap.
      Agent.update(agent, fn _ -> overlap.("tomorrow", nil) end)
      Agent.update(wall, fn _ -> ms("2026-12-01T12:00:00Z") end)
      :ok = Registered.refresh(other)
      assert poll(state, @token).status == 401
    end

    test "a registration for a Runtime id the secret names is never taken" do
      {:ok, agent} =
        Agent.start_link(fn ->
          [machinery("mini", %{"credential_sha256" => @sha}, %{"runs_for" => ["ada"]})]
        end)

      name = start(facts_read(agent))
      static = %{"mini" => %{holder: "bea", token_sha256: Credentials.token_sha256("tok-mini")}}
      router = Router.init(source: Source, source_opts: [test: self()])
      state = %{credentials: static, registered: name, router: router}

      assert poll(state, @token).status == 401
      refute_received {:poll, _}

      poll(state, "tok-mini")
      assert_received {:poll, {"mini", "bea"}}
    end
  end

  describe "linked" do
    setup do
      dir = Path.join(System.tmp_dir!(), "registered-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(dir) end)
      L.start(dir)
    end

    test "a poll records the build and incarnation it came from, once each change" do
      FakeFacts.put(Configuration.kind(), %{
        "key" => "new-mac",
        "values" => %{"name" => "new-mac", "credential_sha256" => @sha},
        "version" => 1
      })

      input = L.poll_input("new-mac")
      {:polled, _} = WorkSource.poll({"new-mac", "ada"}, input)
      values = FakeFacts.get(Configuration.kind(), "new-mac")["values"]

      assert %{
               "runtime_build" => "test",
               "runtime_incarnation" => "inc-1",
               "applied_version" => 1
             } =
               values

      version = FakeFacts.get(Configuration.kind(), "new-mac")["version"]
      {:polled, _} = WorkSource.poll({"new-mac", "ada"}, input)
      assert FakeFacts.get(Configuration.kind(), "new-mac")["version"] == version

      {:polled, _} = WorkSource.poll({"new-mac", "ada"}, %{input | incarnation: "inc-2"})

      assert FakeFacts.get(Configuration.kind(), "new-mac")["values"]["runtime_incarnation"] ==
               "inc-2"
    end
  end
end
