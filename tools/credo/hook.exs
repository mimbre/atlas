# The Credo configuration of tools/credo/check.py, the Git agents' commit check. Credo's
# default checks at all priorities, except: no alias suggestions, and function complexity
# and nesting are reported but never block (exit_status 0; check.py reads it from here).
#
# Credo runs in tools/credo, whose Logger config is empty: the Logger metadata check reads the
# umbrella's instead, from the tree check.py analyzes (ATLAS_CREDO_TREE).
logger_config =
  Path.join(System.get_env("ATLAS_CREDO_TREE", ""), "products/software_factory/config/config.exs")

logger_metadata =
  if File.regular?(logger_config) do
    logger_config
    |> Config.Reader.read!(env: :prod)
    |> get_in([:logger, :default_formatter, :metadata])
  end

%{
  configs: [
    %{
      name: "default",
      parse_timeout: 60_000,
      checks: %{
        extra: [
          {Credo.Check.Refactor.CyclomaticComplexity, exit_status: 0},
          {Credo.Check.Refactor.Nesting, max_nesting: 3, exit_status: 0},
          {Credo.Check.Warning.MissedMetadataKeyInLoggerConfig,
           metadata_keys: logger_metadata || []}
        ],
        disabled: [{Credo.Check.Design.AliasUsage, []}]
      }
    }
  ]
}
