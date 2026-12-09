defmodule Model.Assignment do
  @moduledoc "What belongs to being assigned, for one fact; who is next, what is expected and the start page that shows it."
  use RelaDSL

  entity :assignment,
    label: "Assignment",
    plural: "assignments",
    id_type: :manual,
    id_prefix: "AS-",
    description: """
    What belongs to being assigned, for one fact: who it is assigned to and what
    they are expected to do. Made and deleted with the fact; its id is AS- and the
    fact's, e.g. AS-UC-Atlas-01.
    """ do
    field(:of, :string, required: true, description: "The key of the fact it belongs to")

    field(:expected, :string,
      description: "What its owner is expected to do next; Flow writes it (IS-Atlas-53)",
      set_by: [:flow, :migration]
    )

    field(:deadline, :datetime,
      description: "When it should be done by; optional, it only marks it late (IS-Atlas-14)"
    )

    field(:handover, :string,
      description:
        "A deferred automatic handover; Flow keeps it until the running owner ends its turn",
      set_by: [:flow]
    )

    field(:flow_state, :string,
      description: "The state of its flow it is in; Flow writes it (IS-Atlas-54)"
    )

    top(false)
    by_hand(:update)
    late(after: :deadline, while: :expected, label: "late")
    primary(:of)

    create(
      ask: [:of],
      id: [
        from: :of,
        pattern: "^(.+)$",
        template: "AS-{1}",
        error: "of must be the key of the fact it belongs to"
      ]
    )
  end

  # The Assignment's actions besides its step's outcomes (Finished): Forward… to any actor
  # that listens, a person or a machinery, never an agent, with a message; and Back to
  # <sender>…, to whom moved it to its holder (`sent_by`), with a reason and a message
  # (required for Question and None of the options, the last only while a single choice is
  # open to an answer). Neither changes the step: only who holds it. Both record who sent
  # it (`sent_by`), and their reason and message in the cause of the new `assigned_to`.
  relation(:assigned_to,
    label: "assigned to",
    description:
      "Who is next in line to do something with it; one, a person, an agent or a machinery.",
    from: [:assignment],
    to: [:person, :agent, :machinery],
    max_outgoing: 1,
    inverse: {:assignments, "assignments"},
    actions: [
      forward: [
        label: "Forward…",
        key: "f",
        help:
          "Forward it to a person or a machinery, with a message: the step stays as it is, only who holds it changes",
        to: [:person, :machinery],
        with: [:deadline],
        sender: :sent_by,
        forwarded: :forwarded_by,
        cause: "Forwarded to {to} by {by}"
      ],
      back: [
        label: "Back to {sender}…",
        key: "B",
        help:
          "Send it back to who sent it to you, with a reason: the step stays as it is, only who holds it changes",
        sender: :sent_by,
        cause: "Back to {to}: {reason}",
        reasons: [
          [value: "unclear", label: "Unclear: rewrite it"],
          [value: "not_for_me", label: "Not for me"],
          [value: "wont_do", label: "Won't do"],
          [value: "question", label: "Question", message: true],
          [
            value: "none_of_the_options",
            label: "None of the options",
            message: true,
            options: true
          ]
        ]
      ]
    ]
  )

  # Who moved it to whom it is assigned to now (reply to sender): a person forwarding it
  # or sending it back, or, for a move Flow makes, the sender Flow names (the supervisor
  # who handed it over, else the previous holder when that is a person or a machinery,
  # else the subject's own sender its selection names, such as a proposal's proposer).
  # Written with the move; Back to <sender>… goes to it while it was written with the
  # current `assigned_to` (or after it). Facts takes it only with a move of `assigned_to`:
  # to the writer, from its current holder moving it away, or to nobody; Flow and the
  # migration name any sender. A move that names none clears it.
  relation(:sent_by,
    label: "sent by",
    description:
      "Who moved it to whom it is assigned to now: a person who forwarded it or sent it back, or the sender of a move Flow made; at most one.",
    from: [:assignment],
    to: [:person, :machinery],
    max_outgoing: 1,
    inverse: {:sent, "sent"},
    only_target: [
      mover: :assigned_to,
      also: [:flow, :migration],
      error:
        "sent_by names who moves it, set by its holder as they move it to someone else; nobody else"
    ]
  )

  # Who forwarded it to whom it is assigned to now on purpose (Forward…), which hands over
  # the decision it waits for: written with the move, as its sender; Back to <sender>…
  # clears it. Held while it names the sender, so a later move by Flow ends it too. Guarded
  # as sent_by: only its holder names themselves, with the move.
  relation(:forwarded_by,
    label: "forwarded by",
    description:
      "Who forwarded it on purpose to whom it is assigned to now, handing over its decision; at most one, cleared when it is sent back.",
    from: [:assignment],
    to: [:person],
    max_outgoing: 1,
    inverse: {:forwarded, "forwarded"},
    only_target: [
      mover: :assigned_to,
      also: [:flow, :migration],
      error:
        "forwarded_by names who forwards it, set by its holder as they forward it; nobody else"
    ]
  )

  todo_words(
    title: "What to do",
    why: "Why",
    instructions: "How",
    answers: "Finished",
    restart: [label: "Restart", key: "g", help: "Start its ended run again"],
    reopened:
      "Reopened after its run ended: nothing is expected and nobody owns it until its run is restarted"
  )

  start_page(
    # The TUI's title bar names the person (UC-Atlas-46): "Atlas Console · prod · <name> ·
    # 3 in your Inbox". The Inbox holds every Assignment assigned to the viewer.
    assigned: [
      relation: :assigned_to,
      title: "Inbox",
      count: "{count} in your Inbox",
      greeting: "{name}"
    ],
    open: [
      title: "Open work",
      empty: "No open work right now."
    ]
  )
end
