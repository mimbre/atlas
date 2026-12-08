defmodule Model.DecideToDoTest do
  @moduledoc """
  Decide To-Dos (design 2026-12-07): while a decision's decide run waits for someone, Flow
  keeps one open To-Do for that step, assigned to whom the decision's work is assigned,
  in the inbox of the project the decision was raised in; once the run leaves the step,
  Flow closes it. On this model, with the core's To-Do configuration, its projection and
  `AtlasFlow.FakeFacts`: asserted on the facts written, never on wording.
  """
  use ExUnit.Case, async: false

  alias AtlasFlow.FakeFacts
  alias AtlasFlow.Runs.{Projection, Run, StepToDo, Store}

  @now ~U[2026-12-08 09:00:00Z]
  @config Path.expand("../../../config/config.exs", __DIR__)
  @decision "D-0130"
  @part "AS-D-0130"
  @issue "IS-Atlas-01"

  defp configured, do: Config.Reader.read!(@config, env: :test)[:atlas_flow][:hand_over]

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)

  setup do
    Application.put_env(:atlas_bus, :store, "state-#{System.unique_integer([:positive])}")
    environment = Application.get_env(:atlas_bus, :environment)
    hand_over = Application.get_env(:atlas_flow, :hand_over)
    Application.put_env(:atlas_bus, :environment, "test")
    Application.put_env(:atlas_flow, :hand_over, configured())

    on_exit(fn ->
      restore_env(:atlas_bus, :environment, environment)
      restore_env(:atlas_flow, :hand_over, hand_over)
    end)

    {:ok, _} = Application.ensure_all_started(:atlas_bus)
    start_supervised!(FakeFacts)
    :ok = AtlasBus.attach("flow")

    for p <- ~w(ada bea someone), do: FakeFacts.put("person", %{"key" => p})
    FakeFacts.put("agent", %{"key" => "coordinator"})

    # The issue the question came up in, under its use case, scene and project; another
    # project beside it.
    FakeFacts.put("project", %{"key" => "PJ-01"})
    FakeFacts.put("project", %{"key" => "PJ-02"})
    FakeFacts.put("scene", %{"key" => "SC-01", "links" => %{"in_project" => ["PJ-01"]}})
    FakeFacts.put("use_case", %{"key" => "UC-01", "links" => %{"in_scene" => ["SC-01"]}})
    FakeFacts.put("issue", %{"key" => @issue, "links" => %{"in_use_case" => ["UC-01"]}})

    runner = AtlasFlow.Model.load(Model.AtlasEyra, :test, %{"decider" => "someone"})
    assert runner.refusal == nil
    %{runner: runner}
  end

  # The decision, raised in `raised_in` (nil: nowhere), proposed by bea, with its Assignment.
  defp decision(status, raised_in) do
    links = %{"assignment" => [@part], "proposed_by" => ["bea"]}
    links = if raised_in, do: Map.put(links, "raised_in", [raised_in]), else: links

    FakeFacts.put("decision", %{
      "key" => @decision,
      "values" => %{"title" => "Keep runs", "status" => status},
      "links" => links
    })

    unless FakeFacts.get("assignment", @part),
      do: FakeFacts.put("assignment", %{"key" => @part, "values" => %{"of" => @decision}})
  end

  # Its `flow` run, as Flow stored it: in `state`, entered `entry` times.
  defp run(c, flow, state, entry, status \\ "active") do
    config = c.runner.config

    run = %{
      "key" => Run.key(flow, "decision", @decision, 1),
      "flow" => flow,
      "subject_kind" => "decision",
      "subject_key" => @decision,
      "generation" => 1,
      "state" => state,
      "entry" => entry,
      "entered_at" => DateTime.to_iso8601(@now),
      "status" => status,
      "deadlines" => %{"version" => 1},
      "pending" => %{"version" => 1, "writes" => []},
      "input_cursor" => 0,
      "last_input" => %{"version" => 1},
      "blocked_reason" => ""
    }

    FakeFacts.put(config["kind"], %{
      "key" => run["key"],
      "version" => 0,
      "values" => Store.encode(config, run),
      "links" => %{}
    })
  end

  defp project(c), do: Projection.project(c.runner, "decision", @decision)

  defp to_dos,
    do: Enum.sort_by(AtlasFlow.Talk.read("to_do", %{"plain" => true})["facts"], & &1["key"])

  defp to_do(key), do: FakeFacts.get("to_do", key)
  defp held, do: FakeFacts.get("assignment", @part)["values"]["to_do"]
  defp held_key, do: held() && JSON.decode!(held())["key"]
  defp assignee(key), do: FakeFacts.get("assignment", "AS-" <> key)["links"]["assigned_to"]

  defp run_key, do: Run.key("decide", "decision", @decision, 1)

  defp stored_run(c) do
    {:ok, run} = Store.decode(c.runner.config, FakeFacts.get(c.runner.config["kind"], run_key()))
    run
  end

  # The decision's runs reconciled as the engine does on a hint about it, with `config`.
  defp reconcile(c, config \\ nil) do
    config = config || c.runner.config
    {:ok, %{runs: known, subjects: subjects}} = Store.plan(config, c.runner.flows)
    assert {"decision", @decision} in subjects

    {:ok, runs} =
      Store.reconcile_subjects(config, c.runner.flows, @now, known, [{"decision", @decision}])

    Enum.find(runs, &(&1["key"] == run_key()))
  end

  @lookup %{
    "current" => &__MODULE__.no_fact/0,
    "fact" => &__MODULE__.no_fact/2,
    "list" => &__MODULE__.no_list/1,
    "incoming" => &__MODULE__.no_incoming/3,
    "fingerprint" => &AtlasBus.SubjectFingerprint.of/2
  }

  def no_fact, do: nil
  def no_fact(_kind, _key), do: nil
  def no_list(_kind), do: {:ok, []}
  def no_incoming(_kind, _key, _relation), do: []

  test "a decision waiting for its decider gets one Decide To-Do, in the project it was raised in",
       c do
    decision("proposed", @issue)
    run(c, "decide", "for_person", 2)

    assert {:ok, %{touched: [{"to_do", key}]}} = project(c)
    assert [%{"key" => ^key} = made] = to_dos()

    # Decide, about the decision, in the inbox of the issue's project (issue → use case →
    # scene → project), assigned to whom the decision's work is: its decider.
    assert made["values"]["action"] == "decide"
    assert made["values"]["status"] == "open"
    assert String.contains?(made["values"]["title"], "Keep runs")
    assert String.contains?(made["values"]["instructions"], @decision)
    assert made["links"]["context"] == [@decision]
    assert made["links"]["in_inbox"] == ["PJ-01"]
    assert assignee(key) == ["someone"]
    assert FakeFacts.get("assignment", @part)["links"]["assigned_to"] == ["someone"]

    # The decision's work names it; Facts presents it as the step's To-Do.
    assert held_key() == key

    # Projected again: the same one, nothing new.
    sent = length(FakeFacts.sent())
    assert {:ok, %{touched: []}} = project(c)
    assert [%{"key" => ^key}] = to_dos()
    assert length(FakeFacts.sent()) == sent
  end

  test "Flow writes every To-Do write as itself, and the model takes them", c do
    decision("proposed", @issue)
    run(c, "decide", "for_person_always", 2)
    assert {:ok, %{touched: [{"to_do", key}]}} = project(c)

    create = Enum.find(FakeFacts.sent(), &(&1["op"] == "create" and &1["key"] == key))
    assert create["by"] == "flow"

    lookup = %{
      "current" => fn -> nil end,
      "fact" => fn _, _ -> nil end,
      "list" => fn _ -> {:ok, []} end,
      "incoming" => fn _, _, _ -> [] end,
      "fingerprint" => &AtlasBus.SubjectFingerprint.of/2
    }

    flow = %{"by" => "flow", "sender" => "flow"}
    assert Model.AtlasEyra.check("to_do", create, flow, lookup) == :ok

    # Its close too: done, with a note, marked as Flow's.
    open = to_do(key)
    run(c, "decide", "revising", 3)
    assert {:ok, _} = project(c)
    close = Enum.find(FakeFacts.sent(), &(&1["op"] == "change" and &1["key"] == key))
    assert close["by"] == "flow"
    assert close["values"]["closed_by_flow"] == true

    assert Model.AtlasEyra.check("to_do", close, flow, %{lookup | "current" => fn -> open end}) ==
             :ok

    # A decision is proposed where its question came up: Facts refuses one raised nowhere.
    proposed = %{
      "op" => "create",
      "key" => "D-0131",
      "values" => %{"title" => "New", "decision" => "Rule", "status" => "proposed"}
    }

    by = %{"by" => "ada"}
    assert {:refuse, [_ | _]} = Model.AtlasEyra.check("decision", proposed, by, lookup)

    assert Model.AtlasEyra.check(
             "decision",
             Map.put(proposed, "links", %{"raised_in" => [@issue]}),
             by,
             lookup
           ) == :ok
  end

  test "a decision raised in a project goes in that project's inbox", c do
    decision("proposed", "PJ-02")
    run(c, "decide", "for_person", 2)
    assert {:ok, %{touched: [{"to_do", key}]}} = project(c)
    assert to_do(key)["links"]["in_inbox"] == ["PJ-02"]
  end

  test "with no project to reach, no To-Do: the decision's own work lists as before", c do
    for raised_in <- [nil, "IS-Atlas-99"] do
      decision("proposed", raised_in)
      run(c, "decide", "for_person", 2)
      assert {:ok, %{touched: []}} = project(c)
      assert to_dos() == []
      assert held() in [nil, ""]

      assignment = FakeFacts.get("assignment", @part)
      assert assignment["values"]["flow_state"] == "for_person"
      assert assignment["values"]["expected"] not in [nil, ""]
    end
  end

  test "declined: Flow closes the Decide To-Do and opens a Perform one for the proposer", c do
    decision("proposed", @issue)
    run(c, "decide", "for_person", 2)
    assert {:ok, %{touched: [{"to_do", first}]}} = project(c)

    decision("revising", @issue)
    run(c, "decide", "revising", 3)
    assert {:ok, %{touched: touched}} = project(c)
    assert {"to_do", first} in touched

    # The first is done, with a note; the run's step has a new To-Do, for its proposer.
    assert to_do(first)["values"]["status"] == "done"
    assert to_do(first)["values"]["note"] not in [nil, ""]

    assert [_, %{"key" => second} = revise] = to_dos()
    assert held_key() == second
    assert revise["values"]["action"] == "perform"
    assert revise["values"]["status"] == "open"
    assert revise["links"]["context"] == [@decision]
    assert revise["links"]["in_inbox"] == ["PJ-01"]
    assert assignee(second) == ["bea"]
  end

  test "re-gated into the same state: the old entry's To-Do closes, a new one opens", c do
    decision("proposed", @issue)
    run(c, "decide", "for_person", 2)
    assert {:ok, %{touched: [{"to_do", first}]}} = project(c)

    run(c, "decide", "for_person", 4)
    assert {:ok, _} = project(c)
    assert to_do(first)["values"]["status"] == "done"
    assert [_, %{"key" => second}] = to_dos()
    assert to_do(second)["values"]["status"] == "open"
    assert held_key() == second
  end

  test "accepted: the Decide To-Do is done and the field cleared, once follow-through has it",
       c do
    decision("proposed", @issue)
    run(c, "decide", "for_person", 2)
    assert {:ok, %{touched: [{"to_do", key}]}} = project(c)

    decision("accepted", @issue)
    run(c, "decide", "accepted", 3, "completed")
    run(c, "follow_through", "waiting", 1)
    assert {:ok, %{touched: [{"to_do", ^key}]}} = project(c)

    assert to_do(key)["values"]["status"] == "done"
    assert to_do(key)["values"]["note"] not in [nil, ""]
    assert held() in [nil, ""]
    assert length(to_dos()) == 1
  end

  test "the To-Do's own run ends once Flow closed it", c do
    decision("proposed", @issue)
    run(c, "decide", "for_person", 2)
    assert {:ok, %{touched: [{"to_do", key}]}} = project(c)

    config = c.runner.config
    flows = c.runner.flows

    reconcile = fn ->
      {:ok, %{runs: known}} = Store.plan(config, flows)
      {:ok, runs} = Store.reconcile_subjects(config, flows, @now, known, [{"to_do", key}])
      Enum.find(runs, &(&1["flow"] == "to_do"))
    end

    assert %{"state" => "deciding", "status" => "active"} = reconcile.()

    decision("rejected", @issue)
    run(c, "decide", "rejected", 3, "completed")
    assert {:ok, _} = project(c)
    assert to_do(key)["values"]["status"] == "done"

    assert %{"state" => "done", "status" => "completed"} = reconcile.()
  end

  test "a To-Do its owner closed by hand stays closed; no other opens for that entry", c do
    decision("proposed", @issue)
    run(c, "decide", "for_person", 2)
    assert {:ok, %{touched: [{"to_do", key}]}} = project(c)

    closed = to_do(key)
    FakeFacts.put("to_do", put_in(closed, ["values", "status"], "wont_do"))

    assert {:ok, %{touched: []}} = project(c)
    assert [%{"values" => %{"status" => "wont_do"}}] = to_dos()
  end

  test "the To-Do follows whom the decision's work is handed to by hand", c do
    decision("proposed", @issue)
    run(c, "decide", "for_person", 2)
    assert {:ok, %{touched: [{"to_do", key}]}} = project(c)

    part = FakeFacts.get("assignment", @part)

    FakeFacts.put(
      "assignment",
      Map.merge(part, %{
        "links" => Map.put(part["links"], "assigned_to", ["ada"]),
        "origins" => %{
          "assigned_to" => %{
            "by" => "someone",
            "position" => 99,
            "since" => "2026-12-08T10:00:00Z"
          }
        }
      })
    )

    assert {:ok, _} = project(c)
    assert assignee(key) == ["ada"]
  end

  test "crash-safe: a held key with no To-Do yet is made under that key; a taken key is replaced",
       c do
    decision("proposed", @issue)
    run(c, "decide", "for_person", 2)
    entry = Run.key("decide", "decision", @decision, 1) <> ":2"

    hold = fn key ->
      part = FakeFacts.get("assignment", @part)

      FakeFacts.put(
        "assignment",
        put_in(
          part,
          ["values", "to_do"],
          JSON.encode!(%{"key" => key, "entry" => entry, "flow" => "decide", "inbox" => "PJ-01"})
        )
      )
    end

    # Its key held before a crash, the create lost: made now, under that key.
    hold.("TD-05")
    assert {:ok, %{touched: [{"to_do", "TD-05"}]}} = project(c)
    assert to_do("TD-05")["links"]["context"] == [@decision]

    # The held key is another's: the next free one instead.
    FakeFacts.put("to_do", %{
      "key" => "TD-07",
      "values" => %{"title" => "Other", "status" => "open"},
      "links" => %{"context" => [@issue]}
    })

    hold.("TD-07")
    assert {:ok, %{touched: [{"to_do", "TD-08"}]}} = project(c)
    assert held_key() == "TD-08"
    assert to_do("TD-07")["values"]["title"] == "Other"
  end

  describe "a run that ends without a projection" do
    test "its run notes the step To-Do, and which field on which fact holds it", c do
      decision("proposed", @issue)
      run(c, "decide", "for_person", 2)
      assert {:ok, %{touched: [{"to_do", key}]}} = project(c)

      assert %{
               "key" => ^key,
               "entry" => entry,
               "field" => "to_do",
               "on" => %{"kind" => "assignment", "key" => @part}
             } = stored_run(c)["pending"]["step_to_do"]

      assert entry == run_key() <> ":2"

      # Leaving the step clears it with the To-Do.
      decision("rejected", @issue)

      FakeFacts.put(
        c.runner.config["kind"],
        put_in(
          FakeFacts.get(c.runner.config["kind"], run_key()),
          ["values"],
          Store.encode(c.runner.config, %{
            stored_run(c)
            | "state" => "rejected",
              "entry" => 3,
              "status" => "completed"
          })
        )
      )

      assert {:ok, _} = project(c)
      assert to_do(key)["values"]["status"] == "done"
      assert stored_run(c)["pending"]["step_to_do"] == nil
    end

    test "its subject deleted: the run ends, and its To-Do is closed as removed", c do
      decision("proposed", @issue)
      run(c, "decide", "for_person", 2)
      assert {:ok, %{touched: [{"to_do", key}]}} = project(c)

      # Deleted with its Assignment; Facts drops the To-Do's link to it.
      GenServer.call(FakeFacts, {:drop, "decision", @decision})
      GenServer.call(FakeFacts, {:drop, "assignment", @part})
      FakeFacts.put("to_do", put_in(to_do(key), ["links", "context"], []))

      ended = reconcile(c)
      assert %{"status" => "ended", "blocked_reason" => "subject_removed"} = ended
      assert ended["pending"]["step_to_do"]["key"] == key

      assert {:ok, [{"to_do", ^key}]} = StepToDo.release(c.runner, ended)
      assert to_do(key)["values"]["status"] == "done"
      assert to_do(key)["values"]["closed_by_flow"] == true
      assert to_do(key)["values"]["note"] =~ "removed"
      assert stored_run(c)["pending"]["step_to_do"] == nil

      # Released once: the ended run is planned no more, and a release again does nothing.
      {:ok, %{subjects: subjects}} = Store.plan(c.runner.config, c.runner.flows)
      refute {"decision", @decision} in subjects
      assert {:ok, []} = StepToDo.release(c.runner, stored_run(c))
    end

    test "the engine releases it on its round, once the decision is deleted", c do
      decision("proposed", @issue)
      run(c, "decide", "for_person", 2)
      assert {:ok, %{touched: [{"to_do", key}]}} = project(c)

      GenServer.call(FakeFacts, {:drop, "decision", @decision})
      GenServer.call(FakeFacts, {:drop, "assignment", @part})
      FakeFacts.put("to_do", put_in(to_do(key), ["links", "context"], []))

      # The engine is Flow now.
      Registry.unregister(AtlasBus.Endpoints, "flow")
      FakeFacts.set_description(%{"entities" => %{}, "relations" => %{}})
      clock = start_supervised!({AtlasFlow.ManualClock, @now})

      engine =
        start_supervised!(
          {AtlasFlow.Engine,
           every: 3_600_000,
           clock: {AtlasFlow.ManualClock, clock},
           model: Model.AtlasEyra,
           actors: %{"decider" => "someone"}}
        )

      AtlasFlow.Engine.round(engine)

      assert to_do(key)["values"]["status"] == "done"
      assert %{"status" => "ended"} = run = stored_run(c)
      assert run["pending"]["step_to_do"] == nil
    end

    test "its subflow removed: the run ends; its To-Do is closed and the field cleared", c do
      decision("proposed", @issue)
      run(c, "decide", "for_person", 2)
      assert {:ok, %{touched: [{"to_do", key}]}} = project(c)

      config = Map.update!(c.runner.config, "selection", &Map.delete(&1, "decide"))
      ended = reconcile(c, config)
      assert %{"status" => "ended", "blocked_reason" => "flow_removed: decide"} = ended

      assert {:ok, [{"to_do", ^key}]} = StepToDo.release(c.runner, ended)
      assert to_do(key)["values"]["status"] == "done"
      assert held() in [nil, ""]
      assert stored_run(c)["pending"]["step_to_do"] == nil
    end

    test "its state removed: the run is blocked; its To-Do is closed and the field cleared",
         c do
      decision("proposed", @issue)
      run(c, "decide", "for_person", 2)
      assert {:ok, %{touched: [{"to_do", key}]}} = project(c)

      fact = FakeFacts.get(c.runner.config["kind"], run_key())

      FakeFacts.put(
        c.runner.config["kind"],
        put_in(
          fact,
          ["values"],
          Store.encode(c.runner.config, %{stored_run(c) | "state" => "no_longer_there"})
        )
      )

      blocked = reconcile(c)

      assert %{"status" => "blocked", "blocked_reason" => "state_removed: no_longer_there"} =
               blocked

      assert {:ok, [{"to_do", ^key}]} = StepToDo.release(c.runner, blocked)
      assert to_do(key)["values"]["status"] == "done"
      assert held() in [nil, ""]
      assert stored_run(c)["pending"]["step_to_do"] == nil

      # Nothing opens it again while the state is missing.
      assert {:ok, :none} = project(c)
      assert length(to_dos()) == 1
    end

    test "a run that ends otherwise is not released here: its projection closes the To-Do",
         c do
      decision("proposed", @issue)
      run(c, "decide", "for_person", 2)
      assert {:ok, %{touched: [{"to_do", key}]}} = project(c)

      assert {:ok, []} = StepToDo.release(c.runner, stored_run(c))
      assert to_do(key)["values"]["status"] == "open"
    end
  end

  describe "where the To-Do is placed follows the decision" do
    test "raised in another project: the open To-Do moves to that project's inbox", c do
      decision("proposed", @issue)
      run(c, "decide", "for_person", 2)
      assert {:ok, %{touched: [{"to_do", key}]}} = project(c)
      before = to_do(key)

      decision("proposed", "PJ-02")
      assert {:ok, %{touched: []}} = project(c)

      assert [%{"key" => ^key}] = to_dos()
      assert to_do(key)["links"]["in_inbox"] == ["PJ-02"]
      assert to_do(key)["values"]["status"] == "open"
      assert JSON.decode!(held())["inbox"] == "PJ-02"
      assert stored_run(c)["pending"]["step_to_do"]["inbox"] == "PJ-02"

      # By Flow, and the model takes it.
      move =
        Enum.find(
          FakeFacts.sent(),
          &(&1["op"] == "change" and &1["key"] == key and Map.has_key?(&1, "links"))
        )

      assert move["by"] == "flow"
      assert move["links"] == %{"in_inbox" => ["PJ-02"]}

      assert Model.AtlasEyra.check(
               "to_do",
               move,
               %{"by" => "flow", "sender" => "flow"},
               %{@lookup | "current" => fn -> before end}
             ) == :ok

      # Projected again: it stays.
      sent = length(FakeFacts.sent())
      assert {:ok, %{touched: []}} = project(c)
      assert length(FakeFacts.sent()) == sent
    end

    test "raised where no project is reached any more: closed, and the decision lists again",
         c do
      decision("proposed", @issue)
      run(c, "decide", "for_person", 2)
      assert {:ok, %{touched: [{"to_do", key}]}} = project(c)

      decision("proposed", "IS-Atlas-99")
      assert {:ok, %{touched: [{"to_do", ^key}]}} = project(c)
      assert to_do(key)["values"]["status"] == "done"
      assert held() in [nil, ""]
      assert stored_run(c)["pending"]["step_to_do"] == nil

      assignment = FakeFacts.get("assignment", @part)
      assert assignment["values"]["expected"] not in [nil, ""]
      assert assignment["links"]["assigned_to"] == ["someone"]

      # And no other opens while it is in none.
      assert {:ok, %{touched: []}} = project(c)
      assert length(to_dos()) == 1
    end
  end
end
