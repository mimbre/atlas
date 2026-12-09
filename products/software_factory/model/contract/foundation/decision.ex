defmodule Model.Decision do
  @moduledoc "A recorded decider verdict selects who may decide and whether the wait has a limit."
  use RelaDSL

  type(:decision_category,
    values: [
      :product,
      :process,
      :domain,
      :architecture,
      :interface,
      :technology,
      :security,
      :operations
    ],
    descriptions: [
      product: "What is built, for whom, what is in or out",
      process: "How work moves: phases, passes, gates, roles, release",
      domain: "Concepts, entities, relations and vocabulary",
      architecture: "Components, their responsibilities, boundaries and contracts",
      interface: "What people and clients see and call: UI, CLI, API and wire",
      technology: "Choice of tool, platform, library or version",
      security: "Trust boundaries, permissions, credentials and data access",
      operations: "Environments, deployment, backups, machines"
    ]
  )

  type(:decision_scope,
    values: [:platform, :software, :instance],
    labels: [platform: "Platform", software: "Software", instance: "Instance"],
    descriptions: [
      platform: "The generic mechanisms, whatever workflow runs on them",
      software: "How software gets built here: issues, pull requests and their flows",
      instance: "One installation: its environments, machines, accounts"
    ]
  )

  type(:decision_reversibility,
    values: [:one_way, :two_way],
    labels: [one_way: "One-way", two_way: "Two-way"],
    descriptions: [
      one_way: "Costly or impossible to undo; always accepted by a person",
      two_way: "Cheap to undo; may be accepted with delegated authority"
    ]
  )

  type(:decision_force,
    values: [:direction, :guideline, :guardrail, :principle],
    descriptions: [
      direction: "Where we go; future work is based on it",
      guideline: "How work should be done; deviation is allowed with a reason",
      guardrail: "What work must or must not do; a violation blocks",
      principle: "What never happens, by anyone; enforced by the system"
    ]
  )

  # A decision is never declined into an end (D-0106): its decider sends it back to its
  # proposer with a reason (the Assignment's Back to <sender>…), and it stays proposed.
  # `rejected` stays for the decisions that ended so before.
  type(:decision_status,
    values: [:proposed, :accepted, :rejected, :superseded],
    labels: [
      proposed: "Proposed",
      accepted: "Accepted",
      rejected: "Rejected",
      superseded: "Superseded"
    ]
  )

  entity :decision,
    label: "Decision",
    plural: "decisions",
    aliases: ["dr"],
    id_type: :manual,
    id_prefix: "D-",
    description: """
    One decision record in the append-only ledger: the rule, why, and what follows
    from it. An accepted decision is never edited; a newer decision supersedes it. The id
    is D- and a number, e.g. D-0024.
    """ do
    icon(:scales)
    field(:title, :string, required: true, description: "The decision in a few words")

    field(:decision, :string,
      required: true,
      description: "The rule, in one or two sentences",
      multiline: true
    )

    field(:context, :string, description: "Why it was decided", multiline: true)

    field(:options, :string,
      description:
        "Single-choice JSON: question, alternatives only (id, text, details, effect adopt, rule, consequences; no 'no' option: None of the options is a reason to send it back), recommended ID and rationale",
      multiline: true
    )

    field(:selected_option, :string, description: "The selected semantic option ID")

    field(:selected_definition, :string,
      description: "The exact offered definition selected",
      multiline: true
    )

    field(:selected_revision, :string,
      description: "The displayed offer and authorization content revision"
    )

    field(:option_history, :string,
      description: "Prior complete offered revisions, maintained by Facts",
      multiline: true
    )

    # The DSL's single-choice mechanism, in this kind's fields and words.
    decision_options(
      definition: :options,
      selected: :selected_option,
      snapshot: :selected_definition,
      revision: :selected_revision,
      history: :option_history,
      details: [
        [title: "Authority and status", fields: [:status, :decided_at, :unverified, :verdict]],
        [title: "Scope and reversibility", fields: [:scope, :reversibility]],
        [
          title: "Usage and enforcement",
          fields: [:no_work, :work, :force, :category, :enforced_by]
        ],
        [
          title: "History",
          fields: [:alternative, :question, :answer, :left_to_proposer, :returned]
        ]
      ],
      answered_at: :decided_at,
      answered_by: :decided_by,
      status: [
        field: :status,
        open: :proposed,
        adopt: :accepted,
        superseded: :superseded,
        replaceable: [:accepted, :superseded]
      ],
      # An adopted option's rule and consequences become the decision's.
      adopt: [rule: :decision, consequences: :consequences],
      # Who left it to its proposer (Delegate, to the proposer, D-0106, before the
      # Assignment's actions replaced it): history, and the decider gate's evidence.
      delegated: :delegated_by,
      # What one offered revision covers, besides the definition itself.
      content: [
        :title,
        :decision,
        :consequences,
        :category,
        :scope,
        :reversibility,
        :force,
        :enforced_by,
        :context,
        :no_work
      ],
      content_links: [:supersedes, :follows_from, :delegated_by],
      # Pending decisions had this exact fingerprint scope before options existed; a
      # decision without options (historical or created without them) still matches it.
      # No offered decision may use it.
      legacy_fingerprint: [
        fields: [:title, :decision, :category, :scope, :reversibility, :force],
        relations: [:supersedes]
      ],
      errors: [
        invalid:
          "a decision needs a question, rationale, distinct complete alternatives (at least one), and the recommended alternative first",
        no_option: "A decision has no 'no' option; send it back with None of the options",
        not_json: "decision options must be a JSON definition",
        removed: "decision options cannot be removed or answered without their definition",
        unselected: "select an offered option to decide this decision",
        changed: "the offered decision options changed; open the decision again",
        selection: "selection must apply exactly one offered option with its decision time",
        unworded:
          "work out each alternative's rule and consequences before proposing the decision again"
      ]
    )

    field(:consequences, :string, description: "What changes because of it", multiline: true)
    field(:category, :decision_category, description: "What it is about")
    field(:scope, :decision_scope, description: "How widely it holds")
    field(:reversibility, :decision_reversibility, description: "How costly undoing it is")
    field(:force, :decision_force, description: "How it acts on work")

    field(:enforced_by, :string,
      description: "The test, check or gate that enforces it; required for a principle",
      label: "Enforced by"
    )

    field(:status, :decision_status,
      description: "Proposed, accepted, superseded, or rejected (before D-0106)"
    )

    field(:decided_at, :datetime,
      description: "When it was accepted or rejected",
      label: "Decided at"
    )

    # Its decider's alternative and question, its proposer's answer, and the flags of
    # D-0106's answers: history, from before the Assignment's actions replaced them.
    field(:alternative, :string,
      description: "Its decider's alternative, given when declining (D-0106; history)",
      multiline: true
    )

    field(:question, :string,
      description: "What its decider asked before deciding (D-0106; history)",
      multiline: true
    )

    field(:answer, :string,
      description: "Its proposer's answer to that question (D-0106; history)",
      multiline: true
    )

    field(:left_to_proposer, :boolean,
      description: "Its decider left it to its proposer (D-0106; history)",
      label: "Left to its proposer"
    )

    field(:returned, :boolean,
      description: "Its proposer returned it to its decider (D-0106; history)",
      label: "Returned"
    )

    field(:no_work, :boolean,
      description: "True when carrying it out needs no work; it then waits for none",
      label: "No work needed"
    )

    field(:work, :integer,
      description: "Flow: how many facts carry it out (based on it)",
      label: "Work based on it",
      set_by: [:flow]
    )

    field(:unverified, :boolean,
      description: "An agent decided after the person answer limit; cleared by review",
      label: "Unverified",
      set_by: [:flow]
    )

    field(:gate_result, :string,
      description: "Flow: gate activity result; the durable run holds its trusted source",
      label: "Gate result",
      set_by: [:flow]
    )

    field(:verdict, :string,
      description: "Flow: the verdict of whoever may decide it (none, accept, reject)"
    )

    delete_error(
      "Decisions are an append-only ledger; a decision is never deleted. Record a new one that supersedes it instead."
    )

    primary(:title)
    order(:newest)

    create(
      ask: [
        :title,
        :decision,
        :options,
        :context,
        :consequences,
        :category,
        :scope,
        :reversibility,
        :force,
        :enforced_by,
        :no_work
      ],
      id: [prefix: "D-", digits: 4, first: 24],
      defaults: [status: :proposed],
      # The person who puts it in proposes it; an agent's proposal names none (D-0106).
      proposer: :proposed_by
    )

    requires(
      when: [force: [:principle]],
      fields: [:enforced_by],
      error: "a principle names the check that enforces it (enforced_by)"
    )

    authority(
      when: [status: [:accepted]],
      by: :decided_by,
      kind: :person,
      error: "a person decides unless a fresh accept_decision verdict permits an agent",
      writes: [status: [:accepted, :rejected]],
      writer_error:
        "only the one decided_by names accepts or rejects it, as themselves and under a fresh decider verdict",
      agent_kind: :agent,
      decider: [
        gate: :accept_decision,
        relation: :about,
        kind: :gate_verdict,
        fingerprint: [
          fields: [
            :title,
            :decision,
            :consequences,
            :options,
            :category,
            :scope,
            :reversibility,
            :force
          ],
          relations: [:supersedes]
        ]
      ]
    )

    frozen(
      when: [status: [:accepted, :superseded]],
      only: [unverified: [false], status: [:superseded], no_work: [true]],
      tallied: [:work],
      error: "{key} is {value} and is never edited; a newer decision supersedes it"
    )

    replaces(
      relation: :supersedes,
      when: [status: [:accepted]],
      of: [status: [:accepted, :superseded]],
      set: [status: :superseded],
      error: "{key} is not accepted; only an accepted decision is superseded"
    )

    layering(
      relation: :follows_from,
      field: :scope,
      not: [platform: [:software, :instance]],
      error:
        "{key} ({value}) may not follow from {other} ({other_value}): a platform decision never depends on a software or instance one"
    )

    flag(:unverified, value: true, label: "🔴 Unverified decision")
  end

  relation(:decided_by,
    label: "decided by",
    description: "Who accepted or rejected the decision; one, a person or an agent.",
    from: [:decision],
    to: [:person, :agent],
    max_outgoing: 1,
    inverse: {:decided, "decided"},
    # A person or agent takes it, to themselves, only in the write that decides it (the
    # authority rule's `writes`): nobody holds it without deciding. A person may take it
    # in someone else's place; an agent only while it is empty.
    # Its proposer decides only once it was forwarded to them on purpose, or left to them
    # by a delegation someone else recorded before part 2 of the Inbox design, never when
    # it was sent back to them (`only_target.proposer`, where the assignment is:
    # `Model.AtlasEyra`).
    only_target: [
      error:
        "decided_by names who decides it, set to themselves in the write that accepts or rejects it",
      also: [:migration]
    ]
  )

  # History of Delegate, removed in part 2 of the Inbox design: nobody writes it any more
  # but the migration, so neither the gate's `delegated` evidence nor the proposer's old
  # way to decide can be set by a person or an agent.
  relation(:delegated_by,
    label: "delegated by",
    description:
      "The person who left it to its proposer (Delegate, to the proposer, D-0106, before part 2 of the Inbox design), the one way an agent decides; at most one. History: only the migration sets it.",
    from: [:decision],
    to: [:person],
    max_outgoing: 1,
    inverse: {:delegated, "delegated"},
    set_by: [:migration]
  )

  # Who proposed it (D-0106): the person who put it in, the sender of its Assignment when
  # Flow gives it to its decider (so Back to <sender>… goes to them); none when an agent
  # put it in.
  relation(:proposed_by,
    label: "proposed by",
    description:
      "The person who put it in, to whom its decider can send it back (the sender of its Assignment's move to its decider); none when an agent did. Set by its create only.",
    from: [:decision],
    to: [:person],
    max_outgoing: 1,
    inverse: {:proposed, "proposed"},
    set_by: [:flow]
  )

  relation(:supersedes,
    label: "supersedes",
    description:
      "The accepted decisions this one replaces; they become superseded when it is accepted.",
    from: [:decision],
    to: [:decision],
    inverse: {:superseded_by, "superseded by"}
  )

  relation(:follows_from,
    label: "follows from",
    description: "The higher-level decisions this one elaborates.",
    from: [:decision],
    to: [:decision],
    inverse: {:elaborated_by, "elaborated by"}
  )

  defrules :person_always do
    rule(:amends_principle, when: [{:includes, :forces, "principle"}], cites: "D-0024")

    rule(:production_release,
      when: [{:equals, :production_release, true}, {:equals, :rollback_automated, false}],
      cites: "D-0028"
    )
  end

  # Who accepts a proposed decision in the ledger. An agent only when its decider left it to
  # its proposer (D-0106): that explicit choice, per decision, is the one way, after the
  # fixed person rules; nothing else, a timeout neither, hands a decision to an agent.
  defgate :accept_decision,
    version: 2,
    # slice 4 makes it :smart (a version change, data only)
    flavor: :rule,
    purpose: :decider,
    fixed: :person_always,
    fingerprint: [
      fields: [
        :title,
        :decision,
        :consequences,
        :options,
        :category,
        :scope,
        :reversibility,
        :force
      ],
      relations: [:supersedes]
    ],
    evidence: [
      forces: [{:field, :force}, {:linked, :supersedes, :force}],
      category: {:field, :category},
      reversibility: {:field, :reversibility},
      scope: {:field, :scope},
      delegated: {:present, :delegated_by},
      # a ledger entry is not a release
      production_release: {:constant, false},
      # D-0028: not yet; changing it is a gate version a person reviews
      rollback_automated: {:constant, false},
      overrule_rate: {:history, :overruled, window: 50, same: [:category]},
      verdicts_seen: {:history, :count, window: 50, same: [:category]},
      timed_out: {:flow, :timed_out, default: false},
      waited_from: {:flow, :waited_from, default: nil},
      due: {:flow, :due, default: nil}
    ],
    rule: [
      first: [
        [when: [{:equals, :delegated, true}], then: :agent],
        [when: [{:in, :category, ["product", "security"]}], then: :person],
        [when: [{:equals, :reversibility, "one_way"}], then: :person],
        [
          when: [{:at_least, :overrule_rate, 0.2}, {:at_least, :verdicts_seen, 10}],
          then: :person
        ]
      ],
      otherwise: :advise
    ],
    # agent_unverified stays a verdict for the runs and verdicts recorded with it (D-0102);
    # no outcome gives it any more.
    verdicts: [:person_always, :person, :agent, :agent_unverified],
    decide: [
      person_always: :person_always,
      person: :person,
      agent: :agent,
      advise: :person,
      uncertain: :person,
      error: :person
    ],
    answer_within: [test: "5m", prod: "48h"]

  # Deciding it is its step's outcome (Finished): Accept, or Choose an option. Asking,
  # declining and letting someone else decide are the Assignment's own actions (part 2 of
  # the Inbox design): Back to <sender>… (its proposer, with a reason: Question, None of
  # the options, …) and Forward…; neither changes the step, so nothing ends declined.
  @accept [
    key: "a",
    label: "Accept",
    help: "Accept the decision as proposed: it becomes decided, by you",
    weight: :main,
    change: %{self: :decided_by, values: %{status: :accepted, decided_at: "$now"}}
  ]

  # Its proposer: the person who put it in, else (an agent did, or nobody is recorded) the
  # coordinator, which answers through Control; never a worker agent (D-0106).
  @proposer {:agent, :coordinator, producer: :proposed_by, producer_kind: :person}

  subflow :decide, label: "Decide", subject: :decision do
    run_as "system:atlas-flow"
    owner via: :assignment, relation: :assigned_to, default: {:agent, :coordinator}
    channel :debate
    start :create
    initial :deciding

    # Who decides comes from the gate, which sees a delegation recorded before part 2 of
    # the Inbox design (`delegated_by`); proposed again (a status is its decider's choice,
    # so Flow writes it).
    state :deciding, label: "Who decides" do
      set status: :proposed

      gate :accept_decision,
        person_always: :for_person_always,
        person: :for_person,
        agent: :for_agent,
        agent_unverified: :for_agent_unverified
    end

    # Its Assignment is the decider's; sent back to its proposer (Back to <sender>… with a
    # reason), the run keeps waiting here and the proposer holds it, as a person (whom
    # `preserve_kind` keeps, the answer limit's new round too), until they send it back or
    # forward it. Its holder may decide it, as a person; its proposer only once it was
    # forwarded to them on purpose (Forward…), not sent back to them.
    state :for_person_always, label: "Decide it" do
      owner via: :assignment,
            relation: :assigned_to,
            default: {:person, config: :decider, producer: :decided_by},
            preserve_kind: :person

      wait_for [:principle_authority, :decider],
        on: :status,
        reset: false,
        accepted: :accepted,
        rejected: :rejected

      present(
        expected: "Decide it",
        answers: [@accept],
        why: "a fixed person rule holds",
        instructions:
          "A person decides it: choose an option (Finished). Unclear, a question or none of the options: send it back to its sender with that reason, or forward it to someone else; it waits here meanwhile. A principle names enforced_by. This wait never times out."
      )
    end

    state :for_person, label: "Decide it" do
      owner via: :assignment,
            relation: :assigned_to,
            default: {:person, config: :decider, producer: :decided_by},
            preserve_kind: :person

      wait_for :decider,
        on: :status,
        reset: false,
        accepted: :accepted,
        rejected: :rejected

      timer :no_answer, {:gate_limit, :accept_decision}, to: :deciding

      present(
        expected: "Decide it",
        deadline: :no_answer,
        answers: [@accept],
        why: "the decider gate requires a person",
        instructions:
          "Choose an option (Finished). Unclear, a question or none of the options: send it back to its sender with that reason, or forward it to someone else; it waits here meanwhile. After the answer limit Flow asks the gate again; whoever holds it keeps it."
      )
    end

    # Left to its proposer (D-0106): the person who put it in, else the coordinator, decides
    # on behalf of the one who left it.
    state :for_agent, label: "Left to its proposer" do
      owner via: :assignment, relation: :assigned_to, default: @proposer

      wait_for [:delegate, :decider],
        on: :status,
        reset: false,
        accepted: :accepted,
        rejected: :rejected

      present(
        expected: "Decide it: its decider left it to you",
        answers: [@accept],
        why: "its decider left it to its proposer",
        instructions:
          "Its decider left it to you, its proposer: choose, and it is decided by you on their behalf, delegated."
      )
    end

    state :for_agent_unverified, label: "Unverified decision" do
      set unverified: true

      wait_for [:delegate, :decider],
        on: :status,
        reset: false,
        accepted: :accepted,
        rejected: :rejected

      present(
        expected: "Have it decided (unverified)",
        why: "a person did not answer in time",
        instructions:
          "Accept or reject with decided_by and decided_at. The decision carries a red flag until a person confirms or overrules its gate verdict."
      )
    end

    final :accepted, label: "Accepted"
    final :rejected, label: "Rejected"
  end

  # How the runs of decide are selected from the decisions, and imported from the status a
  # decision had before the subflow ran. An accepted decision is follow_through's
  # (`Model.FollowThrough`), which presents it until work carries it out: the two admit
  # disjoint statuses, so one run presents a decision at any moment. A decision decide
  # runs on keeps its run when it is accepted; the run reaches `accepted` and presents
  # nothing more.
  select(:decide,
    choices: [:status],
    roles: [decider: :decided_by, principle_authority: :decided_by, delegate: :decided_by],
    projection: [
      on: :assignment,
      state_field: :flow_state,
      deadline_field: :deadline,
      handover_field: :handover,
      owner_relation: :assigned_to,
      sender_relation: :sent_by,
      sender: :proposed_by,
      field: :expected
    ],
    admission: [status: [:proposed, :rejected, :superseded]],
    imports: [
      [when: [status: [:rejected]], state: :rejected],
      [when: [status: [:superseded]], state: :accepted]
    ],
    verification: [
      kind: :gate_verdict,
      field: :unverified,
      relations: [:reviewed_by, :overruled_by]
    ]
  )
end
