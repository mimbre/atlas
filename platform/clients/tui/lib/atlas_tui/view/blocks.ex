defmodule AtlasTui.View.Blocks do
  @moduledoc false

  alias AtlasTui.Blocks.Actions
  alias AtlasTui.Blocks.Answers
  alias AtlasTui.Blocks.Confirm
  alias AtlasTui.Blocks.Fallback
  alias AtlasTui.Blocks.Form
  alias AtlasTui.Blocks.Header
  alias AtlasTui.Blocks.Instruction
  alias AtlasTui.Blocks.Item
  alias AtlasTui.Blocks.List, as: ListBlock
  alias AtlasTui.Blocks.Option
  alias AtlasTui.Blocks.Panel
  alias AtlasTui.Blocks.Plan
  alias AtlasTui.Blocks.Text, as: TextBlock
  alias AtlasTui.Text
  alias AtlasTui.View.Card
  alias AtlasTui.View.Decision
  alias AtlasTui.View.Forms
  alias AtlasTui.View.Instructions
  alias AtlasTui.View.KeyLines
  alias AtlasTui.View.Rows

  import AtlasTui.View.Cells

  @label_width AtlasTui.View.Cells.label_width()
  @kind_glyphs AtlasTui.View.Rows.kind_glyphs()

  @doc false
  def block(%ListBlock{} = block, at, model, width, room),
    do: Rows.block(block, at, model, width, room)

  def block(%AtlasTui.Blocks.Groups{} = block, at, model, width, room),
    do: Rows.block(block, at, model, width, room)

  def block(%Option{} = block, at, model, width, room),
    do: Decision.block(block, at, model, width, room)

  def block(%Panel{} = block, at, model, width, room),
    do: Decision.block(block, at, model, width, room)

  # A page's header and optional state line with its compact age.
  def block(%Header{} = header, _at, model, width, _room) do
    heading(
      keyed(header.eyebrow, header.key),
      header.title,
      nil,
      width,
      @kind_glyphs[header.icon] || "◆"
    ) ++ state_line(header, model, width)
  end

  def block(%TextBlock{} = text, _at, model, width, _room)
      when text.syntax == "markdown" do
    label = single_line(text.label)

    label_lines =
      if label == "", do: [], else: [[{if(text.role == "error", do: :error, else: :dim), label}]]

    inner = if text.role == "error", do: Card.card_width(width), else: max(width - 4, 1)
    lines = AtlasTui.Markdown.render(text.text || "", inner, &display_width/1)

    since =
      case age(text.since, model.now || DateTime.utc_now()) do
        "" -> []
        "today" -> [[{:dim, "just now"}]]
        value -> [[{:dim, value <> " ago"}]]
      end

    if text.role == "error" do
      Card.card(label_lines ++ lines ++ since, width, :card_error, model)
    else
      for line <- label_lines ++ lines ++ since, do: [{:plain, "   "} | line]
    end
  end

  # What went wrong (`role` error): a card, its label as a heading in the error colour over
  # its text (the label says what it is, not the colour alone).
  def block(%TextBlock{role: "error"} = text, _at, model, width, _room) do
    heading =
      case single_line(text.label) do
        "" -> []
        label -> [[{:error, label}]]
      end

    lines = heading ++ text_lines(text_words(text, model), Card.card_width(width))
    Card.card(lines, width, :card_error, model)
  end

  # A paragraph, dim, after its label when it has one and with how long ago its `since` was; its
  # lines under the first.
  def block(%TextBlock{} = text, _at, model, width, _room) do
    label = if single_line(text.label) == "", do: "", else: single_line(text.label) <> ": "

    for line <- hanging(label, text_words(text, model), max(width - 4, 1), :dim, :dim),
        do: [{:plain, "   "} | line]
  end

  def block(%Instruction{} = block, at, model, width, room),
    do: Instructions.block(block, at, model, width, room)

  def block(%Answers{} = block, at, model, width, room),
    do: KeyLines.block(block, at, model, width, room)

  def block(%Actions{} = block, at, model, width, room),
    do: KeyLines.block(block, at, model, width, room)

  # Values keep their line breaks and blank lines; a heading line (`#`) is bold. A value
  # without a label (prose, such as what a worker said) takes the whole width.
  def block(%Item{} = item, _at, _model, width, _room) do
    fields =
      Enum.flat_map(item.fields, fn pair ->
        label = single_line(pair.label)
        bare = label == ""
        stacked = not bare and (width < 40 or display_width(label) >= @label_width)

        padding =
          cond do
            bare -> min(3, max(width - 2, 0))
            stacked -> min(5, max(width - 2, 0))
            true -> @label_width + 3
          end

        indent = String.duplicate(" ", padding)
        value_width = max(width - padding, 1)

        rows =
          if Map.get(pair, :syntax) == "markdown" do
            AtlasTui.Markdown.render(pair.value || "—", value_width, &display_width/1)
          else
            Enum.map(detail_wrap(pair.value || "—", value_width), &[text_row(&1)])
          end

        [first | rest] = if rows == [], do: [[]], else: rows

        heading =
          cond do
            bare ->
              [[{:plain, indent} | first]]

            stacked ->
              prefix = String.duplicate(" ", min(3, max(width - 2, 0)))

              Enum.map(detail_wrap(label <> ":", max(width - byte_size(prefix), 1)), fn line ->
                [{:dim, prefix <> line}]
              end) ++ [[{:plain, indent} | first]]

            true ->
              [[{:dim, "   " <> cell_pad(label, @label_width)} | first]]
          end

        origin =
          for line <- detail_wrap(origin_text(pair.origin), value_width),
              line != "",
              do: [{:plain, indent}, {:dim, line}]

        heading ++ Enum.map(rest, &[{:plain, indent} | &1]) ++ origin
      end)

    # An item without a title (the details of a page whose header has it): its fields only.
    if(item.title in [nil, ""], do: [], else: title(item.title, width) ++ [[]]) ++ fields
  end

  def block(%Form{} = block, at, model, width, room),
    do: Forms.block(block, at, model, width, room)

  def block(%Confirm{} = confirm, _at, _model, width, _room) do
    title(confirm.title, width) ++
      [[]] ++
      Enum.map(Text.wrap(confirm.text, width - 4), &[{:plain, "   " <> &1}])
  end

  # An agent's plan: what was asked, what it says, and each step with the values of the
  # form it fills. The selected step is the one space, e and the arrows act on.
  def block(%Plan{} = plan, _at, model, width, _room) do
    about =
      [
        {"You asked", plan.request},
        {"Before", plan.before},
        {"By", plan.by},
        {"It says", plan.summary}
      ]
      |> Enum.reject(fn {_, value} -> value in [nil, ""] end)
      |> Enum.flat_map(fn {label, value} ->
        [first | rest] = Text.wrap(value, width - @label_width - 4)

        [
          [{:dim, "   " <> pad(label, @label_width)}, {:plain, first}]
          | Enum.map(rest, &[{:plain, String.duplicate(" ", @label_width + 3) <> &1}])
        ]
      end)

    steps =
      plan.steps
      |> Enum.with_index()
      |> Enum.flat_map(fn {step, i} ->
        selected = plan.state == "proposed" and i == model.steps.selected
        step_lines(step, selected, width)
      end)

    title(plan.title, width) ++ [[]] ++ about ++ [[]] ++ steps
  end

  def block(%AtlasTui.Blocks.Unknown{} = example, at, model, width, room),
    do: block(plainly(example), at, model, width, room)

  # A block this TUI does not know, or cannot draw as its type: what it says, plainly.
  def block(%Fallback{title: nil, lines: [], type: type}, _at, _model, _width, _room),
    do: [[{:dim, "   (a #{type || "?"} block this TUI cannot show)"}]]

  def block(%Fallback{title: title, lines: lines}, _at, _model, width, _room) do
    heading = if title, do: [[{:bold, " " <> single_line(title)}]], else: []

    heading ++
      Enum.flat_map(lines, fn line ->
        Enum.map(Text.wrap(line, max(width - 4, 1)), &[{:plain, "   " <> &1}])
      end)
  end

  @doc false
  def plainly(%Fallback{} = fallback), do: fallback

  def plainly(block) do
    {title, lines} = AtlasTui.Blocks.plain(props(block))
    %Fallback{type: type_name(block), title: title, lines: lines}
  end

  # A decoded block as its props: string keys, nested structs as maps.
  defp props(%_{} = struct), do: struct |> Map.from_struct() |> props()

  defp props(map) when is_map(map), do: Map.new(map, fn {k, v} -> {to_string(k), props(v)} end)

  defp props(list) when is_list(list), do: Enum.map(list, &props/1)

  defp props(value), do: value

  defp type_name(block),
    do: block.__struct__ |> Module.split() |> List.last() |> Macro.underscore()

  # What a panel asks, with the key of the fact it is about: "TO ACCEPT · UC-03".
  @doc false
  def keyed(heading, key) when key in [nil, ""], do: heading

  def keyed(heading, key) when heading in [nil, ""], do: single_line(key)

  def keyed(heading, key), do: heading <> " · " <> single_line(key)

  defp state_line(header, model, width) do
    text =
      [single_line(header.detail), age(header.since, model.now || DateTime.utc_now())]
      |> Enum.reject(&(&1 == ""))
      |> Enum.join(" · ")

    if text == "",
      do: [],
      else: for(line <- detail_wrap(text, max(width - 1, 1)), do: [{:plain, " "}, {:dim, line}])
  end

  # A page's or a decision's heading: its eyebrow (what is asked of its owner, with the
  # fact's key) after its mark (◆, or the kind's glyph), bold light blue, `aside` dim at its
  # right where it fits (else under the title); the title bold under it. No bar: the page's
  # background.
  @doc false
  def heading(eyebrow, title, aside, width, mark) do
    inner = max(width - 1, 1)
    lead = if single_line(eyebrow) == "", do: mark, else: mark <> " " <> single_line(eyebrow)
    aside = single_line(aside)
    [first | rest] = detail_wrap(lead, inner)
    room = inner - display_width(first) - 2
    beside = aside != "" and rest == [] and display_width(aside) <= room

    top =
      if beside,
        do: [
          {:eyebrow, first},
          {:plain, cell_pad("", room + 2 - display_width(aside))},
          {:dim, aside}
        ],
        else: [{:eyebrow, first}]

    under = if aside == "" or beside, do: [], else: [[{:dim, aside}]]

    titles =
      case single_line(title) do
        "" -> []
        title -> for line <- detail_wrap(title, inner), do: [{:bold, line}]
      end

    for line <- [top | Enum.map(rest, &[{:eyebrow, &1}])] ++ titles ++ under,
        do: [{:plain, " "} | line]
  end

  # A paragraph's text with how long ago its `since` was.
  defp text_words(text, model) do
    words = String.trim(text.text || "")

    case age(text.since, model.now || DateTime.utc_now()) do
      "" -> words
      "today" -> words <> " · just now"
      age -> words <> " · " <> age <> " ago"
    end
  end

  @step_marks %{
    "proposed" => {:ok, "[✓]"},
    "dropped" => {:dim, "[ ]"},
    "blocked" => {:error, "[!]"},
    "running" => {:pending, "[…]"},
    "stored" => {:ok, "[✓]"},
    "refused" => {:error, "[✗]"},
    "not_run" => {:dim, "[-]"}
  }

  # A step: its mark and the form's title, its values, why, and what became of it.
  defp step_lines(step, selected, width) do
    {tone, mark} = @step_marks[step.state] || {:dim, "[?]"}
    dim = step.state in ["dropped", "not_run"]
    head_style = if selected, do: :selected, else: if(dim, do: :dim, else: :bold)
    marker = if selected, do: " › ", else: "   "

    head = [
      {head_style, marker},
      {if(selected, do: :selected, else: tone), mark},
      {head_style, " #{step.n}. #{step.label}"}
    ]

    values =
      for input <- step.inputs || [],
          row <- value_rows(input, width) do
        row
      end

    why =
      if step.why,
        do: Enum.map(Text.wrap("why: " <> step.why, width - 9), &[{:dim, "       " <> &1}]),
        else: []

    detail =
      case step.detail do
        nil ->
          []

        text ->
          style =
            %{"blocked" => :error, "refused" => :error, "not_run" => :dim}[step.state] || :ok

          Enum.map(Text.wrap(text, width - 9), &[{style, "       " <> &1}])
      end

    [head] ++ values ++ why ++ detail ++ [[]]
  end

  # A value of a step, at most a few rows; the rest is one edit (e) away.
  @value_rows 3

  defp value_rows(input, width) do
    label = "       " <> pad(input.label, @label_width - 3) <> " "
    rows = Text.wrap(input.value || "—", width - String.length(label) - 2)
    shown = Enum.take(rows, @value_rows)

    shown =
      if length(rows) > @value_rows, do: List.update_at(shown, -1, &(&1 <> " …")), else: shown

    indent = String.duplicate(" ", String.length(label))

    shown
    |> Enum.with_index()
    |> Enum.map(fn
      {row, 0} -> [{:dim, label}, {:plain, row}]
      {row, _} -> [{:plain, indent <> row}]
    end)
  end

  defp text_row("#" <> _ = row), do: {:bold, row}

  defp text_row(row), do: {:plain, row}

  @doc "A link's origin in a line: `since 3 Nov 15:10 · by melle · why`; empty without one."
  def origin_text(nil), do: ""

  def origin_text(origin) do
    since =
      case DateTime.from_iso8601(origin.since || "") do
        {:ok, at, _} -> "since " <> local(at)
        _ -> nil
      end

    by = origin.by && "by " <> origin.by
    [since, by, origin.cause] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(" · ")
  end

  # In this machine's local time: "3 Nov 15:10".
  defp local(at) do
    {{y, mo, d}, {h, mi, _}} =
      at
      |> DateTime.to_naive()
      |> NaiveDateTime.to_erl()
      |> :calendar.universal_time_to_local_time()

    Calendar.strftime(NaiveDateTime.from_erl!({{y, mo, d}, {h, mi, 0}}), "%-d %b %H:%M")
  end
end
