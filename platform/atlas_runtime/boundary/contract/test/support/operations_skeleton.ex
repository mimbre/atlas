defmodule AtlasRuntimeBoundary.Test.OperationsSkeleton do
  @moduledoc """
  The skeleton implementation of the operations contract: every capability with its arity,
  and no behaviour. The contract declares no "not running" outcome, so each one raises
  `AtlasRuntimeBoundary.Test.NotImplementedError` rather than answer something untrue.
  """
  use AtlasRuntimeBoundary.Test.OperationsFacade.Implementation

  alias AtlasRuntimeBoundary.Test.NotImplementedError

  @impl true
  def runtime_info(_client), do: raise(NotImplementedError, :runtime_info)

  @impl true
  def policy(_client), do: raise(NotImplementedError, :policy)

  @impl true
  def pause(_client), do: raise(NotImplementedError, :pause)

  @impl true
  def resume(_client), do: raise(NotImplementedError, :resume)

  @impl true
  def drain(_client), do: raise(NotImplementedError, :drain)

  @impl true
  def stop(_client, _input), do: raise(NotImplementedError, :stop)

  @impl true
  def release_slot(_client, _input), do: raise(NotImplementedError, :release_slot)

  @impl true
  def clear_quota_mark(_client, _input), do: raise(NotImplementedError, :clear_quota_mark)
end
