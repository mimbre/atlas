defmodule Model.InstructionRunsTest do
  @moduledoc """
  The Instruction on Flow's durable runs: its owner carries it out and finishes it, Done
  with a note; nobody else does, and nothing finishes it without the note. Its owner is
  the one its Assignment names, a person or an agent; an agent's Runtime works on it as on
  any assigned item. Created for a project, with its why and its steps.
  """
  use ExUnit.Case, async: true

  alias AtlasFlow.Runs.Run

  @now ~U[2026-11-13 00:00:00Z]
  @envs [:prod, :test]
  @name "instruction"

  defp flow(env), do: Enum.find(Model.AtlasEyra.subflows(env), &(&1.name() == @name))
  defp selection, do: Model.AtlasEyra.selection(@name)

  defp subject(values, version \\ "v1"),
    do: %{"key" => "IN-01", "version" => version, "values" => values}

  defp new(env, values),
    do: Run.new(@name, flow(env), subject(values), selection()["imports"], @now)

  # A choice as Facts keeps it once applied: who made it is in its roles.
  defp choice(run, changed, roles),
    do: %{
      "key" => "I-#{run["entry"]}-#{Enum.join(roles)}",
      "run" => run["key"],
      "entry" => run["entry"],
      "status" => "applied",
      "roles" => roles,
      "changed_fields" => changed,
      "position" => 5,
      "subject_version" => "v1",
      "prepared_at" => "2026-11-13T00:01:00Z"
    }

  defp lookup,
    do: %{
      "current" => fn -> %{"values" => %{"title" => "Tidy it", "status" => "open"}} end,
      "fact" => fn _, _ -> nil end,
      "list" => fn _ -> {:ok, []} end,
      "incoming" => fn _, _, _ -> [] end,
      "fingerprint" => &AtlasBus.SubjectFingerprint.of/2
    }

  defp finish(values),
    do:
      Model.AtlasEyra.check(
        @name,
        %{"op" => "change", "key" => "IN-01", "values" => values, "links" => %{}},
        %{"by" => "someone"},
        lookup()
      )

  defp presenter, do: Enum.find(Model.AtlasEyra.presentation(), &(&1["subject"] == @name))

  # The Instruction's Assignment as Facts serves it while its run is in `open`.
  defp assigned(owner) do
    assignment = %{
      "key" => "AS-IN-01",
      "values" => %{"flow_state" => "open", "expected" => "Carry it out"},
      "links" => %{"assigned_to" => [owner]}
    }

    run = %{
      "key" => "R-1",
      "flow" => @name,
      "generation" => 1,
      "status" => "active",
      "state" => "open"
    }

    instruction = %{
      "key" => "IN-01",
      "values" => %{
        "status" => "open",
        "why" => "The bank needs it before the first payment.",
        "steps" => "1. Open the bank's site.\n2. Set up the account."
      },
      "links" => %{"for_project" => ["PJ-01"]}
    }

    shown =
      AtlasFacts.Presentation.view(presenter(), assignment, instruction, [run], fn -> false end)

    {instruction, Map.put(assignment, "presentation", shown)}
  end

  test "selected in both environments, runnable, with no gate, review or timer" do
    for env <- @envs do
      runner = AtlasFlow.Model.load(Model.AtlasEyra, env, %{"decider" => "someone"})
      assert runner.refusal == nil
      assert Map.has_key?(runner.config["selection"], @name)

      f = flow(env)
      assert Run.validate(f) == :ok
      assert f.initial() == "open"
      assert Enum.sort(f.states()) == ~w(done open)
      # Atlas cannot check the work: nothing is dispatched, made or due.
      assert Enum.all?(f.states(), &(f.mechanism(&1) == nil))
      assert Enum.all?(f.states(), &(f.timers(&1) == []))
      assert f.waiting_for("open") == ["assignee"]
    end

    s = selection()
    assert {s["subject"], s["choices"], s["choice_states"]} == {@name, ["status"], ["open"]}
    assert s["admission"] == []
    assert s["reopen"] == "explicit"
    # Presented on its Assignment, as every assigned item is.
    assert s["projection"]["on"] == "assignment"
    assert s["projection"]["owner_relation"] == "assigned_to"

    # The one who may finish it is the one its Assignment names.
    inputs = Model.AtlasEyra.runs()["inputs"]
    assert inputs["roles"]["assignee"] == "assigned_to"
    assert @name in inputs["acl"]["assignee"]["update"]
  end

  test "its owner finishes it: Done with a note" do
    for env <- @envs do
      f = flow(env)
      run = new(env, %{"status" => "open"}) |> Map.put("key", "R-1")
      assert {run["state"], run["status"]} == {"open", "active"}
      assert f.present("open", %{})["expected"] == "Carry it out"

      changed = %{"status" => "done", "note" => "Filed the form"}
      written = subject(Map.put(changed, "title", "Tidy it"))

      # Written alone, without the owner's choice, it moves nothing.
      assert {:ok, ^run} = Run.step(run, f, written, @now)

      assert {:ok, %{"state" => "done", "status" => "completed"}} =
               Run.step(run, f, written, @now, [choice(run, changed, ["assignee"])])
    end
  end

  test "refused: finished by anyone but its owner, or without a note" do
    for env <- @envs do
      f = flow(env)
      run = new(env, %{"status" => "open"}) |> Map.put("key", "R-1")
      changed = %{"status" => "done", "note" => "Did it"}

      # Someone with another role (or none): the choice is passed over; the run stays open.
      for roles <- [["decider"], []] do
        assert {:ok, passed_over} =
                 Run.step(run, f, subject(changed), @now, [choice(run, changed, roles)])

        assert {passed_over["state"], passed_over["status"], passed_over["entry"]} ==
                 {"open", "active", 1}

        assert passed_over["last_input"]["ignored"] == true
      end
    end

    # Facts refuses Done without a note, and takes it with one.
    assert {:refuse, [_]} = finish(%{"status" => "done"})
    assert {:refuse, [_]} = finish(%{"status" => "done", "note" => ""})
    assert {:refuse, [_]} = finish(%{"status" => "done", "note" => "  \t\n  "})
    assert finish(%{"status" => "done", "note" => "How it was carried out"}) == :ok
    assert finish(%{"note" => "", "status" => "open"}) == :ok

    # The one answer is its owner's alone, and asks for the note it keeps.
    {instruction, assignment} = assigned("ada")
    item = %{"fact" => instruction, "parts" => %{"assignment" => assignment}}

    assert {:write, %{"note" => true, "values" => values}} =
             Model.AtlasEyra.answer(@name, "x", item, %{key: "ada", kind: "person"})

    assert values == %{"status" => "done", "note" => "$note"}

    assert {:error, _} =
             AtlasControl.Answers.change(
               %{"note" => true, "values" => values},
               "IN-01",
               "ada",
               "",
               @now
             )

    assert {:refuse, _} = Model.AtlasEyra.answer(@name, "x", item, %{key: "bo", kind: "person"})
    assert {:refuse, _} = Model.AtlasEyra.answer(@name, "n", item, %{key: "ada", kind: "person"})
  end

  test "a done one is completed history; an open one starts in open, as a new one does" do
    for env <- @envs do
      for {values, state, status} <- [
            {%{"status" => "done", "note" => "n"}, "done", "completed"},
            {%{"status" => "open"}, "open", "active"},
            {%{}, "open", "active"}
          ] do
        run = new(env, values)
        assert {run["state"], run["status"]} == {state, status}
        assert run["pending"]["writes"] == []
      end
    end
  end

  test "a done fact stays completed; only an open fact with an ended run is reopened" do
    for env <- @envs, status <- ["done", "open"] do
      values = %{"status" => status, "note" => "Carried it out", "steps" => "Do the work"}
      raw = %{key: "IN-01", properties: values, links: %{}}

      assert {:ok, [derived]} =
               Model.AtlasEyra.derived(
                 @name,
                 [raw],
                 Map.merge(lookup(), %{
                   "linked" => fn _, _, _ -> {:ok, []} end,
                   "facts" => fn _, _ -> {:ok, []} end
                 })
               )

      completed? = fn -> get_in(derived, ["completion", "done"]) == true end
      run = new(env, %{"status" => "done", "note" => "Carried it out"})
      fact = subject(values)
      assignment = %{"key" => "AS-IN-01", "values" => %{}, "links" => %{}}
      shown = AtlasFacts.Presentation.view(presenter(), assignment, fact, [run], completed?)

      assert shown["status"] == "completed"
      assert shown["actionable"] == false
      assert shown["reopened"] == (status == "open")
      assert shown["owner"] == []

      todo =
        Model.AtlasEyra.todo(
          @name,
          fact,
          %{"assignment" => Map.put(assignment, "presentation", shown)},
          %{key: "ada", kind: "person"}
        )

      if status == "open" do
        assert %{answers: [], instructions: nil, section: nil} = todo
      else
        assert todo == nil
      end

      # Changing the fact does not restart the completed run or change its history.
      assert {:ok, ^run} = Run.step(run, flow(env), fact, @now)
    end
  end

  test "an agent-owned Instruction is open work for Runtime, its why and steps in full" do
    # Runtime starts turns on the facts the turn's items name, owned through their owner
    # relation, while Facts' presentation says there is something to do.
    assert %{"kind" => "assignment", "owner_relation" => "assigned_to"} in Model.AtlasEyra.turn()[
             "items"
           ]

    assert presenter()["kind"] == "assignment"
    {instruction, assignment} = assigned("coordinator")

    assert %{"actionable" => true, "owner" => ["coordinator"], "handover" => nil, "flow" => @name} =
             assignment["presentation"]

    viewer = %{key: "coordinator", kind: "agent"}

    assert %{expected: "Carry it out", instructions: how, answers: answers} =
             Model.AtlasEyra.todo(@name, instruction, %{"assignment" => assignment}, viewer)

    assert is_binary(how) and how != ""
    assert Enum.map(answers, & &1.key) == ~w(x)
    assert Enum.all?(answers, & &1.note)

    # Its steps, whole, are what to do, with its why above them: the page, the TUI and the
    # agent's guidance all show them, each step in full.
    assert %{section: %{heading: heading, text: text, steps: steps, why: why}} =
             Model.AtlasEyra.todo(@name, instruction, %{"assignment" => assignment}, viewer)

    assert is_binary(heading) and heading != ""
    assert text == instruction["values"]["steps"]
    assert steps == %{from: "steps", why: "why"}
    assert why == instruction["values"]["why"]

    # Without a why, there is none above the steps.
    no_why = put_in(instruction, ["values", "why"], "")

    assert %{section: %{why: nil}} =
             Model.AtlasEyra.todo(@name, no_why, %{"assignment" => assignment}, viewer)

    # Its owner by default, while nobody is assigned: the configured decider, a person.
    {:ok, actors} = AtlasBus.Actors.resolve(Model.AtlasEyra.actors(), %{"decider" => "ada"})

    owner = AtlasFlow.Model.owner(flow(:prod).owner("open")["default"], actors)
    assert owner == actors["decider"]
    assert owner["kind"] == "person"
  end

  test "created like any fact: with its Assignment, for a project" do
    create = %{
      "op" => "create",
      "key" => "IN-01",
      "values" => %{
        "title" => "Tidy the scene texts",
        "why" => "They are read aloud.",
        "steps" => "Make each scene text one paragraph.",
        "status" => "open"
      },
      "links" => %{"for_project" => ["PJ-01"]}
    }

    assert [
             %{"as" => "component", "kind" => "assignment", "key" => "AS-IN-01"},
             %{"as" => "fact", "key" => "IN-01", "links" => %{"for_project" => ["PJ-01"]}}
           ] = Model.AtlasEyra.with_change(@name, create, lookup())

    assert Model.AtlasEyra.check(@name, create, %{"by" => "someone"}, lookup()) == :ok

    # Its project may not be left out.
    assert {:refuse, [reason]} =
             Model.AtlasEyra.check(
               @name,
               %{create | "links" => %{}},
               %{"by" => "someone"},
               lookup()
             )

    assert reason =~ "for_project"

    # The form asks what to do, why and how; its one deadline is its Assignment's, set when
    # it is handed to someone. The id is IN- and the next number.
    assert %{
             ask: ["title", "why", "steps"],
             defaults: %{"status" => "open"},
             required_relations: ["for_project"]
           } = Model.AtlasEyra.form(@name, :create)

    kinds = Model.AtlasEyra.kinds()
    refute Enum.any?(Enum.find(kinds, &(&1.name == @name)).fields, &(&1.name == "deadline"))

    kind = Enum.find(kinds, &(&1.name == @name))
    assert %{label: "Instruction", plural: "Instructions"} = kind
    # Its steps are required (Rela refuses an Instruction without them).
    assert Enum.find(kind.fields, &(&1.name == "steps")).required
    assert %{prefix: "IN-", digits: 2} = kind.id

    # Its project is a parent: the Console's product and project filter follows it.
    assert Model.AtlasEyra.relations()["for_project"]["parent"] == true
    assert "for_project" in Model.AtlasEyra.scope()["through"]
  end
end
