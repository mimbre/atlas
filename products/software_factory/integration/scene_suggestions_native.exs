# From products/software_factory: MIX_ENV=test ATLAS_E2E_RELA_BIN=/path/to/pinned/rela-bin mix run integration/scene_suggestions_native.exs
# Owns a localhost SQLite Rela and temporary Facts data. FakeCode supplies only the agent's
# deterministic result commits; all model, Flow, Facts, assignments and persistence are real.
ExUnit.start(seed: 0)

defmodule SceneSuggestionsNativeTest do
  use ExUnit.Case, async: false

  alias AtlasBus.Envelope
  alias AtlasFacts.Rela
  alias AtlasFlow.{Bases, Delivery, Dispatch, Engine, FakeCode, ManualClock, Talk, WorkSource}
  alias AtlasFlow.FakeFacts.Leasing
  alias AtlasFlow.Runs.Store
  alias AtlasFlow.WorkSource.Translate

  @moduletag :tmp_dir
  @root Path.expand("../../..", __DIR__)
  @repo "github.com/mimbre/atlas"
  @now ~U[2026-11-25 09:00:00Z]
  @actors %{"decider" => "ada"}

  setup %{tmp_dir: dir} do
    bin = System.fetch_env!("ATLAS_E2E_RELA_BIN")
    project = Path.join(dir, "rela")
    File.mkdir_p!(project)

    for name <- ["schema.yaml", "data-entry.yaml", "modules", "compositions"] do
      File.cp_r!(
        Path.join([@root, "products/software_factory/model/targets/rela", name]),
        Path.join(project, name)
      )
    end

    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)

    server =
      Port.open({:spawn_executable, Path.join(Path.expand(bin), "rela-server-headless-sqlite")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["-project", project, "-bind", "127.0.0.1", "-port", to_string(port), "-quiet"]
      ])

    {:os_pid, pid} = Port.info(server, :os_pid)

    on_exit(fn ->
      if Port.info(server) do
        System.cmd("/bin/kill", ["-TERM", to_string(pid)], stderr_to_stdout: true)

        receive do
          {^server, {:exit_status, _}} -> :ok
        after
          5_000 ->
            System.cmd("/bin/kill", ["-KILL", to_string(pid)], stderr_to_stdout: true)
            if Port.info(server), do: Port.close(server)
        end
      end
    end)

    rela = {Rela.Http, "http://127.0.0.1:#{port}/api/v1"}
    wait_rela(rela, 200)
    Application.put_env(:atlas_bus, :store, "scene-native-#{System.unique_integer([:positive])}")
    Application.put_env(:atlas, :actors, @actors)
    clock = start_supervised!({ManualClock, @now})
    clock_ref = {ManualClock, clock}

    start_supervised!(
      {AtlasFacts.Server,
       rela: rela,
       data_dir: Path.join(dir, "facts"),
       model: Model.AtlasEyra,
       flow_input_clock: fn -> ManualClock.now(clock) end}
    )

    :ok = AtlasBus.attach("control/session-scene-native")
    assert %{"description" => description} = Talk.read("_description", %{})
    assert Map.take(description, ~w(entities relations types)) == Model.AtlasEyra.rela_schema()

    code = start_supervised!({FakeCode, %{}})
    FakeCode.put(code, @repo, "develop", "base", %{"README.md" => "# Base\n"})
    start_supervised!({Bases, client: FakeCode.client(code), clock: clock_ref})

    start_supervised!(
      {Dispatch,
       model: Model.AtlasEyra,
       actors: @actors,
       clock: clock_ref,
       poll_wait: 0,
       sweep_ms: nil,
       resync_ms: nil}
    )

    engine =
      start_supervised!(
        {Engine, model: Model.AtlasEyra, environment: :test, actors: @actors, clock: clock_ref}
      )

    start_supervised!(
      {Delivery,
       model: Model.AtlasEyra,
       actors: @actors,
       clock: clock_ref,
       engine: engine,
       settle: FakeCode.settler(code)}
    )

    put("person", %{"op" => "create", "key" => "ada", "values" => %{"name" => "Ada"}})

    put("program", %{"op" => "create", "key" => "PG-01", "by" => "ada", "values" => %{"name" => "Program"}})
    put("product", %{"op" => "create", "key" => "PD-01", "by" => "ada", "values" => %{"name" => "Product"}})

    put("project", %{
      "op" => "create",
      "key" => "PJ-01",
      "by" => "ada",
      "values" => %{"name" => "Project", "goal" => "Build the product", "maturity" => "explore"},
      "links" => %{"initiated_by" => ["PG-01"], "project_of" => ["PD-01"]}
    })

    put("agent", %{
      "op" => "create",
      "key" => "coordinator",
      "values" => %{"name" => "Coordinator"}
    })

    put("machinery", %{
      "op" => "create",
      "key" => "mini",
      "by" => "ada",
      "values" => %{"name" => "Mini"}
    })

    %{engine: engine, code: code, runner: AtlasFlow.Model.load(Model.AtlasEyra, :test, @actors)}
  end

  defp wait_rela(rela, n) do
    case Rela.description(rela) do
      {:ok, _} -> :ok
      _ when n > 0 -> Process.sleep(25) && wait_rela(rela, n - 1)
      other -> flunk("private Rela did not start: #{inspect(other)}")
    end
  end

  defp put(kind, content) do
    assert {:stored, _} = Talk.put(kind, content), inspect(content)
  end

  defp fact(kind, key), do: Talk.read(kind, %{"key" => key, "plain" => true})["fact"]

  defp until(engine, check, n \\ 100) do
    Engine.round(engine)

    case check.() do
      {:ok, value} -> value
      _other when n > 0 -> Process.sleep(30) && until(engine, check, n - 1)
      other -> flunk("Flow did not settle: #{inspect(other)}")
    end
  end

  defp run(c, flow, key) do
    case Store.latest(c.runner.config, flow, "scene", key) do
      {:ok, run} -> run
      _ -> nil
    end
  end

  defp scene(c, key) do
    put("scene", %{
      "op" => "create",
      "key" => key,
      "by" => "ada",
      "values" => %{"title" => "Scene #{key}", "description" => "A person uses the system."},
      "links" => %{"produced_by" => ["ada"], "in_project" => ["PJ-01"]}
    })

    design =
      until(c.engine, fn ->
        case run(c, "break_down_scene", key) do
          %{"state" => "break_down"} = r -> {:ok, r}
          other -> other
        end
      end)

    put("flow_input", %{
      "op" => "pickup",
      "by" => "ada",
      "values" => %{"run" => design["key"], "request_id" => Envelope.new("fact", "flow_input").id}
    })

    until(c.engine, fn ->
      case run(c, "break_down_scene", key) do
        %{"supervised_by" => "ada", "pending" => %{"task" => %{"key" => _} = task}} -> {:ok, task}
        other -> other
      end
    end)
  end

  defp answer(_c, key, name, note \\ "") do
    item = fact("scene", key)
    assignment = Talk.read("assignment", %{"key" => "AS-" <> key, "presentation" => true})["fact"]

    assert {:write, answer} =
             Model.AtlasEyra.answer(
               "scene",
               name,
               %{"fact" => item, "parts" => %{"assignment" => assignment}},
               %{key: "ada", kind: "person", assists: nil, decider: "ada"}
             )

    assert {:ok, content, cause} =
             AtlasControl.Answers.change(answer, key, "ada", note, @now, item["version"])

    put("scene", Map.merge(content, %{"by" => "ada", "cause" => cause}))
  end

  defp complete(c, task, title) do
    lease =
      until(c.engine, fn ->
        case WorkSource.poll({"mini", "ada"}, Leasing.poll_input("mini")) do
          {:polled, %{leases: [%{lease_id: lease, work: work}]}} ->
            assert work.work_key == task["key"]
            {:ok, lease}

          other ->
            other
        end
      end)

    FakeCode.put(c.code, @repo, Translate.lease_ref(lease), "result-" <> task["key"], %{
      "README.md" => "# Base\n",
      "use_cases.json" => JSON.encode!([%{"title" => title, "description" => "A real proposal."}])
    })

    for {revision, report} <- [
          {1, %{state: :accepted}},
          {2, %{state: :started}},
          {3, Leasing.ended(nil)}
        ] do
      assert {:recorded, _} =
               WorkSource.report({"mini", "ada"}, %{
                 lease_id: lease,
                 revision: revision,
                 report: report
               })
    end
  end

  defp proposed(c, key) do
    until(c.engine, fn ->
      with %{"state" => "accepting", "pending" => %{"tasks" => tasks, "writes" => []}} = r <-
             run(c, "break_down_scene", key),
           %{"made" => [["use_case", child]]} <- List.last(tasks) do
        {:ok, {r, child}}
      end
    end)
  end

  test "a suggestion after pickup is considered before the accepted proposal builds", c do
    key = "SC-Atlas-901"
    task = scene(c, key)
    answer(c, key, "s", "Let people export")
    assert fact("scene", key)["values"]["suggestions"] =~ "Let people export"
    complete(c, task, "First proposal")
    {_, first} = proposed(c, key)
    assert fact("use_case", first)["links"]["in_scene"] == [key]
    answer(c, key, "a")

    new_design =
      until(c.engine, fn ->
        case run(c, "break_down_scene", key) do
          %{"generation" => generation, "state" => "break_down"} = r when generation > 1 ->
            {:ok, r}

          other ->
            other
        end
      end)

    put("flow_input", %{
      "op" => "pickup",
      "by" => "ada",
      "values" => %{
        "run" => new_design["key"],
        "request_id" => Envelope.new("fact", "flow_input").id
      }
    })

    next =
      until(c.engine, fn ->
        case run(c, "break_down_scene", key) do
          %{
            "generation" => generation,
            "supervised_by" => "ada",
            "pending" => %{"task" => %{"key" => _} = task}
          }
          when generation > 1 ->
            {:ok, task}

          other ->
            other
        end
      end)

    assert next["work"]["instructions"] =~ "Let people export"
    # The next Design is picked up independently before its agent can work.
    complete(c, next, "Export")
    {_, second} = proposed(c, key)
    answer(c, key, "a")

    until(c.engine, fn ->
      case run(c, "accept_scene", key) do
        %{"state" => "building"} = r -> {:ok, r}
        other -> other
      end
    end)

    assert fact("use_case", first)
    assert fact("use_case", second)
    assert fact("scene", key)["values"]["designed_suggestions"] =~ "Let people export"
  end

  test "declining a suggested proposal removes the proposal and its assignment", c do
    key = "SC-Atlas-902"
    task = scene(c, key)
    answer(c, key, "s", "Let people search")
    complete(c, task, "Search")
    {_, child} = proposed(c, key)
    assert fact("use_case", child)["links"]["in_scene"] == [key]
    assert fact("assignment", "AS-" <> child)
    answer(c, key, "n", "Try a different design")

    until(c.engine, fn ->
      case {fact("use_case", child), fact("assignment", "AS-" <> child)} do
        {nil, nil} -> {:ok, :removed}
        other -> other
      end
    end)

    assert fact("scene", key)["values"]["note"] == "Try a different design"
  end

  test "concurrent accept and decline have one outcome", c do
    key = "SC-Atlas-903"
    task = scene(c, key)
    answer(c, key, "s", "Let people export")
    complete(c, task, "Export")
    {design, child} = proposed(c, key)
    item = fact("scene", key)
    assignment = Talk.read("assignment", %{"key" => "AS-" <> key, "presentation" => true})["fact"]
    inputs = %{"fact" => item, "parts" => %{"assignment" => assignment}}
    viewer = %{key: "ada", kind: "person", assists: nil, decider: "ada"}

    writes =
      for {name, note} <- [{"a", ""}, {"n", "Try another design"}] do
        assert {:write, answer} = Model.AtlasEyra.answer("scene", name, inputs, viewer)

        assert {:ok, content, cause} =
                 AtlasControl.Answers.change(answer, key, "ada", note, @now, item["version"])

        Map.merge(content, %{"by" => "ada", "cause" => cause})
      end

    results =
      for {content, index} <- Enum.with_index(writes) do
        Task.async(fn ->
          :ok = AtlasBus.attach("control/session-scene-race-#{index}")
          Talk.put("scene", content)
        end)
      end
      |> Enum.map(&Task.await(&1, 10_000))

    assert Enum.count(results, &match?({:stored, _}, &1)) == 1, inspect(results)

    if match?({:stored, _}, hd(results)) do
      until(c.engine, fn ->
        case fact(c.runner.config["kind"], design["key"]) do
          %{"values" => %{"state" => "broken_down"}} -> {:ok, :accepted}
          other -> other
        end
      end)

      assert fact("use_case", child)
    else
      until(c.engine, fn ->
        case {fact("use_case", child), fact("assignment", "AS-" <> child)} do
          {nil, nil} -> {:ok, :declined}
          other -> other
        end
      end)
    end
  end
end
