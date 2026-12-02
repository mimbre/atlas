defmodule AtlasTui.View.Decision do
  @moduledoc false

  alias AtlasTui.Blocks.Box
  alias AtlasTui.Blocks.Option
  alias AtlasTui.Blocks.Panel
  alias AtlasTui.Blocks.PanelItem
  alias AtlasTui.Model
  alias AtlasTui.View.Blocks
  alias AtlasTui.View.Card
  alias AtlasTui.View.KeyLines

  import AtlasTui.View.Cells

  @kind_glyphs AtlasTui.View.Rows.kind_glyphs()

  # One option of a decision, in a card of its own (the selected one, which Enter answers,
  # on the selected surface and marked ▸): its number as an instruction's, its text and its
  # badge in its tone; each of its fields under it ("Rule: …"); then its answer as a key, as
  # far as Control projects it (Choose; none on the only proposal, `alone`, which the
  # answers' Accept takes), the main one in the primary colour, and on the selected one the
  # keys that select and answer.
  @doc false
  def block(%Option{} = option, _at, model, width, _room) do
    options = Model.options(model)
    selected = Enum.at(options, Model.chosen(options, model.choice)) == option
    content = Card.card_width(width)
    # The only proposal (`alone`) has nothing to be told from: no number.
    lead = if option.alone == true, do: "", else: "#{option.n}. "
    indent = String.duplicate(" ", 2 + display_width(lead))
    room = max(content - display_width(indent), 1)
    badge = single_line(option.badge)
    badge_style = if option.tone == "warning", do: :warning, else: :ok
    [first | rest] = detail_wrap(single_line(option.text), room)

    {first, badge_line} =
      cond do
        badge == "" ->
          {[{:bold, first}], []}

        rest == [] and display_width(first) + 2 + display_width(badge) <= room ->
          gap = String.duplicate(" ", room - display_width(first) - display_width(badge))
          {[{:bold, first}, {:plain, gap}, {badge_style, badge}], []}

        true ->
          {[{:bold, first}], [[{:plain, indent}, {badge_style, badge}]]}
      end

    mark = if selected, do: {:bold, "▸ "}, else: {:plain, "  "}

    head =
      [[mark, {:bold, lead} | first]] ++
        Enum.map(rest, &[{:plain, indent}, {:bold, &1}]) ++ badge_line

    # Each field a section: its label as a heading line, its text in full under it.
    fields =
      Enum.flat_map(option.fields, fn pair ->
        [[{:plain, indent}, {:dim, single_line(pair.label)}]] ++
          for(
            line <- detail_wrap(pair.value || "—", room),
            do: [{:plain, indent}, {:plain, line}]
          )
      end)

    # The only proposal's answer is the answers' Accept below (`alone`): none on its card.
    answer =
      if option.alone == true,
        do: [],
        else:
          for(
            line <- KeyLines.option_answer(option.answer, selected, options, model, room),
            do: [{:plain, indent} | line]
          )

    lines = head ++ fields ++ if(answer == [], do: [], else: [[] | answer])

    Card.card(lines, width, if(selected, do: :card_selected, else: :card), model)
  end

  # Control's panel where its owner decides: what is asked of them (`heading`) and the
  # title under it, how many beside it; the byline; then what it is judged on: its items
  # (the selected one marked ▸, its details in a card under them), its checks (each with a
  # mark of its state), a box (an error's heading in the error colour); and the keys there
  # are, as far as Control projects them. Its own rows line up with its cards' text.
  def block(%Panel{} = panel, _at, model, width, _room) do
    content = Card.card_width(width)
    choices = Model.panel_choices(panel)
    at = Model.panel_chosen(panel, model.choice)

    indent = fn lines ->
      for line <- lines, do: if(line == [], do: [], else: [{:plain, "  "} | line])
    end

    byline =
      case byline(panel.byline || [], DateTime.utc_now()) do
        "" -> []
        text -> Enum.map(detail_wrap(text, content), &[{:dim, &1}])
      end

    sections = [
      indent.(item_rows(panel.items || [], at, content)),
      item_details(Enum.at(panel.items || [], at), width, model),
      indent.(check_rows(panel.checks || [])),
      panel_box(panel.box, width, model),
      indent.(panel_keys(panel, choices, model, content))
    ]

    body = indent.(byline) ++ Enum.flat_map(sections, &if(&1 == [], do: [], else: [[] | &1]))

    Blocks.heading(
      Blocks.keyed(panel.heading, panel.key),
      panel.title,
      panel.aside,
      width,
      @kind_glyphs[panel.icon] || "◆"
    ) ++ body
  end

  # A panel's byline: its clauses joined, each with how long ago its `since` was.
  defp byline(clauses, now) do
    clauses
    |> Enum.map(fn clause ->
      [single_line(clause.text), age(clause.since, now)]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join(" ")
    end)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(" · ")
  end

  # A panel's items, one line each: the marker (▸ on the selected one), the key, the label.
  defp item_rows([], _at, _width), do: []

  defp item_rows(items, at, width) do
    key_width = Enum.reduce(items, 0, &max(display_width(single_line(&1.key)), &2))

    items
    |> Enum.with_index()
    |> Enum.map(fn {item, i} ->
      key = cell_pad(single_line(item.key), key_width)
      label = "  " <> single_line(item.label)

      if i == at,
        do: [{:selected, cell_pad("▸ " <> key <> label, width)}],
        else: [{:plain, "  "}, {:bold, key}, {:plain, label}]
    end)
  end

  # The details of the selected item, in a card, each under its label.
  defp item_details(%PanelItem{details: [_ | _] = details}, width, model) do
    inner = Card.card_width(width)
    label_width = Enum.reduce(details, 0, &max(display_width(single_line(&1.label)), &2))

    details
    |> Enum.flat_map(fn pair ->
      label = cell_pad(single_line(pair.label), label_width) <> " "
      hanging(label, String.trim(pair.value || ""), inner, :dim, :plain)
    end)
    |> Card.card(width, :card, model)
  end

  defp item_details(_item, _width, _model), do: []

  # Its state as a mark as well as a colour.
  @check_marks %{
    "success" => {:ok, "✓"},
    "error" => {:error, "✗"},
    "pending" => {:pending, "…"}
  }

  # A panel's checks, one line each: the mark of its state, the label, what it says.
  defp check_rows(checks) do
    label_width = Enum.reduce(checks, 0, &max(display_width(single_line(&1.label)), &2))

    for check <- checks do
      {style, mark} = @check_marks[check.state] || {:dim, "—"}

      [
        {style, mark},
        {:plain, " " <> cell_pad(single_line(check.label), label_width) <> "  "},
        {:plain, single_line(check.text)}
      ]
    end
  end

  # A panel's box: its title over its text, in a card; an error's heading in the error
  # colour (its bar in the error colour where cards are bars).
  defp panel_box(nil, _width, _model), do: []

  defp panel_box(%Box{} = box, width, model) do
    {kind, heading} = if box.tone == "error", do: {:card_error, :error}, else: {:card, :bold}

    title =
      case single_line(box.title) do
        "" -> []
        title -> [[{heading, title}]]
      end

    Card.card(title ++ text_lines(box.text || "", Card.card_width(width)), width, kind, model)
  end

  # A panel's keys, as far as Control projects them: its answers (main, no, the rest); what
  # its actions and links open; with items, the arrows and Enter that opens one.
  defp panel_keys(panel, choices, model, width) do
    keys = KeyLines.projected_keys(model)
    on = &MapSet.member?(keys, &1)

    answers =
      for answer <- KeyLines.by_weight(panel.answers || []),
          on.(answer.key),
          do: KeyLines.answer_key(answer)

    opens =
      for open <- (panel.actions || []) ++ (panel.links || []),
          on.(open.key),
          do: [{:key, open.key}, {:dim, " " <> single_line(open.label)}]

    moves =
      [
        length(choices) > 1 && {"↑↓", "choose"},
        choices != [] && {"Enter", "open"}
      ]
      |> Enum.filter(& &1)
      |> Enum.map(fn {key, what} -> [{:key, key}, {:dim, " " <> what}] end)

    KeyLines.key_lines(answers ++ opens ++ moves, width)
  end
end
