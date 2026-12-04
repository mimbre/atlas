defmodule AtlasRuntimeBoundary.Test.HistorySkeleton do
  @moduledoc """
  The skeleton implementation of the history contract: every capability with its arity,
  and no behaviour. Each one raises `AtlasRuntimeBoundary.Test.NotImplementedError`: an empty
  list or not_found would claim the Runtime has no such turns.
  """
  use AtlasRuntimeBoundary.Test.HistoryFacade.Implementation

  alias AtlasRuntimeBoundary.Test.NotImplementedError

  @impl true
  def list_turns(_client, _input), do: raise(NotImplementedError, :list_turns)

  @impl true
  def get_turn(_client, _input), do: raise(NotImplementedError, :get_turn)
end
