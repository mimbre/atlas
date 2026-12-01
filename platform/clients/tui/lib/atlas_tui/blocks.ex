defmodule AtlasTui.Blocks do
  @moduledoc """
  The view model Control sends, decoded: a struct per block, model and kind of markup in
  Control's contract (`AtlasBFFContract.Contract`, platform/atlas_control/backend/contract), `decode/1` and
  `view_model/1`. Made from the contract when this module compiles; see
  `AtlasControl.Backend.Targets.Client`.
  """
  use AtlasControl.Backend.Targets.Client, contract: AtlasBFFContract.Contract
end
