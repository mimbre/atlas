import Config

# What `mix atlas.gen` generates from this contract, and where.
config :atlas_bff,
  contract: AtlasBFFContract.Contract,
  targets: [
    json: "../targets/json",
    fixtures: "../targets/fixtures",
    swift: {"../targets/swift", package: "AtlasControlKit"}
  ],
  # Headers name the contract file from the repository's root.
  root: "../../../.."
