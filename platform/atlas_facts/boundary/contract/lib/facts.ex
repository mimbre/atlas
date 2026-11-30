defmodule AtlasFacts.Boundary.Contract do
  @moduledoc """
  The internal Bus ingress capability: read one fact by kind and key, without derived
  values. Its domain is every kind in the configured composition. Field and relation
  definitions come from that composition, not from a second schema here.

  This is not a direct caller API: the Bus authenticates the sender and orders reads
  against its pending writes before Facts invokes the generated target.
  """
  def selection, do: %{operation: :read_one, kinds: :all, fields: :all, relations: :all}

  @doc "The separate generated target belonging to a composed model."
  def target(model), do: Module.concat([AtlasFacts.Boundary.Targets | Module.split(model)])
end
