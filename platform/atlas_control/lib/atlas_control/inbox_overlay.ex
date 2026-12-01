defmodule AtlasControl.InboxOverlay do
  @moduledoc """
  Overlay captured inbox evidence on rows already selected by Pages. Unknown rows keep
  their original positions and have no invented read state.
  """

  alias AtlasControl.Pages

  @doc "Apply a successful `_inbox` response to a page for one work scope."
  def apply(page, scope, %{"entries" => entries}) when is_list(entries) do
    index =
      Enum.reduce(entries, %{}, fn
        %{
          "scope" => ^scope,
          "subject_kind" => kind,
          "subject_key" => key,
          "started_at" => started,
          "key" => occurrence,
          "read" => read
        },
        acc
        when is_binary(kind) and is_binary(key) and is_binary(started) and
               is_binary(occurrence) and is_boolean(read) ->
          case DateTime.from_iso8601(started) do
            {:ok, at, _} ->
              entry = {DateTime.to_unix(at, :microsecond), occurrence, read}
              Map.update(acc, {kind, key}, entry, &max(&1, entry))

            _ ->
              acc
          end

        _, acc ->
          acc
      end)

    Map.update!(page, "blocks", &Enum.map(&1, fn block -> overlay_block(block, index) end))
  end

  def apply(page, _scope, _answer), do: page

  defp overlay_block(%{"type" => "list", "props" => %{"rows" => rows} = props} = block, index)
       when is_list(rows) do
    known =
      rows
      |> Enum.flat_map(fn row ->
        case entry(row, index) do
          nil -> []
          {at, occurrence, read} -> [{at, occurrence, Map.put(row, "unread", not read)}]
        end
      end)
      |> Enum.sort_by(fn {at, occurrence, _} -> {at, occurrence} end, :desc)

    {rows, _} =
      Enum.map_reduce(rows, known, fn row, remaining ->
        case {entry(row, index), remaining} do
          {nil, _} -> {row, remaining}
          {_, [{_, _, sorted} | rest]} -> {sorted, rest}
        end
      end)

    %{block | "props" => %{props | "rows" => rows}}
  end

  defp overlay_block(block, _index), do: block

  defp entry(%{"to" => path}, index) when is_binary(path) do
    case Pages.route(path) do
      {:item, kind, key} -> index[{kind, key}]
      _ -> nil
    end
  end

  defp entry(_, _), do: nil
end
