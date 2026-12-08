import Config

# The Bus hands facts and reads to this endpoint (Facts); it never knows what they mean.
# Kept "state" (a Bus wire name): it crosses the Bus link as the address and sender of
# facts, reads and answers to the Runtime services linked to the core.
config :atlas_bus, store: "state", environment: "test"

# Gates records every verdict as a fact of this kind (rela's description defines it); its
# code names no kind.
config :atlas_gates, verdict_kind: "gate_verdict"

# The Runtime tags a dropped or refused malformed lease with these Logger metadata keys
# (AtlasRuntime.Sources.Puller, AtlasRuntime.Work.Server) for handlers to match on; the
# default formatter prints the atom `lease_dropped` and skips the tuple `malformed_lease`.
config :logger, :default_formatter, metadata: [:lease_dropped, :malformed_lease]

# Facts reconciles the shared work-list membership without depending on Control's UI.
if config_env() != :test, do: config(:atlas_facts, inbox_membership: AtlasControl.InboxMembership)

# The model Facts, Flow, Gates, Runtime and Control run (D-0083): the domain, compiled into
# the release and wired here, never named by a platform app. A private instance's settings may
# name another (runtime.exs, "model"); unit tests wire neutral models of their own.
if config_env() != :test, do: config(:atlas, model: Model.AtlasEyra)

import_config "#{config_env()}.exs"
