defmodule AtlasTui.View.Scroll do
  @moduledoc false

  alias AtlasTui.Model

  @surfaces AtlasTui.Palette.surfaces()

  # `room` lines of `lines`, from where they are scrolled to (by hand, or to keep the
  # selected row in sight); when they are more than fit, the last says how many more.
  @doc false
  def scrolled(lines, scrolled, room) do
    total = length(lines)
    cut = total > room
    shown = if cut, do: room - 1, else: room
    last = max(total - shown, 0)
    selected = Enum.find_index(lines, &selected_line?/1)

    start =
      cond do
        not cut -> 0
        scrolled != nil -> min(scrolled, last)
        selected != nil -> (selected - div(shown, 2)) |> min(last) |> max(0)
        true -> 0
      end

    visible = Enum.slice(lines, start, shown)
    below = total - start - length(visible)

    more =
      [
        start > 0 && "↑ #{count(start, "line")} above",
        below > 0 && "… #{count(below, "more line")}"
      ]
      |> Enum.filter(& &1)

    body =
      visible ++
        if(cut, do: [[{:dim, "   " <> Enum.join(more, " · ")}]], else: []) ++
        List.duplicate([], max(room - length(visible) - if(cut, do: 1, else: 0), 0))

    {body, cut, %{start: start, last: last, step: max(shown - 1, 1)}}
  end

  defp count(n, noun), do: "#{n} #{noun}#{if n == 1, do: "", else: "s"}"

  # A page longer than the screen: the focus of a form, or the selected row of a list,
  # stays in sight until the page is scrolled by hand (a page about one fact starts at
  # its top); arrows follow the selection again. Its bounds are kept as the viewport of
  # the page not in parts (`nil`), so paging moves on from what is shown.
  @doc false
  def window(lines, model, room) when length(lines) > room do
    last = length(lines) - room

    focus = Enum.find_index(lines, &cursor_line?/1) || Enum.find_index(lines, &selected_line?/1)
    follow = focus != nil and (model.scroll == nil or Model.form(model) != nil)
    start = if follow, do: focus - div(room, 2), else: model.scroll || 0
    start = start |> min(last) |> max(0)

    {Enum.slice(lines, start, room), %{start: start, last: last, step: max(room - 1, 1)}}
  end

  def window(lines, _model, _room), do: {lines, nil}

  defp cursor_line?(line), do: Enum.any?(line, &match?({:cursor, _}, &1))

  defp selected_line?(line), do: Enum.any?(line, fn {style, _} -> selected_style?(style) end)

  # The selection, as it is, muted (`{:selected, :muted}`) or on a card (`{:card, :selected}`).
  defp selected_style?({:inbox_subject, style}), do: selected_style?(style)

  defp selected_style?(:selected), do: true

  defp selected_style?({:selected, _}), do: true

  defp selected_style?({surface, style}) when surface in @surfaces, do: selected_style?(style)

  defp selected_style?(_style), do: false
end
