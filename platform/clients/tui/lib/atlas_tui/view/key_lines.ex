defmodule AtlasTui.View.KeyLines do
  @moduledoc false

  alias AtlasTui.Blocks.Actions
  alias AtlasTui.Blocks.Answers
  alias AtlasTui.Model

  import AtlasTui.View.Cells

  # What the viewer can answer, each on its key as far as Control projects it, the main
  # one first, then the no, then the rest (`by_weight/1`; one given with a note says so),
  # then, muted, the page's other actions (its `actions` block), then the keys of the
  # page's commands and links: ↑↓, c, y and o.
  @doc false
  def block(%Answers{} = block, _at, model, width, _room) do
    keys = projected_keys(model)

    answers =
      for answer <- by_weight(block.answers || []),
          MapSet.member?(keys, answer.key),
          do: answer_key(answer)

    others = for %Actions{} = actions <- model.blocks, item <- other_keys(actions, keys), do: item

    picks = Model.commands(model)
    commands? = Enum.any?(picks, &match?({"command", _}, &1))
    links? = Enum.any?(picks, &match?({"link", _}, &1))

    copies =
      if(length(picks) > 1, do: [{"↑↓", if(links?, do: "select", else: "command")}], else: []) ++
        if(picks != [], do: [{"c", "copy"}], else: []) ++
        if(commands?, do: [{"y", "copy all"}], else: []) ++
        if(links?, do: [{"o", "open link"}], else: [])

    copies = for {key, what} <- copies, do: [{:key, key}, {:dim, " " <> what}]

    # An answer's explanation (Reject: what declining keeps), dim under the keys.
    details =
      for answer <- block.answers || [],
          MapSet.member?(keys, answer.key),
          is_binary(answer.detail) and answer.detail != "",
          line <-
            detail_wrap(
              single_line(answer.label) <> ": " <> single_line(answer.detail),
              max(width - 4, 1)
            ),
          do: [{:dim, line}]

    for line <- key_lines(answers ++ others ++ copies, max(width - 4, 1)) ++ details,
        do: [{:plain, "   "} | line]
  end

  # What else can be done with the page's subject, quieter than its answers: in the
  # answers' key line when the page has one, else a key line of its own.
  def block(%Actions{} = block, _at, model, width, _room) do
    if Enum.any?(model.blocks, &match?(%Answers{}, &1)) do
      []
    else
      items = other_keys(block, projected_keys(model))
      for line <- key_lines(items, max(width - 4, 1)), do: [{:plain, "   "} | line]
    end
  end

  # An option's answer on its key, as far as Control projects it (`answer_key/1`: Choose);
  # on the selected option, Enter that answers it as its key does and,
  # among more options, the arrows that select; wrapped at `width`.
  @doc false
  def option_answer(answer, selected, options, model, width) do
    if MapSet.member?(projected_keys(model), answer.key) do
      [
        answer_key(answer),
        selected && [{:key, "Enter"}, {:dim, " answer"}],
        selected && length(options) > 1 && [{:key, "↑↓"}, {:dim, " select"}]
      ]
      |> Enum.filter(& &1)
      |> key_lines(width)
    else
      []
    end
  end

  # The keys the page's actions take now.
  @doc false
  def projected_keys(model) do
    for action <- AtlasTui.Interactions.active(model),
        action["props"]["available"],
        key <- action["props"]["keys"],
        into: MapSet.new(),
        do: key
  end

  # Keys (each a line of segments) one after the other, " · " between, wrapped at `width`.
  @doc false
  def key_lines(items, width) do
    used = fn line -> Enum.reduce(line, 0, fn {_, text}, n -> n + display_width(text) end) end

    items
    |> Enum.reduce([], fn item, lines ->
      case lines do
        [line | done] ->
          if used.(line) + 3 + used.(item) <= width,
            do: [line ++ [{:dim, " · "} | item] | done],
            else: [item, line | done]

        [] ->
          [item]
      end
    end)
    |> Enum.reverse()
  end

  # The page's other actions on their keys, muted, as far as Control projects them.
  defp other_keys(%Actions{actions: actions}, keys) do
    for action <- actions || [],
        MapSet.member?(keys, action.key),
        do: [{:muted, action.key}, {:muted, " " <> single_line(action.label)}]
  end

  # An answer on its key: the main one and the no in the primary colour, the rest dim.
  @doc false
  def answer_key(answer) do
    style = if answer.weight in ["main", "decline", "no"], do: :info, else: :dim
    [{:key, answer.key}, {style, " " <> single_line(answer.label)}]
  end

  # Answers in the order a key line shows them: the main one, the no, then the rest in
  # Control's order.
  @doc false
  def by_weight(answers),
    do: Enum.sort_by(answers, &Map.get(%{"main" => 0, "decline" => 1, "no" => 1}, &1.weight, 2))
end
