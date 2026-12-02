defmodule AtlasFacts.Boundary do
  @moduledoc false

  # A missing or stale generated target is not a schema gate. The live description is
  # checked against this model by Facts before it is published to readers.
  def resolver(model) do
    # Contract is compile-only; this name must match Contract.target/1.
    target = Module.concat([AtlasFacts.Boundary.Targets | Module.split(model)])

    if Code.ensure_loaded?(target) and function_exported?(target, :collections, 0) and
         function_exported?(target, :collection, 1) and
         matches?(target.collections(), model.rela_schema()),
       do: target
  end

  defp matches?(collections, schema) when is_map(collections) do
    entities = schema["entities"] || %{}

    map_size(collections) ==
      Enum.count(entities, fn {_, spec} -> Map.has_key?(spec, "plural") end) and
      Enum.all?(entities, fn {kind, spec} ->
        case Map.fetch(spec, "plural") do
          {:ok, plural} -> Map.fetch(collections, kind) == {:ok, plural}
          :error -> true
        end
      end)
  end

  defp matches?(_, _), do: false
end
