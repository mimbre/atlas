defmodule Model.Machinery do
  @moduledoc """
  A machinery assignee: the Runtimes of the human supervisor of a flow (decision
  2026-11-17 §5.6; first the Flow Engine plan, §3.1). An Assignment may be assigned to
  it (`assigned_to`), next to a person or an agent; that assignment stays the trigger
  for Flow's tasks (E1). Which Runtime does the work is not chosen here: Runtimes pull
  it, and only those whose credential's person is the run's human supervisor
  (`supervised_by`) may; a run without one waits. The credentials (Runtime → person)
  are Flow's configuration (a core secret), or registered here by their supervisor;
  Facts never holds a credential, only a registered one's sha256.

  The name is not `runtime`, so it is not mistaken for the `set_by` role `:runtime`,
  the Runtime writer.

  Its install (IS-Atlas-116, UC-Atlas-50): a supervisor makes it through Control
  (`atlas runtime install`, as the person at their own Control client), links themselves
  (`runs_for`) and keeps the sha256 of the Runtime's work source credential
  (`credential_sha256`), never the credential itself. Only that person sets `runs_for`,
  to themselves, and only the one `runs_for` names sets `credential_sha256`, both only
  from a Control session (`control/session-…`), which names its own person: a write over
  the Bus from anywhere else (a Runtime's link, say) cannot name a person for these. No
  agent and no other person can register, replace or take over a credential for someone
  else (decision 2026-11-17 §3, protection 3: the holder never comes from a request).
  Changing `runs_for` clears `credential_sha256` in the same write, so a credential
  never passes to the next supervisor. Flow's work source admits a Runtime whose bearer
  token hashes to it, as the Runtime of this machinery working for that supervisor, and
  Code's Git endpoint lets it fetch bases; next to the credentials of the core secret,
  which win: a machinery whose key the core secret names is admitted by neither. A new
  Runtime needs no core secret and no restart. Clearing `credential_sha256` turns the
  credential away within the listeners' refresh (10 s); while Facts cannot be read, the
  registered credentials expire 30 s after the last read. A machinery is never deleted.
  Flow records the build and incarnation each poll reports (`runtime_build`,
  `runtime_incarnation`), so Control shows the Runtime linked, and `applied_version`
  shows the configuration it runs under.

  Its Bus link (`bus_credential_sha256`, a separate token under the same rules, cleared
  with the link too): the core's Bus admits a link that says it is this machinery and
  whose token hashes to it, as `runtime@<key>` only, unless the core secret
  (`ATLAS_BUS_LINK_TOKEN`) names that machine, which wins. Facts takes from a
  `runtime@<machine>` sender only that machine's own Runtime writes (its fenced turns,
  their execution records and receipts), so the link names no person. Clearing it ends
  the link within the Bus's recheck (`AtlasBus.Link.Server`).

  A new credential (`atlas runtime install --new-credential`) keeps the ones it replaces
  admitted (`previous_credential_sha256`, `previous_bus_credential_sha256`, at most until
  `previous_until`) until the Runtime uses the new one, which Flow records
  (`handed_off_sha256`). The six are guards: Control's change form shows them (the
  handoff read-only) and Facts stores a change from it only while all six are as the form
  showed them, so a rotation decided on what it read is never stored over a handoff or
  another rotation made meanwhile, and a replaced credential is never admitted again.

  Its Runtime's configuration (IS-Atlas-27): a person sets `configuration` through
  Control (the Console or `atlas set`), the whole `policy.json` of the Runtime; Flow's
  work source serves it to the Runtime whose id is this fact's key, and writes back what
  the Runtime did with it (`applied_version`, `refused_version`, `refused_reason`).

  Its Runtime's upgrades (IS-Atlas-26) are `runtime_upgrade` facts under it
  (`Model.RuntimeUpgrade`): its supervisor makes one naming a released build, and Flow's
  work source drains, updates, restarts and verifies the Runtime.
  """
  use RelaDSL

  entity :machinery,
    label: "Machinery",
    plural: "machineries",
    id_type: :manual,
    description: """
    A machinery assignee: the Runtimes of a flow's human supervisor, which pull its
    tasks as work. The id is short and lower case, its name in Flow's configuration,
    e.g. mac-mini.
    """ do
    icon(:gears)

    field(:name, :string,
      required: true,
      description: "As it is shown; its machine name, which its id is made from"
    )

    field(:credential_sha256, :string,
      description:
        "The sha256 (64 lowercase hex) of the bearer token its Runtime is admitted with by " <>
          "Flow's work source and Code's Git endpoint; never the token. Only the supervisor " <>
          "runs_for names sets it (`atlas runtime install`). Empty: none is admitted",
      guard: true
    )

    field(:bus_credential_sha256, :string,
      description:
        "The sha256 (64 lowercase hex) of the token its Runtime's Bus link is admitted with, " <>
          "as runtime@<id> only; never the token. Only the supervisor runs_for names sets it " <>
          "(`atlas runtime install`). Empty: none is admitted",
      guard: true
    )

    field(:previous_credential_sha256, :string,
      description:
        "After a new credential: the sha256 of the one it replaced, still admitted until a " <>
          "poll with the new one holds every live lease it may hold, or previous_until has " <>
          "passed with none left, so the Runtime on it settles its work. Empty: none",
      guard: true
    )

    field(:previous_bus_credential_sha256, :string,
      description:
        "After a new credential: the sha256 of the Bus token it replaced, admitted as long as " <>
          "previous_credential_sha256. Empty: none",
      guard: true
    )

    field(:previous_until, :string,
      description:
        "From when the previous credentials are refused once no live lease may be theirs " <>
          "(ISO 8601, UTC). Empty: none",
      guard: true
    )

    field(:handed_off_sha256, :string,
      description:
        "The credential_sha256 of the Runtime's poll that held every live lease the previous " <>
          "credentials may hold: from then on they are refused, also after a restart of the core",
      set_by: [:flow],
      guard: true
    )

    field(:configuration, :string,
      description:
        "The Runtime's configuration, its whole policy.json as JSON: version (raise it on " <>
          "every change), sources (url, git_url, priority, max_slots), profiles (permissions, " <>
          "cost classes, options), slots. The Runtime applies it within a poll, without a restart",
      multiline: true
    )

    field(:applied_version, :integer,
      description: "The configuration version the Runtime runs under, as its last poll said",
      set_by: [:flow]
    )

    field(:refused_version, :integer,
      description:
        "The last configuration version the Runtime refused (0: Flow could not read its " <>
          "version); it stays on the version it had",
      set_by: [:flow]
    )

    field(:refused_reason, :string,
      description: "Why the Runtime refused refused_version",
      set_by: [:flow]
    )

    field(:runtime_build, :string,
      description: "The build its Runtime runs, as its last poll said: it is linked",
      set_by: [:flow]
    )

    field(:runtime_incarnation, :string,
      description:
        "The incarnation of its Runtime, as its last poll said; a restart makes a new one",
      set_by: [:flow]
    )

    top(false)
    primary(:name)

    # Named only: its supervisor links themselves, then registers the credential's sha256.
    create(
      ask: [:name],
      id: [
        from: :name,
        pattern: "^\\s*([A-Za-z][A-Za-z0-9-]*)",
        template: "{1}",
        lower: true,
        error: "name must start with a letter, then letters, digits or -, e.g. mac-mini"
      ]
    )

    delete_error(
      "a machinery is never deleted: its supervisor clears credential_sha256 and bus_credential_sha256 to turn its Runtime away"
    )
  end

  # Whose work its Runtime takes: the registered credential's holder (decision 2026-11-17
  # §5.6), as Flow's work source admits it. The supervisor sets it, to themselves, and only
  # they set the credential's sha256 (`atlas runtime install`).
  relation(:runs_for,
    label: "runs for",
    description:
      "The supervisor whose work the machinery's Runtime takes: its credential's holder.",
    from: [:machinery],
    to: [:person],
    max_outgoing: 1,
    inverse: {:machineries, "machineries"},
    only_target: [
      error: "only the supervisor sets runs_for, to themselves",
      fields: [
        :credential_sha256,
        :bus_credential_sha256,
        :previous_credential_sha256,
        :previous_bus_credential_sha256,
        :previous_until
      ],
      fields_error:
        "only the supervisor runs_for names sets credential_sha256 and bus_credential_sha256, as themselves (atlas runtime install)",
      senders: ["control/session-"],
      sender_error:
        "runs_for and the credential digests are set only from a Control session, as its own person"
    ]
  )
end
