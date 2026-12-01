defmodule AtlasControl.Blocks do
  @moduledoc """
  The builders of the view model Control sends: a macro per block, model and kind of
  markup in Control's contract (`AtlasBFFContract.Contract`, platform/atlas_control/backend/contract), and
  `view_model/2`. Made from the contract when this module compiles; see
  `AtlasControl.Backend.Targets.Server`. Callers `require AtlasControl.Blocks, as: Blocks`.
  """
  use AtlasControl.Backend.Targets.Server, contract: AtlasBFFContract.Contract
end
