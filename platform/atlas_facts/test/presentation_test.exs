defmodule AtlasFacts.PresentationTest do
  @moduledoc """
  The presentation of work on a fact, derived from its runs (`AtlasFacts.Presentation`),
  with neutral nouns: work on a parcel is written on its label (`on`), owned through
  `held_by`; two phases run on it, `sorting` and `shipping`.
  """
  use ExUnit.Case, async: true

  alias AtlasFacts.Presentation

  @presenter %{
    "subject" => "parcel",
    "kind" => "label",
    "on" => "label",
    "field" => "todo",
    "state_field" => "step",
    "handover_field" => "later",
    "deadline_field" => "due",
    "to_do_field" => "chore",
    "owner_relation" => "held_by",
    "flows" => [
      %{
        "name" => "sorting",
        "reopen" => "explicit",
        "admission" => %{"phase" => ["first"]}
      },
      %{
        "name" => "shipping",
        "reopen" => "explicit",
        "admission" => %{"phase" => ["second", nil]}
      }
    ],
    "states" => %{
      "weigh" => %{
        "expected" => "Weigh it",
        "why" => "it is new",
        "todo" => %{"instructions" => "Use the scale."}
      },
      "track" => %{
        "expected" => "Track it",
        "why" => "it is sent",
        "todo" => %{"instructions" => "Follow it."}
      }
    }
  }

  @subject %{"key" => "P-1", "values" => %{"phase" => "first"}}

  defp label(values, links \\ %{"held_by" => ["ada"]}, origins \\ %{}),
    do: %{"key" => "L-P-1", "values" => values, "links" => links, "origins" => origins}

  defp run(flow, generation, status, state),
    do: %{
      "key" => "#{flow}-#{generation}",
      "flow" => flow,
      "generation" => generation,
      "status" => status,
      "state" => state
    }

  defp view(target, runs, subject \\ @subject, completed? \\ false),
    do: Presentation.view(@presenter, target, subject, runs, fn -> completed? end)

  test "an active run presents its state, what is expected and the state's todo" do
    shown =
      view(label(%{"step" => "weigh", "todo" => "Weigh it", "due" => "2026-11-04T10:00:00Z"}), [
        run("sorting", 1, "active", "weigh")
      ])

    assert %{
             "flow" => "sorting",
             "run" => "sorting-1",
             "generation" => 1,
             "status" => "active",
             "state" => "weigh",
             "actionable" => true,
             "expected" => "Weigh it",
             "why" => "it is new",
             "todo" => %{"instructions" => "Use the scale."},
             "owner" => ["ada"],
             "deadline" => "2026-11-04T10:00:00Z",
             "handover" => nil,
             "reopened" => false
           } = shown

    assert shown["subject"] == %{"kind" => "parcel", "key" => "P-1"}
    refute Map.has_key?(shown, "legacy") or Map.has_key?(shown, "follow_through")
  end

  test "the latest generation presents" do
    runs = [run("sorting", 1, "completed", "done"), run("sorting", 2, "active", "weigh")]

    assert %{"run" => "sorting-2", "actionable" => true} =
             view(label(%{"step" => "weigh", "todo" => "Weigh it"}), runs)
  end

  test "a run whose projection Flow has not written yet offers nothing to do" do
    shown =
      view(label(%{"step" => "other", "todo" => "Something else"}), [
        run("sorting", 1, "active", "weigh")
      ])

    assert %{"state" => "weigh", "actionable" => false, "expected" => nil, "todo" => nil} = shown
  end

  test "a final run offers nothing, whatever is still written: no stale actionable item" do
    stale = label(%{"step" => "weigh", "todo" => "Weigh it"})
    shown = view(stale, [run("sorting", 1, "completed", "done")])

    assert %{"status" => "completed", "state" => nil, "actionable" => false, "expected" => nil} =
             shown

    assert shown["todo"] == nil
  end

  test "a completed run presents nothing, whatever Flow still wrote and the subject holds" do
    subject = %{"key" => "P-1", "values" => %{"phase" => "second", "status" => "sent"}}
    target = label(%{"step" => "track", "todo" => "Track it"})

    assert %{"actionable" => false, "expected" => nil, "todo" => nil, "status" => "completed"} =
             view(target, [run("shipping", 1, "completed", "shipped")], subject, true)
  end

  test "an owner set by hand is manual; one Flow, a migration or nobody set is not" do
    for {by, manual} <- [
          {"bob", true},
          {"agent-1", true},
          {"flow", false},
          {"migration", false},
          {nil, false}
        ] do
      target = label(%{"step" => "weigh"}, %{"held_by" => ["bob"]}, %{"held_by" => %{"by" => by}})

      assert %{"owner" => ["bob"], "manual" => ^manual} =
               view(target, [run("sorting", 1, "active", "weigh")])
    end
  end

  test "a deferred handover is presented with what Flow holds; an unreadable one still bars" do
    held = JSON.encode!(%{"from" => ["ada"], "position" => 7})
    target = label(%{"step" => "weigh", "later" => held})

    assert %{"handover" => %{"from" => ["ada"], "position" => 7}, "actionable" => true} =
             view(target, [run("sorting", 1, "active", "weigh")])

    assert %{"handover" => %{}} =
             view(label(%{"step" => "weigh", "later" => "?"}), [
               run("sorting", 1, "active", "weigh")
             ])
  end

  test "the step's To-Do Flow keeps is presented while the step is actionable" do
    held = JSON.encode!(%{"key" => "C-7", "entry" => "sorting-1:2"})

    assert %{"to_do" => "C-7", "actionable" => true} =
             view(label(%{"step" => "weigh", "chore" => held}), [
               run("sorting", 1, "active", "weigh")
             ])

    for {values, runs} <- [
          {%{"step" => "weigh"}, [run("sorting", 1, "active", "weigh")]},
          {%{"step" => "weigh", "chore" => "?"}, [run("sorting", 1, "active", "weigh")]},
          {%{"step" => "weigh", "chore" => held}, [run("sorting", 1, "completed", "done")]},
          {%{"step" => "other", "chore" => held}, [run("sorting", 1, "active", "weigh")]}
        ] do
      assert %{"to_do" => nil} = view(label(values), runs)
    end
  end

  test "reopened work: its run ended, a phase admits it, and it is not completed" do
    target = label(%{})
    ended = [run("sorting", 1, "completed", "done")]

    assert %{
             "reopened" => true,
             "actionable" => false,
             "flow" => "sorting",
             "status" => "completed"
           } =
             view(target, ended)

    # Completed, it is simply done; a phase that no longer admits it is not its own.
    assert %{"reopened" => false} = view(target, ended, @subject, true)

    assert %{"reopened" => false, "flow" => nil} =
             view(target, ended, %{@subject | "values" => %{"phase" => "second"}})

    # A selection that starts a new generation by itself is not left reopened.
    presenter =
      update_in(@presenter, ["flows"], fn [f | rest] ->
        [%{f | "reopen" => "new_generation"} | rest]
      end)

    assert %{"reopened" => false} =
             Presentation.view(presenter, target, @subject, ended, fn -> false end)
  end

  test "a blocked run presents as it stood" do
    assert %{"status" => "blocked", "state" => "weigh", "actionable" => true} =
             view(label(%{"step" => "weigh", "todo" => "Weigh it"}), [
               run("sorting", 1, "blocked", "weigh")
             ])
  end

  # -- Its human supervisor (work acquisition design 2026-11-17, §5.6) -----------------

  defp watched(run, keys), do: Map.put(run, "supervisor", keys)

  test "the supervisor is the presenting run's link; none is []" do
    target = label(%{"step" => "weigh"})

    assert %{"supervisor" => ["bob"]} =
             view(target, [watched(run("sorting", 1, "active", "weigh"), ["bob"])])

    assert %{"supervisor" => []} =
             view(target, [watched(run("sorting", 1, "active", "weigh"), [])])

    assert %{"supervisor" => []} = view(target, [run("sorting", 1, "active", "weigh")])
    assert %{"supervisor" => [], "run" => nil} = view(target, [])
  end

  test "a newer generation without the link presents none, whatever an older one held" do
    runs = [
      watched(run("sorting", 1, "active", "weigh"), ["bob"]),
      watched(run("sorting", 2, "active", "weigh"), [])
    ]

    assert %{"run" => "sorting-2", "supervisor" => []} = view(label(%{"step" => "weigh"}), runs)
  end

  test "another subflow's run never lends its supervisor to the presenting one" do
    runs = [
      watched(run("sorting", 1, "active", "weigh"), []),
      watched(run("shipping", 1, "active", "track"), ["bob"])
    ]

    assert %{"flow" => "sorting", "supervisor" => []} = view(label(%{"step" => "weigh"}), runs)
  end

  test "of two active runs, the one whose phase admits the subject presents it" do
    runs = [
      watched(run("sorting", 1, "active", "weigh"), []),
      watched(run("shipping", 1, "active", "track"), ["bob"])
    ]

    second = %{"key" => "P-1", "values" => %{"phase" => "second"}}

    assert %{"flow" => "shipping", "state" => "track", "supervisor" => ["bob"]} =
             view(label(%{"step" => "track"}), runs, second)
  end

  test "no run: nothing to do" do
    assert %{"run" => nil, "actionable" => false, "reopened" => false} =
             view(label(%{"step" => "weigh"}), [])
  end
end
