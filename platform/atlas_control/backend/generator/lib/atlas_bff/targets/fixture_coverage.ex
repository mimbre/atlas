defmodule AtlasBFF.Targets.FixtureCoverage do
  @moduledoc """
  Deterministic path-local coverage for client decoders. Each object gets every
  local optional-field mask and each generated field value in each applicable
  mask. Each nested object is varied at its path with its ancestors otherwise
  at their full defaults. Collection members vary independently in one- and
  three-member containers; their Cartesian product is not enumerated.

  Disjoint paths, ancestor/descendant masks and values of different fields are
  not crossed. Recursive model paths raise instead of silently truncating.
  """

  alias AtlasBFF.Targets.FixtureVariants

  def stream(schema, kind, name) when kind in [:block, :markup, :model] do
    entries = Map.fetch!(schema, %{block: :blocks, markup: :markup, model: :models}[kind])

    entry =
      Enum.find(entries, &(to_string(&1.name) == to_string(name))) ||
        raise ArgumentError, "unknown #{kind} #{inspect(name)}"

    models = Map.new(schema.models, &{&1.name, &1.fields})

    entry.fields
    |> objects(models, [])
    |> Stream.map(fn props ->
      case kind do
        :block ->
          %{"id" => "b1", "type" => to_string(entry.name), "props" => props}

        :markup ->
          %{"kind" => to_string(entry.name), "start" => "b1", "end" => "b1", "props" => props}

        :model ->
          props
      end
    end)
  end

  defp objects(fields, models, stack) do
    [entry] = FixtureVariants.entries([%{name: :object, fields: fields}], models)
    full = Enum.find(entry["variants"], &(&1["case"] == "full"))["props"]

    local =
      entry
      |> FixtureVariants.combinations()
      |> Stream.flat_map(fn variant ->
        props = variant["props"]

        variants =
          for field <- fields,
              name = to_string(field.name),
              Map.has_key?(props, name),
              example <- entry["variants"],
              String.starts_with?(example["case"], "value:#{name}:") do
            Map.put(props, name, Map.fetch!(example["props"], name))
          end

        [props | variants]
      end)

    nested =
      Stream.flat_map(fields, fn field ->
        name = to_string(field.name)

        field.type
        |> nested_values(models, stack)
        |> Stream.map(&Map.put(full, name, &1))
      end)

    Stream.concat(local, nested)
  end

  defp nested_values({container, inner}, models, stack) when container in [:list, :map] do
    values = nested_values(inner, models, stack)

    Stream.flat_map(values, fn value ->
      for size <- [1, 3], index <- 0..(size - 1) do
        members =
          List.duplicate(default(inner, models, stack), size) |> List.replace_at(index, value)

        if container == :list,
          do: members,
          else: members |> Enum.with_index(1) |> Map.new(fn {v, i} -> {"key#{i}", v} end)
      end
    end)
  end

  defp nested_values(type, models, stack) when is_map_key(models, type) do
    if type in stack,
      do: raise(ArgumentError, "recursive fixture path #{inspect([type | stack])}")

    objects(Map.fetch!(models, type), models, [type | stack])
  end

  defp nested_values(_type, _models, _stack), do: []

  defp default(type, models, stack) do
    [field] = [%{name: :value, type: type, required: true}]
    [entry] = FixtureVariants.entries([%{name: :default, fields: [field]}], models)

    if type in stack,
      do: raise(ArgumentError, "recursive fixture path #{inspect([type | stack])}")

    Enum.find(entry["variants"], &(&1["case"] == "required"))["props"]["value"]
  end
end
