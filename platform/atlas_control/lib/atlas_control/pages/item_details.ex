defmodule AtlasControl.Pages.ItemDetails do
  @moduledoc false

  require AtlasControl.Blocks, as: Blocks

  alias AtlasControl.Pages.Kinds
  alias AtlasControl.Pages.Values

  @doc false
  def without_page_content(item, k, spec, fact) do
    names = [k.primary, get_in(spec, ["intro", "field"]) | List.wrap(spec["sections"])]

    shown =
      for name <- names,
          f = Kinds.field(k, name),
          f != nil,
          fact["values"][name] not in [nil, ""],
          do: f.label

    absent =
      for group <- List.wrap(spec["details"]),
          name <- List.wrap(group["fields"]),
          f = Kinds.field(k, name),
          f != nil,
          fact["values"][name] in [nil, ""],
          do: f.label

    update_in(item, ["props", "fields"], fn fields ->
      Enum.reject(fields, fn pair ->
        pair["label"] in shown or (pair["label"] in absent and is_nil(pair["origin"]))
      end)
    end)
  end

  @doc false
  def without_page_answers(item, %{"choose" => true}, _next),
    do: put_in(item, ["props", "actions"], [])

  def without_page_answers(item, _panel, next) do
    keys = Enum.map(next, & &1["key"])

    update_in(
      item,
      ["props", "actions"],
      &Enum.reject(&1 || [], fn action -> action["key"] in keys end)
    )
  end

  @doc false
  def details_part([]), do: []

  def details_part(blocks) do
    [{first, _} | _] = blocks
    {last, _} = List.last(blocks)
    [Blocks.part(first, last, title: "Details", role: "details")]
  end

  # A declared page may group its existing pairs; anything not named stays in the item.
  @doc false
  def page_details_with_actions(m, k, %{"details" => groups}, item) when is_list(groups),
    do: panel_detail_blocks(m, k, groups, item)

  def page_details_with_actions(m, k, spec, item) do
    [{"item", block}] = page_detail_blocks(m, k, spec, item)
    [{"item", put_in(block, ["props", "actions"], item["props"]["actions"])}]
  end

  @doc false
  def page_detail_blocks(m, k, %{"details" => groups}, item) when is_list(groups) do
    {blocks, rest} =
      groups
      |> Enum.with_index()
      |> Enum.map_reduce(item["props"]["fields"] || [], fn {group, index}, fields ->
        labels =
          for name <- List.wrap(group["fields"]),
              f = Kinds.field(k, name),
              f != nil,
              do: f.label

        labels =
          labels ++
            for name <- List.wrap(group["relations"]),
                r = Kinds.rel(m, name),
                r != nil,
                do: String.capitalize(r.label)

        {selected, remaining} = Enum.split_with(fields, &(&1["label"] in labels))

        block =
          if selected == [],
            do: [],
            else: [
              {"page-detail-#{index}", Blocks.item(title: group["title"], fields: selected)}
            ]

        {block, remaining}
      end)

    other =
      item
      |> put_in(["props", "title"], "Other details")
      |> put_in(["props", "fields"], rest)
      |> put_in(["props", "actions"], [])

    remaining =
      if rest == [] and item["props"]["links"] in [nil, []], do: [], else: [{"item", other}]

    List.flatten(blocks) ++ remaining
  end

  def page_detail_blocks(_m, _k, _spec, item),
    do: [{"item", item |> put_in(["props", "title"], "") |> put_in(["props", "actions"], [])}]

  @doc false
  def panel_detail_blocks(m, k, groups, item) do
    blocks = page_detail_blocks(m, k, %{"details" => groups}, item)
    actions = item["props"]["actions"] || []

    case Enum.find_index(blocks, &(elem(&1, 0) == "item")) do
      nil ->
        other =
          item
          |> put_in(["props", "title"], "Other details")
          |> put_in(["props", "fields"], [])

        blocks ++ [{"item", other}]

      index ->
        List.update_at(blocks, index, fn {id, block} ->
          {id, put_in(block, ["props", "actions"], actions)}
        end)
    end
  end

  # The fields a page shows of a fact: those a user may set, and the others once they have a
  # value. `made` names those a component's values are made from (the fact's key), and the
  # fields a flow keeps to itself: not shown.
  @doc false
  def own_fields(k, fact, made) do
    Enum.flat_map(k.fields, fn f ->
      value = fact["values"][f.name]

      # A field only a connector or the system fills shows only once it has a value.
      if f.name not in made and (f.settable or value not in [nil, ""]),
        do: [
          Blocks.pair(
            label: f.label,
            value: Values.show(f, value) <> Values.late(k, fact, f.name),
            syntax: Map.get(f, :syntax)
          )
        ],
        else: []
    end)
  end
end
