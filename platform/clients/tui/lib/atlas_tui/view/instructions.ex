defmodule AtlasTui.View.Instructions do
  @moduledoc false

  alias AtlasTui.Blocks.Instruction
  alias AtlasTui.Model
  alias AtlasTui.View.Card

  import AtlasTui.View.Cells

  # One numbered step, in full, in a card: a mark column (▸ beside the selected command or
  # link of the page), a number column as wide as the page's widest number, so every
  # step's number and text line up, then its lines in the order written, a blank line where
  # the kind changes. Text is bold; a command is plain behind a bar, the selected one
  # highlighted; a link is a muted ↗ and its address in `:route` (`link_rows/3`), the
  # selected one highlighted; a route is a muted ⌘ and its parts (`route_rows/2`). The
  # same in both themes.
  @doc false
  def block(%Instruction{} = step, _at, model, width, _room) do
    widest = Enum.max([step.n | for(%Instruction{n: n} <- model.blocks, do: n)])
    numbers = display_width("#{widest}. ")
    text_width = max(Card.card_width(width) - 2 - numbers, 1)
    selected = Model.command(model)

    first =
      length(Model.commands(%{model | blocks: Enum.take_while(model.blocks, &(&1 != step))}))

    {runs, _} =
      step.lines
      |> Enum.chunk_by(& &1.kind)
      |> Enum.map_reduce(first, fn run, at ->
        Enum.flat_map_reduce(run, at, fn
          %{kind: "command", text: command}, at ->
            {command_rows(command, at == selected, text_width), at + 1}

          %{kind: "link", text: url}, at ->
            {link_rows(url, at == selected, text_width), at + 1}

          line, at ->
            {for(row <- instruction_rows(line, text_width), do: {false, row}), at}
        end)
      end)

    rows =
      case runs |> Enum.intersperse([{false, []}]) |> Enum.concat() do
        [] -> [{false, []}]
        rows -> rows
      end

    lines =
      for {{marked, row}, i} <- Enum.with_index(rows) do
        mark = if marked, do: {:bold, "▸ "}, else: {:plain, "  "}
        number = if i == 0, do: "#{step.n}. ", else: ""
        [mark, {:bold, String.pad_trailing(number, numbers)} | row]
      end

    Card.card(lines, width, :card, model)
  end

  # A command of an instruction behind a bar, as `{marked, row}`: the first row of the
  # selected one is marked (▸) and it is highlighted.
  defp command_rows(command, selected, width) do
    style = if selected, do: :selected, else: :plain

    for {line, i} <- Enum.with_index(detail_wrap(command || "", max(width - 2, 1))),
        do: {selected and i == 0, [{:border, "▎ "}, {style, line}]}
  end

  # A link of an instruction, as `{marked, row}`: a muted ↗, then its address in `:route`
  # (the selected one highlighted, its first row marked ▸), wrapped under itself.
  defp link_rows(url, selected, width) do
    style = if selected, do: :selected, else: :route

    for {line, i} <- Enum.with_index(detail_wrap(url || "", max(width - 2, 1))),
        do:
          {selected and i == 0,
           [if(i == 0, do: {:dim, "↗ "}, else: {:plain, "  "}), {style, line}]}
  end

  defp instruction_rows(%{kind: "route", parts: parts}, width), do: route_rows(parts || [], width)

  defp instruction_rows(%{text: text}, width),
    do: for(line <- detail_wrap(text || "", width), do: [{:bold, line}])

  # A route: a muted ⌘, then its parts bold in `:route`, a muted › between them. A route
  # too long for its row goes on at a separator: the next row starts with that › under
  # the first part. A part too long for a row of its own wraps, under itself.
  defp route_rows(parts, width) do
    {rows, row, _used} =
      parts
      |> Enum.with_index()
      |> Enum.reduce({[], [{:dim, "⌘ "}], 2}, fn {part, index}, {rows, row, used} ->
        need = display_width(part)

        cond do
          index == 0 and used + need <= width ->
            {rows, row ++ [{:route, part}], used + need}

          index > 0 and used + 3 + need <= width ->
            {rows, row ++ [{:dim, " › "}, {:route, part}], used + 3 + need}

          true ->
            {rows, lead} =
              if index == 0, do: {rows, row}, else: {[row | rows], [{:plain, "  "}, {:dim, "› "}]}

            [first | rest] = detail_wrap(part, max(width - 4, 1))

            Enum.reduce(
              rest,
              {rows, lead ++ [{:route, first}],
               if(index == 0, do: 2, else: 4) + display_width(first)},
              fn piece, {rows, row, _used} ->
                {[row | rows], [{:plain, "    "}, {:route, piece}], 4 + display_width(piece)}
              end
            )
        end
      end)

    Enum.reverse([row | rows])
  end
end
