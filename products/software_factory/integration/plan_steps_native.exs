# From products/software_factory: MIX_ENV=test ATLAS_E2E_RELA_BIN=/path/to/pinned/rela-bin mix run integration/plan_steps_native.exs
# Owns a localhost SQLite Rela and temporary Facts data. FakeCode supplies only the Plan
# agent's deterministic result commit; the model, Flow, Facts, Dispatch, Control's pages and
# persistence are real. Plan's proposal names what each issue needs first (`after`): the
# issues that need nothing are made at step 1 and are open for you and picked up together;
# the one that needs both waits until both are done.
ExUnit.start(seed: 0)

defmodule PlanStepsNativeTest do
  use ExUnit.Case, async: false

  alias AtlasBus.Envelope
  alias AtlasControl.Pages
  alias AtlasFacts.Rela
  alias AtlasFlow.{Bases, Delivery, Dispatch, Engine, FakeCode, ManualClock, Talk, WorkSource}
  alias AtlasFlow.FakeFacts.Leasing
  alias AtlasFlow.Runs.Store
  alias AtlasFlow.WorkSource.Translate

  @moduletag :tmp_dir
  @root Path.expand("../../..", __DIR__)
  @repo "github.com/mimbre/atlas"
  @now ~U[2026-12-03 09:00:00Z]
  @actors %{"decider" => "ada"}
  @ada %{by: "ada", by_kind: "person", client: "tui"}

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
    Application.put_env(:atlas_bus, :store, "plan-steps-#{System.unique_integer([:positive])}")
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

    :ok = AtlasBus.attach("control/session-plan-steps")
    assert %{"description" => _} = Talk.read("_description", %{})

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

    %{
      engine: engine,
      code: code,
      runner: AtlasFlow.Model.load(Model.AtlasEyra, :test, @actors),
      m: AtlasControl.Model.catalog(Model.AtlasEyra)
    }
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

  defp run(c, flow, kind, key) do
    case Store.latest(c.runner.config, flow, kind, key) do
      {:ok, run} -> run
      _ -> nil
    end
  end

  # A page as Control reads and renders it, its reads asked of Facts.
  defp render(c, route) do
    answers =
      AtlasControl.PageReads.answers(route, c.m, fn kind, content, _budget ->
        Talk.read(kind, content)
      end)

    Pages.render(route, c.m, answers, @ada)
  end

  defp open_for_you(c) do
    page = render(c, {:open_for_you, "ada"})
    list = Enum.find(page.blocks, &(&1["id"] == "list"))
    Enum.sort(for %{"to" => to} <- list["props"]["rows"], do: to)
  end

  defp pick_ups(c, key) do
    page = render(c, {:item, "issue", key})

    for b <- page.blocks,
        action <- (b["props"]["actions"] || []) ++ (b["props"]["answers"] || []),
        %{"to" => to} <- [action],
        match?({:pick_up, _, _, _}, Pages.route(to)),
        do: Pages.route(to)
  end

  defp presented(key),
    do:
      Talk.read("assignment", %{"key" => "AS-" <> key, "presentation" => true})["fact"][
        "presentation"
      ]

  defp pickup(run_key) do
    put("flow_input", %{
      "op" => "pickup",
      "by" => "ada",
      "values" => %{"run" => run_key, "request_id" => Envelope.new("fact", "flow_input").id}
    })
  end

  test "a proposal with `after`: the step-1 issues are picked up together, step 2 waits", c do
    key = "UC-Atlas-901"

    put("use_case", %{
      "op" => "create",
      "key" => key,
      "by" => "ada",
      "values" => %{"title" => "Export", "description" => "A person exports their data."},
      "links" => %{"produced_by" => ["ada"]}
    })

    plan =
      until(c.engine, fn ->
        case run(c, "break_down_use_case", "use_case", key) do
          %{"state" => "break_down"} = r -> {:ok, r}
          other -> other
        end
      end)

    pickup(plan["key"])

    task =
      until(c.engine, fn ->
        case run(c, "break_down_use_case", "use_case", key) do
          %{"supervised_by" => "ada", "pending" => %{"task" => %{"key" => _} = task}} ->
            {:ok, task}

          other ->
            other
        end
      end)

    # Plan's agent is asked what each issue needs first.
    assert task["work"]["instructions"] =~ "its `after`: the places of those in the list"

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

    proposal = [
      %{"title" => "Store exports", "description" => "The data model."},
      %{"title" => "Export button on Mac", "description" => "Against fixtures."},
      %{"title" => "Wire the button to the store", "description" => "Both.", "after" => [1, 2]}
    ]

    FakeCode.put(c.code, @repo, Translate.lease_ref(lease), "result-" <> task["key"], %{
      "README.md" => "# Base\n",
      "issues.json" => JSON.encode!(proposal)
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

    [one, two, three] =
      until(c.engine, fn ->
        with %{"state" => "accepting", "pending" => %{"tasks" => tasks, "writes" => []}} <-
               run(c, "break_down_use_case", "use_case", key),
             %{"made" => [["issue", a], ["issue", b], ["issue", d]]} <- List.last(tasks) do
          {:ok, [a, b, d]}
        end
      end)

    # Flow set each issue's step from its `after`.
    assert Enum.map([one, two, three], &fact("issue", &1)["values"]["order"]) == [1, 1, 2]
    IO.puts("made #{one}, #{two} at step 1 and #{three} at step 2")

    # Each issue's Build run presents its work; the step-1 issues wait for nothing.
    for k <- [one, two, three] do
      until(c.engine, fn ->
        case run(c, "issue", "issue", k) do
          %{"status" => "active"} = r -> {:ok, r}
          other -> other
        end
      end)
    end

    until(c.engine, fn ->
      case Enum.map([one, two, three], &presented(&1)["waiting_for"]) do
        [nil, nil, ^one] -> {:ok, :presented}
        other -> other
      end
    end)

    # Open for you lists both step-1 issues; each offers Pick up; step 2 offers none.
    path = &Pages.path({:item, "issue", &1})
    assert open_for_you(c) == Enum.sort([path.(one), path.(two)])
    assert [{:pick_up, "issue", ^one, _}] = pick_ups(c, one)
    assert [{:pick_up, "issue", ^two, _}] = pick_ups(c, two)
    assert pick_ups(c, three) == []

    # Both picked up at once: Flow takes both.
    for k <- [one, two], do: pickup(run(c, "issue", "issue", k)["key"])

    until(c.engine, fn ->
      case Enum.map([one, two], &run(c, "issue", "issue", &1)["supervised_by"]) do
        ["ada", "ada"] -> {:ok, :both}
        other -> other
      end
    end)

    IO.puts("#{one} and #{two} are both supervised by ada; #{three} waits for #{one}")

    # A pickup of the step-2 issue is refused while a lower step is not done.
    third = run(c, "issue", "issue", three)
    pickup(third["key"])

    until(c.engine, fn ->
      case run(c, "issue", "issue", three)["last_input"] do
        %{"supervision" => "waiting"} -> {:ok, :refused}
        other -> other
      end
    end)

    assert run(c, "issue", "issue", three)["supervised_by"] in [nil, ""]
    IO.puts("plan-steps native proof: 2 issues picked up in parallel, the 3rd refused (waiting)")
  end
end
