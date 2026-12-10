defmodule AtlasTui.View.ActionBar do
  @moduledoc """
  The action bar: the bottom line while an item the viewer has a step on is open (its
  `header`'s `step`, their Assignment's expected text), in one column or beside the list,
  whichever column has the focus; its keys act on that item from either.

       ◆ Accept its use cases   a Accept   n Not accepted   s Suggest   │   f Forward     ? Keys

  Left the step, with its kind's icon; then its Finished outcomes (answers and actions of
  role `outcome`) in the answers' style; a separator; then passing it on (role `pass_on`:
  Forward, Back to <sender>), quieter; right the legend's key. Only what Control projects
  on a key the viewer can press now. Edits (no role) are not in it: the legend lists them.

  It never wraps. When it does not fit, passing on gives way first, from its right, then
  the outcomes, from theirs; where something went, `…` says so. Then the step is cut.
  """

  alias AtlasTui.Blocks.{Actions, Answers, Header, Item, Option, Panel}
  alias AtlasTui.{Interactions, Legend, Model}
  alias AtlasTui.View.KeyLines

  import AtlasTui.View.Cells

  @glyphs AtlasTui.View.Rows.kind_glyphs()
  @gap "   "
  @option_label 24

  @doc "The bar for `model` as one line of segments `width` wide, or nil without a step."
  def line(%Model{} = model, width) do
    with "browse" <- Interactions.content_context(model),
         %Header{step: step} = header <- Enum.find(model.blocks, &step?/1) do
      {outcomes, passing} = actions(model)

      keys =
        case Legend.opener(model) do
          nil -> []
          action -> [{:key, hd(action["props"]["keys"])}, {:dim, " " <> action["props"]["label"]}]
        end

      glyph = @glyphs[header.icon] || "◆"
      fitted(glyph, single_line(step), outcomes, passing, keys, width)
    else
      _ -> nil
    end
  end

  defp step?(%Header{step: step}), do: single_line(step) != ""
  defp step?(_block), do: false

  # The page's outcomes and passing on that the viewer can press now, as `{key, label}` in
  # Control's order, each once: an answer and the page action it stands for, `0` and the
  # recommended choice, are one; the only proposal's card is the answers' Accept; an
  # option's Choose says which option.
  defp actions(model) do
    pressable = KeyLines.projected_keys(model)

    answers =
      Enum.flat_map(model.blocks, fn
        %Answers{answers: answers} ->
          answers || []

        %Option{answer: answer, alone: alone} = option when answer != nil and alone != true ->
          [%{answer | label: option_label(option)}]

        %Panel{answers: answers} ->
          answers || []

        _ ->
          []
      end)

    actions =
      Enum.flat_map(model.blocks, fn
        %Item{actions: actions} -> actions || []
        %Actions{actions: actions} -> actions || []
        _ -> []
      end)

    {outcomes, passing} =
      (answers ++ actions)
      |> Enum.filter(&(&1.role in ["outcome", "pass_on"] and MapSet.member?(pressable, &1.key)))
      |> Enum.uniq_by(&{&1.to, &1.submit_to})
      |> Enum.split_with(&(&1.role == "outcome"))

    shown = fn entries -> for entry <- entries, do: {entry.key, single_line(entry.label)} end
    {shown.(outcomes), shown.(passing)}
  end

  # An option's answer says which option: its text, short; else the answer's label.
  defp option_label(%Option{text: text, answer: answer}) do
    case single_line(text) do
      "" -> answer.label
      text -> cell_cut(text, @option_label)
    end
  end

  # The bar at `width`: everything when it fits; else the step at most a third of it, with
  # as many outcomes and as much passing on as fit; else the step alone, cut to fit. Then at
  # least a gap, and the legend's key at the right.
  defp fitted(glyph, step, outcomes, passing, keys, width) do
    room = width - width_of(keys) - String.length(@gap)
    all = {length(outcomes), length(passing)}
    short = cell_cut(step, max(div(width, 3), 16))

    fewer =
      Enum.map(length(passing)..0//-1, &{length(outcomes), &1}) ++
        Enum.map((length(outcomes) - 1)..0//-1, &{&1, 0})

    left =
      [{step, all} | for(shown <- fewer, shown != {0, 0}, do: {short, shown})]
      |> Stream.map(fn {step, shown} -> left(glyph, step, outcomes, passing, shown, all) end)
      |> Enum.find(&(width_of(&1) <= room))

    left = left || cut(left(glyph, step, outcomes, passing, {0, 0}, all), room)
    gap = String.duplicate(" ", max(width - width_of(left) - width_of(keys), 1))
    left ++ [{:plain, gap}] ++ keys
  end

  # The left of the bar with `o` of the outcomes and `p` of passing on.
  defp left(glyph, step, outcomes, passing, {o, p}, {all_o, all_p}) do
    more = [{:dim, "…"}]

    outcome_items =
      for({key, label} <- Enum.take(outcomes, o), do: [{:key, key}, {:info, " " <> label}]) ++
        if(o < all_o or (p == 0 and all_p > 0), do: [more], else: [])

    passing_items =
      if p > 0,
        do:
          [[{:dim, "│"}]] ++
            for(
              {key, label} <- Enum.take(passing, p),
              do: [{:muted, key}, {:muted, " " <> label}]
            ) ++
            if(p < all_p, do: [more], else: []),
        else: []

    [{:plain, " "}, {:eyebrow, glyph <> " "}, {:bold, step}] ++
      Enum.flat_map(outcome_items ++ passing_items, &[{:plain, @gap} | &1])
  end

  # Nothing left but the step: the step cut to fit.
  defp cut([lead, mark, {:bold, step} | rest] = left, room) do
    over = width_of(left) - room

    if over <= 0,
      do: left,
      else: [lead, mark, {:bold, cell_cut(step, max(display_width(step) - over, 1))} | rest]
  end

  defp width_of(segments), do: segments |> Enum.map_join(&elem(&1, 1)) |> display_width()
end
