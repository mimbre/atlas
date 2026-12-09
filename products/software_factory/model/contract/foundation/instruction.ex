defmodule Model.Instruction do
  @moduledoc """
  The Instruction: steps for a person or an agent to carry out, inside or outside the
  platform (set up an account, rotate a key), assigned like any assigned item. Its title
  is a verb. Atlas cannot verify such work, so it is done when its owner says so, with a
  note.

  How it reads:

    * its `why` says why it is to be done, and its `steps` how: numbered steps (`1.`, `2.`
      at a line's start), and in a step its commands (lines starting `$ `), routes (lines
      starting `> `) and links (a line that is only an http or https address); text
      without numbered steps is one step;
    * it is for one project (`for_project`, required when it is created): its Assignment
      shows in the Inbox under that project, as the Console's product and project filter
      follows it;
    * it is assigned through its Assignment (`assigned_to`, a person or an agent), so it is
      in a person's Inbox, and in Open work (`atlas list assignment`) for an agent, which
      finds its work there; whoever is assigned (a person, an agent or a machinery) owns
      it, whoever wrote the link; while nobody is assigned, the configured decider owns it;
    * one deadline, its Assignment's (`deadline`, set when it is forwarded to someone, as
      for every assigned item); an Instruction has none of its own;
    * `open` presents "Carry it out" to its owner, with its why and its steps in full, so
      the page, the TUI and an agent's guidance carry them;
    * only that owner finishes it (the role `assignee`, made by the Assignment's
      `assigned_to`): Finished, carried out, with a note on how. Facts refuses it without
      a note (`requires`), and refuses it from anyone the Assignment does not name; its
      owner may forward it, or send it back to whom sent it, instead (the Assignment's
      actions), which leaves it open;
    * no gate and no review, deliberately: Atlas cannot check the work;
    * a done one is not started again when its status is put back: only an explicit
      restart makes a new generation (`reopen: :explicit`).
  """
  use RelaDSL

  type(:instruction_status,
    values: [:open, :done],
    labels: [open: "Open", done: "Done"]
  )

  entity :instruction,
    label: "Instruction",
    plural: "instructions",
    id_type: :manual,
    id_prefix: "IN-",
    description: """
    Steps for a person or an agent to carry out, always a verb first. It is for one
    project, whose Inbox shows it. Atlas cannot verify it: it is done when its owner says
    so, with a note. The id is IN- and a number, e.g. IN-07.
    """ do
    icon(:checklist)

    field(:title, :string,
      required: true,
      description: "What to do in a few words, a verb first"
    )

    field(:why, :string,
      description: "Why it is to be done, in a sentence or two",
      multiline: true
    )

    field(:steps, :string,
      required: true,
      description:
        "How, and what counts as done: numbered steps \"1.\", \"2.\", each one action in a sentence or two. In a step, a line starting \"$ \" is a command the reader can copy; a line starting \"> \" is a route, the way to something in an app, its parts separated by \" > \" (shown as navigation); a line that is only an http or https address is a link, opened in the browser",
      multiline: true
    )

    field(:status, :instruction_status, description: "Open or done; its owner finishes it")

    field(:note, :string,
      description: "The owner's closing note: how it was carried out",
      multiline: true
    )

    field(:evidence, :string, description: "Optional: a link, location or reference")

    primary(:title)
    plural_label("Instructions")
    order(:newest)

    create(
      ask: [:title, :why, :steps],
      id: [prefix: "IN-", digits: 2],
      defaults: [status: :open]
    )

    completion([[field: :status, value: :done]])

    requires(
      when: [status: [:done]],
      fields: [:note],
      error: "an Instruction is done with a note: how it was carried out"
    )
  end

  subflow :instruction, label: "Instruction", subject: :instruction do
    # Owned by its assignee, whoever wrote the link: a person, an agent or a machinery
    # assigned stays, whatever the state; nobody assigned, the decider. The kinds are those
    # `assigned_to` links.
    owner via: :assignment,
          relation: :assigned_to,
          default: {:person, config: :decider},
          preserve_kind: [:person, :agent, :machinery]

    start :create
    initial :open

    state :open, label: "Carry it out" do
      wait_for [:assignee], on: :status, reset: false, done: :done

      present(
        expected: "Carry it out",
        why: "it is assigned to you",
        instructions:
          "Carry out its steps, then finish it: Carried out, with a note on how (and its evidence, if any). Atlas does not check it.",
        section: [field: :steps, label: "Steps", steps: true, why: :why],
        answers: [
          [
            key: "x",
            label: "Carried out",
            help: "Finished: carried out, with a note on how",
            cause: "Finished, carried out: {note}",
            note: true,
            change: %{values: %{status: :done, note: "$note"}}
          ]
        ]
      )
    end

    final :done, label: "Done"
  end

  # How the runs of instruction are selected, imported and presented: on its Assignment, as
  # for every assigned item. Its owner's choice (status) counts only from the one its
  # Assignment's assigned_to names (the role assignee). It admits every Instruction; a done
  # one is completed history, any other starts in `open`, as a new one does.
  select(:instruction,
    choices: [:status],
    roles: [assignee: :assigned_to],
    projection: [
      on: :assignment,
      state_field: :flow_state,
      handover_field: :handover,
      owner_relation: :assigned_to,
      sender_relation: :sent_by,
      field: :expected
    ],
    admission: [],
    imports: [[when: [status: [:done]], state: :done]],
    reopen: :explicit
  )
end
