defmodule AtlasFactsBoundary.Generator do
  @moduledoc """
  Compile the Facts ingress contract against a composition's served schema. The generated
  operation selects the collection from the model and invokes the store's reader; its
  metadata describes the same kinds, properties and outgoing relations. It does not
  validate or discard stored values: existing reads retain their behavior.
  """

  def body(schema, %{operation: :read_one, kinds: :all, fields: :all, relations: :all}) do
    kinds = kinds(schema["entities"] || %{}, schema["relations"] || %{})

    clauses =
      for {kind, %{plural: plural}} <- kinds do
        quote do
          def facts_read_one(unquote(kind), key, reader), do: reader.(unquote(plural), key)
        end
      end

    boundary = %{kinds: kinds, types: schema["types"] || %{}}

    quote do
      @doc "The composed kinds, fields, types and outgoing relations of the Facts read."
      def facts_boundary, do: unquote(Macro.escape(boundary))

      @doc false
      unquote_splicing(clauses)

      def facts_read_one(kind, _key, _reader),
        do: raise(ArgumentError, "unknown Facts boundary kind: #{inspect(kind)}")
    end
  end

  defp kinds(entities, relations) do
    Map.new(entities, fn {kind, entity} ->
      outgoing =
        relations
        |> Enum.filter(fn {_name, relation} -> kind in (relation["from"] || []) end)
        |> Map.new()

      {kind,
       %{plural: entity["plural"], fields: entity["properties"] || %{}, relations: outgoing}}
    end)
  end
end
