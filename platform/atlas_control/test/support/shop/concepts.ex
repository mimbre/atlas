# The neutral model Control's tests serve pages for: a workshop of widgets, their parts,
# the tags on parts and the members who check and approve them. Its kinds are made up on
# purpose. Each concept is one kind (or a few), as a model writes them in the Rela DSL;
# the compositions (`AtlasControl.Shop`) select them, and vary them for one test or a few.

defmodule AtlasControl.Shop.Widget do
  @moduledoc "A widget: titled, shaded, with notes; numbered W-."
  use RelaDSL

  type(:shade, values: [:light, :dark], labels: [light: "Light", dark: "Dark"])

  entity :widget, label: "Widget", plural: "widgets", id_type: :manual, id_prefix: "W-" do
    icon(:widget)
    field(:title, :string, required: true)
    field(:shade, :shade)
    field(:done, :boolean, default: false)
    field(:notes, :string, description: "Free text", multiline: true)
    # Only a connector fills it.
    field(:ext_ref, :string, set_by: [:connector])
    primary(:title)

    create(
      ask: [:title, :notes],
      id: [prefix: "W-", digits: 2],
      defaults: [shade: :light, done: false]
    )
  end
end

defmodule AtlasControl.Shop.PutInWidget do
  @moduledoc """
  A widget that records who put it in (IS-Atlas-70): its create links `put_in_by` to the
  member who creates it, or whom the agent that creates it assists; nobody sets it by hand.
  """
  use RelaDSL

  entity :widget, label: "Widget", plural: "widgets", id_type: :manual, id_prefix: "W-" do
    icon(:widget)
    field(:title, :string, required: true)
    primary(:title)
    create(ask: [:title], id: [prefix: "W-", digits: 2], producer: :put_in_by)
  end

  relation(:put_in_by,
    label: "put in by",
    from: [:widget],
    to: [:member],
    max_outgoing: 1,
    inverse: {:put_in, "put in"},
    set_by: [:flow]
  )
end

defmodule AtlasControl.Shop.GuardedWidget do
  @moduledoc """
  A widget whose stamp a connector sets: a change from its form is made over the stamp it
  read (`guard`).
  """
  use RelaDSL

  entity :widget, label: "Widget", plural: "widgets", id_type: :manual, id_prefix: "W-" do
    icon(:widget)
    field(:title, :string, required: true)
    field(:stamp, :string, set_by: [:connector], guard: true)
    primary(:title)
    create(ask: [:title], id: [prefix: "W-", digits: 2])
  end
end

defmodule AtlasControl.Shop.DecidedWidget do
  @moduledoc "A widget with a state a member decides, and a subflow that reviews it."
  use RelaDSL

  type(:shade, values: [:light, :dark], labels: [light: "Light", dark: "Dark"])
  type(:widget_state, values: [:open, :final, :dropped])

  entity :widget, label: "Widget", plural: "widgets", id_type: :manual, id_prefix: "W-" do
    icon(:widget)
    field(:title, :string, required: true)
    field(:shade, :shade)
    field(:done, :boolean, default: false)
    field(:notes, :string, description: "Free text", multiline: true)
    field(:ext_ref, :string, set_by: [:connector])
    field(:state, :widget_state)
    primary(:title)

    create(
      ask: [:title, :notes],
      id: [prefix: "W-", digits: 2],
      defaults: [shade: :light, done: false]
    )

    authority(
      when: [state: [:final]],
      by: :checked_by,
      kind: :member,
      writes: [state: [:final]],
      error: "a member decides",
      writer_error: "only the one checked_by names decides"
    )
  end

  subflow :review, label: "Review", subject: :widget do
    run_as("system:shop")
    owner(via: :card, relation: :held_by, default: {:member, :ada})
    start(:create)
    initial(:check)

    state :check, label: "Check" do
      wait_for([:checker], on: :state, reset: false, final: :final, dropped: :machine)

      present(
        expected: "Check it",
        answers: [
          [key: "a", label: "Accept", change: %{self: :checked_by, values: %{state: :final}}],
          [
            key: "f",
            label: "Reject",
            note: true,
            change: %{self: :checked_by, values: %{state: :dropped}}
          ]
        ]
      )
    end

    state :machine, label: "Machine" do
      wait_for([:checker], on: :state, reset: false, final: :final)
      present(expected: "Work")
    end

    final(:final, label: "Final")
  end

  select(:review,
    choices: [:state],
    roles: [checker: :checked_by],
    projection: [on: :card, state_field: :step, owner_relation: :held_by, field: :todo],
    admission: [state: [:open, :final, :dropped]],
    imports: [[when: [state: [:final]], state: :final]]
  )
end

defmodule AtlasControl.Shop.Part do
  @moduledoc "A part of a widget; numbered P-."
  use RelaDSL

  entity :part, label: "Part", plural: "parts", id_type: :manual, id_prefix: "P-" do
    field(:title, :string, required: true)
    field(:notes, :string, description: "Free text", multiline: true)
    primary(:title)
  end

  relation(:of_widget,
    label: "of widget",
    from: [:part],
    to: [:widget],
    max_outgoing: 1,
    parent: true,
    inverse: {:parts, "parts"}
  )
end

defmodule AtlasControl.Shop.Spare do
  @moduledoc "A spare of a widget; numbered S-."
  use RelaDSL

  entity :spare, label: "Spare", plural: "spares", id_type: :manual, id_prefix: "S-" do
    field(:title, :string, required: true)
    primary(:title)
  end

  relation(:spare_of,
    label: "spare of",
    from: [:spare],
    to: [:widget],
    max_outgoing: 1,
    parent: true,
    inverse: {:spares, "spares"}
  )
end

defmodule AtlasControl.Shop.FittedPart do
  @moduledoc "A part a connector fills: how it fits, and whether it is a spare."
  use RelaDSL

  type(:fit, values: [:loose, :tight], labels: [loose: "Loose", tight: "Tight"])

  entity :part, label: "Part", plural: "parts", id_type: :manual, id_prefix: "P-" do
    field(:title, :string, required: true)
    field(:fit, :fit, set_by: [:connector])
    field(:spare, :boolean, default: false, set_by: [:connector])
    primary(:title)
  end

  relation(:of_widget,
    label: "of widget",
    from: [:part],
    to: [:widget],
    max_outgoing: 1,
    parent: true,
    inverse: {:parts, "parts"}
  )
end

defmodule AtlasControl.Shop.Tag do
  @moduledoc "A tag on a part, its id made from its name; one live tag per part."
  use RelaDSL

  # Values of this type are web addresses.
  type(:web_address, description: "A web address", format: :url)

  entity :tag, label: "Tag", plural: "tags", id_type: :manual, id_prefix: "T-" do
    field(:name, :string, required: true)
    field(:note, :string, set_by: [:connector])
    field(:site, :web_address, set_by: [:connector])

    create(
      ask: [:name],
      id: [
        from: :name,
        pattern: "^#([a-z.]+)/([0-9]+)$",
        template: "T-{1}-{2}",
        replace: %{"." => "_"},
        error: "name must look like #word/1"
      ]
    )
  end

  relation(:on_part,
    label: "on part",
    from: [:tag],
    to: [:part],
    max_outgoing: 1,
    parent: true,
    inverse: {:tags, "tags"},
    # One live tag per part; a dropped one does not count.
    limit: [
      max: 1,
      field: :note,
      values: [:live, :kept],
      error: "{parent} already has {child} ({value}); one tag per part"
    ]
  )
end

defmodule AtlasControl.Shop.LabelledTag do
  @moduledoc "A tag whose note is one of a few labelled values."
  use RelaDSL

  type(:web_address, description: "A web address", format: :url)

  type(:tag_note,
    values: [:live, :kept, :dropped],
    labels: [live: "Live", kept: "Kept", dropped: "Dropped"]
  )

  entity :tag, label: "Tag", plural: "tags", id_type: :manual, id_prefix: "T-" do
    field(:name, :string, required: true)
    field(:note, :tag_note, set_by: [:connector])
    field(:site, :web_address, set_by: [:connector])

    create(
      ask: [:name],
      id: [from: :name, pattern: "^#([a-z.]+)/([0-9]+)$", template: "T-{1}-{2}"]
    )
  end

  relation(:on_part,
    label: "on part",
    from: [:tag],
    to: [:part],
    max_outgoing: 1,
    parent: true,
    inverse: {:tags, "tags"},
    limit: [
      max: 1,
      field: :note,
      values: [:live, :kept],
      error: "{parent} already has {child} ({value}); one tag per part"
    ]
  )
end

defmodule AtlasControl.Shop.LooseTag do
  @moduledoc "A tag that may sit on several parts: it belongs under none."
  use RelaDSL

  type(:web_address, description: "A web address", format: :url)

  entity :tag, label: "Tag", plural: "tags", id_type: :manual, id_prefix: "T-" do
    field(:name, :string, required: true)
    field(:note, :string, set_by: [:connector])
    field(:site, :web_address, set_by: [:connector])

    create(
      ask: [:name],
      id: [from: :name, pattern: "^#([a-z.]+)/([0-9]+)$", template: "T-{1}-{2}"]
    )
  end

  relation(:on_part,
    label: "on part",
    from: [:tag],
    to: [:part],
    max_outgoing: 2,
    inverse: {:tags, "tags"}
  )
end

defmodule AtlasControl.Shop.Member do
  @moduledoc "Who checks and approves: a member, its id its name; reached only through what points at it."
  use RelaDSL

  entity :member, label: "Member", plural: "members", id_type: :manual do
    field(:name, :string, required: true)
    top(false)
  end
end

defmodule AtlasControl.Shop.TopMember do
  @moduledoc "A member on the start page."
  use RelaDSL

  entity :member, label: "Member", plural: "members", id_type: :manual do
    field(:name, :string, required: true)
  end
end

defmodule AtlasControl.Shop.Links do
  @moduledoc "The associations: who checked or approved a fact, and where it was seen."
  use RelaDSL

  # At most one, but not a parent.
  relation(:checked_by,
    label: "checked by",
    from: [:widget, :part],
    to: [:member],
    max_outgoing: 1,
    inverse: {:checked, "checked"}
  )

  # Only a member approves, and only as itself.
  relation(:approved_by,
    label: "approved by",
    from: [:widget],
    to: [:member],
    max_outgoing: 1,
    inverse: {:approved, "approved"},
    only_target: [error: "only a member approves", also: [:migration]],
    actions: [set: [label: "Approve", key: "a"], remove: [label: "Withdraw", key: "a"]],
    requires_completed_children: "{key} has {children} open",
    closes_parent: "{parent} is approved; withdraw it first, or put this under another {kind}"
  )

  # History only: a migration sets it.
  relation(:seen_in,
    label: "also seen in",
    from: [:widget],
    to: [:tag],
    set_by: [:migration],
    inverse: {:also_seen, "also seen"}
  )
end

defmodule AtlasControl.Shop.Log do
  @moduledoc """
  A record a client writes (as an agent keeps its requests): kept off the start page,
  newest first, made by no key; its entries name the fact they changed.
  """
  use RelaDSL

  entity :log, label: "Log", plural: "logs", id_type: :manual, id_prefix: "L-" do
    field(:title, :string, required: true)
    field(:redoes, :string, cause: "Redone by")
    primary(:title)
    top(false)
    start(key: "w", label: "What happened")
    order(:newest)
    by_hand(false)
    agent("request")
    create(id: [prefix: "L-", digits: 4, first: 24])
  end

  entity :entry, label: "Entry", plural: "entries", id_type: :manual, id_prefix: "E-" do
    field(:title, :string, required: true)
    field(:about, :string, cause: "What happened here")
    field(:state, :string)
    primary(:title)
    by_hand(false)
    action(key: "x", label: "Undo", to: "agent:undo", when: [state: ["done"]])
  end

  relation(:in_log,
    label: "in log",
    from: [:entry],
    to: [:log],
    max_outgoing: 1,
    parent: true,
    add: false,
    inverse: {:entries, "entries"}
  )
end

defmodule AtlasControl.Shop.Helper do
  @moduledoc "Helpers, one key away from the start page; each row counts what it helps."
  use RelaDSL

  entity :helper, label: "Helper", plural: "helpers", id_type: :manual do
    field(:name, :string, required: true)
    primary(:name)
    top(false)
    start(key: "g", label: "Helpers")
    counts(relation: :helped_by, text: "{count} helped")
  end

  relation(:helped_by,
    label: "helped by",
    from: [:widget, :log],
    to: [:helper],
    max_outgoing: 1,
    inverse: {:helps, "helps"}
  )
end

defmodule AtlasControl.Shop.Task do
  @moduledoc """
  Tasks are made and deleted with something else, changed by hand only; each has an
  optional time it is due, and is late (Facts says) once that has passed.
  """
  use RelaDSL

  entity :task, label: "Task", plural: "tasks", id_type: :manual, id_prefix: "K-" do
    field(:title, :string, required: true)
    field(:todo, :string, set_by: [:flow])
    field(:due, :datetime)
    primary(:title)
    top(false)
    by_hand("update")
    late(after: :due, while: :todo, label: "overdue")
  end
end

defmodule AtlasControl.Shop.Card do
  @moduledoc "A widget's card, made and deleted with it (a made-up component), and who holds it."
  use RelaDSL

  entity :card, label: "Card", plural: "cards", id_type: :manual do
    field(:of, :string, required: true)
    field(:todo, :string, set_by: [:flow])
    field(:step, :string)
    field(:due, :datetime)
    primary(:of)
    top(false)
  end

  relation(:card,
    label: "card",
    from: [:widget],
    to: [:card],
    max_outgoing: 1,
    set_by: [:migration],
    component: [key: "C-{key}", values: [of: "{key}"]]
  )

  relation(:held_by, label: "held by", from: [:card], to: [:member], max_outgoing: 1)
end

defmodule AtlasControl.Shop.Runs do
  @moduledoc "Where the shop's subflow keeps its runs and their inputs."
  use RelaDSL

  entity :run, label: "Run", plural: "runs", id_type: :manual do
    field(:flow, :string)
    field(:state, :string)
    top(false)
    by_hand(false)
  end

  entity :input, label: "Input", plural: "inputs", id_type: :manual do
    field(:run, :string)
    field(:actor, :string)
    top(false)
    by_hand(false)
  end

  flow_runtime(runs: :run, writer: [sender: :flow, by: :flow], inputs: :input)
end

defmodule AtlasControl.Shop.Keeper do
  @moduledoc "A keeper: who keeps widgets and parts."
  use RelaDSL

  entity :keeper, label: "Keeper", plural: "keepers", id_type: :manual do
    field(:title, :string)
    primary(:title)
  end
end

defmodule AtlasControl.Shop.SteppedWidget do
  @moduledoc "A widget whose dark shade a member decides, and which is kept: never deleted."
  use RelaDSL

  type(:shade, values: [:light, :dark], labels: [light: "Light", dark: "Dark"])

  entity :widget, label: "Widget", plural: "widgets", id_type: :manual, id_prefix: "W-" do
    icon(:widget)
    field(:title, :string, required: true)
    field(:shade, :shade)
    field(:done, :boolean, default: false)
    field(:notes, :string, description: "Free text", multiline: true)
    primary(:title)

    create(
      ask: [:title, :notes],
      id: [prefix: "W-", digits: 2],
      defaults: [shade: :light, done: false]
    )

    delete_error("Widgets are kept; record another.")

    authority(
      when: [shade: [:dark]],
      by: :checked_by,
      kind: :member,
      writes: [shade: [:dark]],
      error: "a member decides",
      writer_error: "only the one checked_by names decides"
    )
  end
end

defmodule AtlasControl.Shop.Supervising do
  @moduledoc false
  # Members supervise the work on widgets (work acquisition decision 2026-11-17,
  # §5.6–5.8): a subflow on each widget with a supervised span (`work`, in `open`, with the
  # subflow on its parts), runs a member may watch (`watched_by`), inputs that pick a run
  # up or hand it over, and jobs done for a member on a widget or its part, running until
  # they have an outcome. The widget's subflow is owned as `owner:` says and presented as
  # `projection:` says. Made-up names, as every kind of the shop.
  defmacro __using__(opts) do
    quote do
      use RelaDSL

      type(:op, values: [:choice, :pickup, :hand_over, :retry])

      entity :run, label: "Run", plural: "runs", id_type: :manual do
        field(:flow, :string)
        field(:state, :string)
        top(false)
        by_hand(false)
      end

      entity :input, label: "Input", plural: "inputs", id_type: :manual do
        field(:run, :string)
        field(:actor, :string)
        field(:operation, :op)
        field(:hand_to, :string)
        top(false)
        by_hand(false)
      end

      entity :job, label: "Job", plural: "jobs", id_type: :manual, id_prefix: "J-" do
        field(:title, :string)
        field(:outcome, :string)
        primary(:title)
        top(false)
        by_hand(false)
      end

      relation(:watched_by, label: "watched by", from: [:run], to: [:member], max_outgoing: 1)
      relation(:job_of, label: "job of", from: [:job], to: [:widget, :part], max_outgoing: 1)
      relation(:job_for, label: "job for", from: [:job], to: [:member], max_outgoing: 1)

      flow_runtime(
        runs: :run,
        writer: [sender: :flow, by: :flow],
        inputs: :input,
        supervision: [relation: :watched_by, operation: :operation, hand_to: :hand_to]
      )

      subflow :w, label: "W", subject: :widget do
        owner(unquote(Keyword.fetch!(opts, :owner)))
        start(:create)
        initial(:open)
        supervise(:work, label: "Work", states: [:open], with: [:p])

        state :open, label: "open" do
          present(expected: "Make it")
          branch(to: :done, when: "entity.done == true")
        end

        final(:done, label: "Done")
      end

      subflow :p, label: "P", subject: :part do
        owner(default: {:member, :ada})
        start(:create)
        initial(:open)

        state :open, label: "open" do
          timer(:t, "1d", to: :done)
        end

        final(:done, label: "Done")
      end

      select(:w,
        choices: [],
        projection: unquote(Keyword.fetch!(opts, :projection)),
        admission: [],
        imports: []
      )

      select(:p, choices: [], admission: [], imports: [])
    end
  end
end

defmodule AtlasControl.Shop.Supervision do
  @moduledoc """
  Members supervise the work on widgets (`AtlasControl.Shop.Supervising`); the work is
  written on the widget itself.
  """
  use AtlasControl.Shop.Supervising,
    owner: [default: {:member, :ada}],
    projection: [field: :notes]
end

defmodule AtlasControl.Shop.SupervisionOnCard do
  @moduledoc """
  As `AtlasControl.Shop.Supervision`, but the work is written on the widget's card (its
  component, `AtlasControl.Shop.Card`), as a model whose work is written on an Assignment.
  """
  use AtlasControl.Shop.Supervising,
    owner: [via: :card, relation: :held_by, default: {:member, :ada}],
    projection: [on: :card, field: :todo]
end

defmodule AtlasControl.Shop.InstructedWidget do
  @moduledoc "A widget done step by step: its notes are the steps."
  use RelaDSL

  type(:shade, values: [:light, :dark], labels: [light: "Light", dark: "Dark"])

  entity :widget, label: "Widget", plural: "widgets", id_type: :manual, id_prefix: "W-" do
    icon(:widget)
    field(:title, :string, required: true)
    field(:shade, :shade)
    field(:done, :boolean, default: false)
    field(:notes, :string, description: "Free text", multiline: true)
    primary(:title)

    create(
      ask: [:title, :notes],
      id: [prefix: "W-", digits: 2],
      defaults: [shade: :light, done: false]
    )
  end

  subflow :chore, label: "Chore", subject: :widget do
    owner(via: :card, relation: :held_by, default: {:member, :ada})
    start(:create)
    initial(:doing)

    state :doing, label: "Doing" do
      present(
        expected: "Do it",
        why: "it is yours",
        section: [field: :notes, label: "Notes", steps: true],
        answers: [
          [key: "x", label: "Done", note: true, change: %{values: %{done: true}}],
          [key: "n", label: "Won't do", note: true, change: %{values: %{done: false}}],
          [key: "l", label: "Later", change: %{values: %{done: false}}]
        ]
      )

      branch(to: :done, when: "entity.done == true")
    end

    final(:done, label: "Done")
  end

  select(:chore,
    choices: [],
    projection: [on: :card, field: :todo, state_field: :step, owner_relation: :held_by],
    admission: [],
    imports: []
  )
end

defmodule AtlasControl.Shop.Benches do
  @moduledoc """
  The machines the shop's work runs on (the Machines page): benches, each a Runtime (its
  key its id), with its setup; their refits (upgrades); the orders done on widgets; and the
  shifts (attempts) a bench works an order in, in one of its slots. Made-up names.
  """
  use RelaDSL

  type(:refit_step,
    values: [:requested, :draining, :waiting, :updating, :verifying, :done, :failed]
  )

  entity :bench, label: "Bench", plural: "benches", id_type: :manual do
    icon(:gears)
    field(:name, :string, required: true)
    field(:setup, :string, multiline: true)
    field(:setup_version, :integer)
    primary(:name)
    top(false)
    by_hand("update")
  end

  entity :refit, label: "Refit", plural: "refits", id_type: :manual, id_prefix: "RF-" do
    field(:build, :string, required: true)
    field(:step, :refit_step)
    field(:failed_step, :string)
    field(:reason, :string)
    top(false)
    create(ask: [:build], id: [prefix: "RF-", digits: 2])
  end

  entity :order, label: "Order", plural: "orders", id_type: :manual, id_prefix: "O-" do
    field(:phase, :string)
    top(false)
    by_hand(false)
  end

  entity :shift, label: "Shift", plural: "shifts", id_type: :manual, id_prefix: "SH-" do
    field(:slot, :string)
    field(:host, :string)
    field(:began, :string)
    field(:finished, :string)
    field(:result, :string)
    top(false)
    by_hand(false)
  end

  relation(:refit_of,
    label: "refit of",
    from: [:refit],
    to: [:bench],
    max_outgoing: 1,
    parent: true,
    inverse: {:refits, "refits"}
  )

  relation(:order_of, label: "order of", from: [:order], to: [:widget], max_outgoing: 1)

  relation(:shift_of,
    label: "shift of",
    from: [:shift],
    to: [:order],
    max_outgoing: 1,
    parent: true
  )

  relation(:shift_on, label: "shift on", from: [:shift], to: [:bench], max_outgoing: 1)
end

defmodule AtlasControl.Shop.CarriedSteps do
  @moduledoc """
  A step of a widget's review carried by a chore, as Flow opens a To-Do for a step of a
  decision's decide run: the review keeps the chore that carries its step on the widget's
  card (`to_do_field`); a chore is about one widget, held as a widget is (handed to
  another by hand), with its own answer (Done). In check the card's holder accepts or sends it back with a note; sent
  back, the holder proposes it again. Made-up names.
  """
  use RelaDSL

  type(:widget_state, values: [:open, :rework, :final])
  type(:chore_status, values: [:open, :done])

  entity :widget, label: "Widget", plural: "widgets", id_type: :manual, id_prefix: "W-" do
    icon(:widget)
    field(:title, :string, required: true)
    field(:state, :widget_state)
    primary(:title)
    create(ask: [:title], id: [prefix: "W-", digits: 2], defaults: [state: :open])
  end

  entity :chore, label: "Chore", plural: "chores", id_type: :manual, id_prefix: "CH-" do
    field(:title, :string, required: true)
    field(:instructions, :string, multiline: true)
    field(:status, :chore_status)
    primary(:title)
    create(ask: [:title], id: [prefix: "CH-", digits: 2], defaults: [status: :open])
  end

  entity :card, label: "Card", plural: "cards", id_type: :manual do
    field(:of, :string, required: true)
    field(:todo, :string, set_by: [:flow])
    field(:step, :string)
    field(:to_do, :string, set_by: [:flow])
    primary(:of)
    top(false)
  end

  relation(:card,
    label: "card",
    from: [:widget, :chore],
    to: [:card],
    max_outgoing: 1,
    set_by: [:migration],
    component: [key: "C-{key}", values: [of: "{key}"]]
  )

  relation(:held_by,
    label: "held by",
    from: [:card],
    to: [:member],
    max_outgoing: 1,
    actions: [change: [label: "Hand to…", key: "h"]]
  )

  relation(:about,
    label: "about",
    from: [:chore],
    to: [:widget],
    max_outgoing: 1,
    inverse: {:chores, "chores"}
  )

  subflow :review, label: "Review", subject: :widget do
    owner(via: :card, relation: :held_by, default: {:member, :ada})
    start(:create)
    initial(:check)

    state :check, label: "Check" do
      present(
        expected: "Check it",
        answers: [
          [key: "a", label: "Accept", change: %{values: %{state: :final}}],
          [key: "f", label: "Send back", note: true, change: %{values: %{state: :rework}}]
        ]
      )

      branch(to: :final, when: "entity.state == 'final'")
      branch(to: :rework, when: "entity.state == 'rework'")
    end

    state :rework, label: "Rework" do
      present(
        expected: "Rework it",
        answers: [[key: "p", label: "Propose again", change: %{values: %{state: :open}}]]
      )

      branch(to: :check, when: "entity.state == 'open'")
    end

    final(:final, label: "Final")
  end

  select(:review,
    choices: [],
    projection: [
      on: :card,
      field: :todo,
      state_field: :step,
      owner_relation: :held_by,
      to_do_field: :to_do
    ],
    admission: [],
    imports: []
  )

  subflow :chore, label: "Chore", subject: :chore do
    owner(via: :card, relation: :held_by, default: {:member, :ada})
    start(:create)
    initial(:open)

    state :open, label: "Do it" do
      present(
        expected: "Do it",
        answers: [[key: "x", label: "Done", note: true, change: %{values: %{status: :done}}]]
      )

      branch(to: :done, when: "entity.status == 'done'")
    end

    final(:done, label: "Done")
  end

  select(:chore,
    choices: [],
    projection: [on: :card, field: :todo, state_field: :step, owner_relation: :held_by],
    admission: [],
    imports: []
  )
end
