defmodule AtlasControl.Backend.Targets.Fixtures.Coverage do
  @moduledoc """
  Deterministic bounded nested examples for client decoders. Direct nested
  models use required/full and their text, syntax and collection examples.
  Collections include empty, one and three members. Cross-products and repeated
  expansion of nested models through every ancestor are not enumerated.
  """

  alias AtlasControl.Backend.Targets.Fixtures.Variants, as: FixtureVariants

  def stream(schema, kind, name, opts \\ []) when kind in [:block, :markup, :model] do
    entries = Map.fetch!(schema, %{block: :blocks, markup: :markup, model: :models}[kind])

    entry =
      Enum.find(entries, &(to_string(&1.name) == to_string(name))) ||
        raise ArgumentError, "unknown #{kind} #{inspect(name)}"

    models = Map.new(schema.models, &{&1.name, &1.fields})

    entry.fields
    |> objects(models, not Keyword.get(opts, :nested_only, false))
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

  defp objects(fields, models, include_local) do
    [entry] = FixtureVariants.entries([%{name: :object, fields: fields}], models)
    full = Enum.find(entry["variants"], &(&1["case"] == "full"))["props"]

    local = if include_local, do: Stream.map(entry["variants"], & &1["props"]), else: []

    nested =
      Stream.flat_map(fields, fn field ->
        name = to_string(field.name)

        if match?({kind, _} when kind in [:list, :map], field.type) or
             Map.has_key?(models, field.type) do
          field
          |> nested_values(models)
          |> Stream.map(&Map.put(full, name, &1))
        else
          []
        end
      end)

    Stream.concat(local, nested)
  end

  defp nested_values(%{type: {container, inner}} = field, models)
       when container in [:list, :map] do
    element = Map.put(field, :type, inner)
    empty = if container == :list, do: [], else: %{}

    sizes =
      if Map.has_key?(models, inner) or match?({kind, _} when kind in [:list, :map], inner),
        do: [1],
        else: [1, 3]

    varied =
      Stream.flat_map(nested_values(element, models), fn value ->
        for size <- sizes do
          collection(container, List.duplicate(value, size))
        end
      end)

    Stream.concat([[empty], varied])
  end

  defp nested_values(%{type: type}, models) when is_map_key(models, type) do
    fields = Map.fetch!(models, type)
    [entry] = FixtureVariants.entries([%{name: type, fields: fields}], models)

    representative =
      for field <- fields,
          field[:intent] in [:label, :title, :body] or field.name == :syntax or
            match?({kind, _} when kind in [:list, :map], field.type),
          do: "value:#{field.name}:"

    entry["variants"]
    |> Stream.filter(fn variant ->
      variant["case"] in ["required", "full"] or
        Enum.any?(representative, &String.starts_with?(variant["case"], &1))
    end)
    |> Stream.map(& &1["props"])
  end

  defp nested_values(field, _models), do: FixtureVariants.scalar_examples(field)
  defp collection(:list, members), do: members

  defp collection(:map, members),
    do: members |> Enum.with_index(1) |> Map.new(fn {value, i} -> {"key#{i}", value} end)
end
