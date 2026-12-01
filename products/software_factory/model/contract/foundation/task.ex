defmodule Model.Task do
  @moduledoc """
  One unit of work Flow defines for an assignee (the Flow Engine plan, §3.1 and §3.2).
  Flow names it `TK-<subject>-<n>`; that key is also the Runtime work's client key. It
  belongs to the issue, use case or scene it works on (`task_of`, in the composition) and
  has its attempts (`task_attempt`, `attempt_of`). It is done for the human supervisor of
  its flow (`done_for`), whom Flow copies onto it.

  A record: Flow writes every field (`set_by: [:flow]`), and no state of a subflow reads
  it; branches read the run's own task results.

  Its result travels over Git (IS-Atlas-100): a writable task's Runtime pushes its result
  commit to its lease's own ref in Code (IS-Atlas-116), with the lease's capability, whose
  digest only is kept here (`lease_proof`); when the lease ends Code pins that commit into
  a settled ref no Runtime writes, which `result_ref` names. No
  change set, published revision or Code review is kept on it: the review → fix ladder,
  Flow's Landing and its per-file upload were retired with the package kind.
  """
  use RelaDSL

  type(:task_kind,
    values: [:plan, :author, :review, :fix, :diagnose],
    labels: [plan: "Plan", author: "Author", review: "Review", fix: "Fix", diagnose: "Diagnose"]
  )

  type(:task_role,
    values: [:architect, :developer, :investigator],
    labels: [architect: "Architect", developer: "Developer", investigator: "Investigator"]
  )

  type(:task_verdict,
    values: [:approved, :changes_required],
    labels: [approved: "Approved", changes_required: "Changes required"]
  )

  entity :task,
    label: "Task",
    plural: "tasks",
    id_type: :manual,
    id_prefix: "TK-",
    description: """
    One unit of work Flow defines for an assignee and submits to its machinery as
    Runtime work. Flow names it TK-<subject>-<n>; the key is the work's client key.
    """ do
    icon(:hammer)

    field(:kind, :task_kind,
      required: true,
      description: "Plan, author, review, fix or diagnose",
      set_by: [:flow]
    )

    field(:role, :task_role, description: "Architect, developer or investigator", set_by: [:flow])

    field(:profile, :string,
      description:
        "The abstract profile it needs: deep_coding, deep_coding_max or independent_review",
      set_by: [:flow]
    )

    field(:input, :string,
      description: "What it starts from: a base, or the run's latest result, in Code (JSON)",
      set_by: [:flow],
      multiline: true
    )

    field(:client_key, :string,
      description: "The Runtime work's client key: the task's own key",
      set_by: [:flow],
      label: "Client key"
    )

    field(:work_id, :string,
      description: "The Runtime's id of its work",
      set_by: [:flow],
      label: "Work id"
    )

    field(:attempt, :integer, description: "The Runtime attempt it is on", set_by: [:flow])
    field(:state, :string, description: "Where the task is, as Flow keeps it", set_by: [:flow])

    field(:result_kind, :string,
      description: "How its work ended, as the Runtime says",
      set_by: [:flow],
      label: "Result kind"
    )

    field(:reason, :string, description: "Why it ended so", set_by: [:flow])

    field(:check_exit_status, :integer,
      description: "The check's exit status",
      set_by: [:flow],
      label: "Check exit status"
    )

    field(:check_ending, :string,
      description:
        "How the check ended when it did not exit: timed out, cancelled or interrupted",
      set_by: [:flow],
      label: "Check ending"
    )

    field(:check_output_tail, :string,
      description: "The tail of the check's output",
      set_by: [:flow],
      multiline: true,
      label: "Check output"
    )

    field(:verdict, :task_verdict,
      description: "A review task's verdict: approved or changes required",
      set_by: [:flow]
    )

    field(:answer, :string,
      description: "The worker's answer, at most 8 KB",
      set_by: [:flow],
      multiline: true
    )

    field(:base_id, :string,
      description: "The Runtime base it started from",
      set_by: [:flow],
      label: "Base id"
    )

    field(:base_snapshot, :string,
      description: "The Code snapshot its base was made from",
      set_by: [:flow],
      label: "Base snapshot"
    )

    # The lease Flow, as the Runtime's work source, holds the task under (decision
    # 2026-11-17 §6.2 and §5.3): the current lease, who holds it and where it is, the
    # last report recorded on it and the result it brought. Dispatch and Delivery write
    # them as a fenced change on `lease_id`.
    field(:lease_id, :string,
      description: "The current lease of its work: opaque to the Runtime, never reused",
      set_by: [:flow],
      label: "Lease id"
    )

    field(:runtime, :string,
      description: "The Runtime that holds the current lease",
      set_by: [:flow]
    )

    field(:expires_at, :datetime,
      description: "When the current lease expires, as granted; renewals are not written",
      set_by: [:flow],
      label: "Expires at"
    )

    field(:granted_at, :datetime,
      description: "When the current lease was granted",
      set_by: [:flow],
      label: "Granted at"
    )

    field(:lease_state, :string,
      description:
        "Where the current lease is: offered, accepted, started, ended, done, expired, lost or cancel requested",
      set_by: [:flow],
      label: "Lease state"
    )

    field(:lease_end_cause, :string,
      description: "Why Flow ended the lease: supervision, expired or late accept",
      set_by: [:flow],
      label: "Lease end cause"
    )

    field(:lease_revision, :integer,
      description: "The revision of the last report recorded on the lease",
      set_by: [:flow],
      label: "Lease revision"
    )

    field(:lease_report, :string,
      description: "The sha256 of the last recorded report",
      set_by: [:flow],
      label: "Lease report"
    )

    field(:lease_proof, :string,
      description:
        "The sha256 of the current lease's capability, which only its holder was sent; none for a lease granted without one",
      set_by: [:flow],
      label: "Lease proof"
    )

    field(:result_ref, :string,
      description:
        "The Git ref its result commit was settled in, in Code's repository, when its lease ended (a job's task)",
      set_by: [:flow],
      label: "Result ref"
    )

    top(false)
    by_hand(false)
    order(:newest)
  end

  # Whom the work is done for (decision 2026-11-17 §5.6): Flow copies the human
  # supervisor of the task's flow onto it, for audit and subscription; only Flow sets it.
  relation(:done_for,
    label: "done for",
    description:
      "The human supervisor of its flow when Flow offered it, copied for audit. Only Flow sets it.",
    from: [:task],
    to: [:person],
    max_outgoing: 1,
    inverse: {:tasks_done_for, "tasks done for"},
    set_by: [:flow]
  )
end
