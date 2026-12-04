defmodule AtlasTui.View.Rows do
  @moduledoc false

  alias AtlasTui.Blocks.List, as: ListBlock
  alias AtlasTui.Columns

  import AtlasTui.View.Cells

  # Beside the label of a row Control marks pending (docs/design/page-freshness.md §2.3).
  @pending_mark "  ⋯ being processed"

  # How such a row looks: muted (faint), muted inside the highlight when selected; the
  # mark itself keeps the pending colour, so the eye still catches it.
  @pending_style :muted

  # A row's icon identifies its kind and takes Control's status tone. Unknown kinds
  # retain a dot when a tone is known, so their status is not lost.
  @dot "●"

  @tone_styles %{
    "attention" => :tone_attention,
    "active" => :tone_active,
    "waiting" => :tone_waiting,
    "done" => :tone_done
  }

  # Filled glyphs distinguish common kinds without a second status dot.
  @kind_glyphs %{
    "scales" => "◆",
    "checklist" => "■",
    "frame" => "▰",
    "route" => "▲",
    "ticket" => "•",
    "sparkles" => "✦",
    "gears" => "✹",
    "figure" => "✚",
    "hammer" => "▪",
    "merge" => "⇄",
    "magnifier" => "◉",
    "flask" => "▼",
    "upgrade" => "↑",
    "history" => "▶"
  }

  @doc false
  def kind_glyphs, do: @kind_glyphs

  # A title keeps at least this many cells (or all of its own) before the age column goes.
  @title_floor 40

  @column_title_floor 20

  # Narrower than this, a list's rows keep only their icon, key and title.
  @narrow 80

  # One physical line per item; titles take priority over inline metadata.
  @doc false
  def block(%ListBlock{} = list, at, model, width, _room) do
    rows = list.rows || []

    # Control's aside replaces the count when present.
    heading =
      if list.title do
        count =
          case single_line(list.aside) do
            "" -> " · #{length(rows)}"
            aside -> " · " <> aside
          end

        lines =
          if width > display_width(count) + 4 do
            {first, [last]} = Enum.split(list_wrap(list.title, width - display_width(count)), -1)
            Enum.map(first, &[{:bold, &1}]) ++ [[{:bold, last}, {:dim, count}]]
          else
            for line <- list_wrap(list.title <> count, width), do: [{:bold, line}]
          end

        [[] | lines]
      else
        for line <- list_wrap(single_line(list.aside), width),
            list.aside not in [nil, ""],
            do: [{:dim, line}]
      end

    now = model.now || DateTime.utc_now()

    prepared =
      Enum.map(rows, fn row ->
        {single_line(row.id),
         tone_label(row.tone, model.console.truecolor) <> single_line(row.label),
         row_summary(row.detail)}
      end)

    pending = Enum.map(rows, &(&1.pending == true))
    tones = Enum.map(rows, & &1.tone)

    glyphs =
      Enum.map(
        rows,
        &(@kind_glyphs[&1.icon] || if(Map.has_key?(@tone_styles, &1.tone), do: @dot))
      )

    ages = Enum.map(rows, &age(&1.since, now))

    {ids, titles, summaries} =
      Enum.reduce(prepared, {0, 0, 0}, fn {id, title, summary}, {ids, titles, summaries} ->
        {max(ids, display_width(id)), max(titles, display_width(title)),
         max(summaries, display_width(summary))}
      end)

    marker_room = if width >= 3, do: 3, else: 1
    available = max(width - marker_room, 0)

    glyph_room =
      if Enum.any?(glyphs) and available >= 8, do: 2, else: 0

    available = available - glyph_room
    id_room = min(ids, min(div(available, 3), max(available - 3, 0)))
    id_gap = if id_room > 0, do: 2, else: 0
    available = max(available - id_room - id_gap, 0)
    # Control marks a row whose fact a write changed and Flow has not yet settled; the
    # mark goes beside the label, and the row's values stay as Control sent them.
    pending_room =
      if Enum.any?(pending) and available >= display_width(@pending_mark) + 8,
        do: display_width(@pending_mark),
        else: 0

    available = available - pending_room
    # How long each row has been where it stands, right-aligned before the title; a narrow
    # list drops it before it cuts a title (below `@title_floor`). The list column keeps it
    # (dot, key, age, title), its titles cut sooner (`@column_title_floor`). A terminal
    # narrower than `@narrow` keeps only the dot, the key and the title.
    {terminal, _height} = model.console.viewport
    narrow? = terminal < @narrow
    summaries = if narrow?, do: 0, else: summaries
    age_width = ages |> Enum.map(&String.length/1) |> Enum.max(fn -> 0 end)
    floor = if Columns.list_column?(model), do: @column_title_floor, else: @title_floor

    age_room =
      with false <- narrow?,
           true <- age_width > 0,
           {_, _, title_room} = columns(available - age_width - 2, titles, summaries),
           true <- title_room >= min(titles, floor) do
        age_width + 2
      else
        _ -> 0
      end

    {summary_room, _summary_gap, title_room} = columns(available - age_room, titles, summaries)

    content =
      [prepared, pending, tones, ages, glyphs, Enum.map(rows, & &1.unread)]
      |> Enum.zip()
      |> Enum.with_index()
      |> Enum.map(fn {{{id, title, summary}, pending?, tone, age, glyph, unread}, i} ->
        style = if at + i == model.selected, do: :selected, else: :bold
        marker = row_marker(style, unread, marker_room)

        identity = if id_room > 0, do: cell_pad(id, id_room) <> "  ", else: ""
        metadata = cell_cut(summary, summary_room)

        # A pending row is muted, its mark in the pending colour; a done one is muted too.
        {label_style, mark_style, detail} =
          cond do
            pending? -> pending_styles(style)
            tone == "done" -> {muted(style), style, :muted}
            true -> {style, style, :dim}
          end

        label_style = read_style(unread, style, label_style)

        status_style = inbox_status_style(unread, style, tone, label_style)
        title_style = inbox_title_style(id, id_room, status_style, label_style)

        kind =
          cond do
            glyph_room == 0 ->
              []

            glyph == nil ->
              [{label_style, "  "}]

            true ->
              [{inbox_kind_style(unread, style, tone, label_style), glyph}, {label_style, " "}]
          end

        aged =
          if age_room > 0,
            do: [
              {if(style == :selected, do: label_style, else: detail),
               String.pad_leading(age, age_width) <> "  "}
            ],
            else: []

        mark =
          cond do
            pending_room == 0 -> []
            pending? -> [{mark_style, @pending_mark}]
            metadata == "" -> []
            true -> [{style, String.duplicate(" ", pending_room)}]
          end

        coalesce(
          [{label_style, marker}] ++
            kind ++
            [{status_style, identity}] ++
            aged ++
            [{title_style, cell_pad(title, title_room)}] ++
            mark ++ if(metadata == "", do: [], else: [{detail, "  " <> metadata}])
        )
      end)

    indent = String.duplicate(" ", min(3, max(width - 1, 0)))

    empty =
      for line <- list_wrap(list.empty || "Nothing here.", width - String.length(indent)),
          do: [{:dim, indent <> line}]

    heading ++ if(rows == [], do: empty, else: content)
  end

  # The page's groups as a filter row, each with its count, the one shown highlighted
  # (`:active`, drawn as the selection but not the selected row the page follows);
  # Control binds the keys that move between them. Wraps where the row is too wide.
  def block(%AtlasTui.Blocks.Groups{groups: groups}, _at, _model, width, _room) do
    groups
    |> Enum.map(fn group ->
      count = if is_nil(group.count), do: "", else: " #{group.count}"
      marker = if group.active, do: "• ", else: ""
      text = "[#{marker}#{single_line(group.label)}#{count}]"
      {if(group.active, do: :active, else: :dim), cell_cut(text, width)}
    end)
    |> Enum.reduce([], fn {_, text} = segment, lines ->
      case lines do
        [line | done] ->
          used = Enum.reduce(line, 0, fn {_, t}, used -> used + display_width(t) end)

          if used + 1 + display_width(text) <= width,
            do: [line ++ [{:dim, " "}, segment] | done],
            else: [[segment], line | done]

        [] ->
          [[segment]]
      end
    end)
    |> Enum.reverse()
  end

  defp tone_label(tone, false) when is_map_key(@tone_styles, tone), do: "[#{tone}] "

  defp tone_label(_tone, _truecolor), do: ""

  defp row_marker(style, unread, room) do
    selection = if style == :selected, do: "›", else: " "
    mark = if unread == true, do: "*", else: " "
    if room == 3, do: " " <> selection <> mark, else: narrow_marker(selection, mark)
  end

  defp narrow_marker("›", _mark), do: "›"

  defp narrow_marker(_, mark), do: mark

  defp read_style(false, :selected, _label_style), do: {:selected, :regular}

  defp read_style(false, style, _label_style), do: muted(style)

  defp read_style(_, _style, label_style), do: label_style

  defp inbox_kind_style(nil, _style, tone, label_style),
    do: Map.get(@tone_styles, tone, label_style)

  defp inbox_kind_style(unread, :selected, _tone, _label_style),
    do: {:selected, if(unread, do: :inbox_unread, else: :inbox_read)}

  defp inbox_kind_style(unread, _style, _tone, _label_style),
    do: if(unread, do: :inbox_unread, else: :inbox_read)

  defp inbox_status_style(read, style, tone, label_style) when is_boolean(read) do
    case @tone_styles[tone] do
      nil -> label_style
      status when style == :selected -> {:selected, status}
      status -> status
    end
  end

  defp inbox_status_style(_, _, _, label_style), do: label_style

  defp inbox_title_style("", _, status_style, _), do: status_style

  defp inbox_title_style(_, 0, status_style, _), do: status_style

  defp inbox_title_style(_, _, _, label_style), do: label_style

  # A pending row as {label, mark, detail}: the selection still wins, muted inside it; the
  # mark stays the pending colour; the detail is muted either way.
  defp pending_styles(:selected),
    do: {{:selected, @pending_style}, :pending_selected, @pending_style}

  defp pending_styles(_), do: {@pending_style, :pending, @pending_style}

  # Adjacent segments of one style as one segment.
  defp coalesce(segments) do
    segments
    |> Enum.reduce([], fn
      {style, text}, [{style, before} | done] -> [{style, before <> text} | done]
      segment, done -> [segment | done]
    end)
    |> Enum.reverse()
  end

  # A done row is muted as a pending one is: faint, inside the highlight when selected.
  defp muted(:selected), do: {:selected, :muted}

  defp muted(_style), do: :muted

  # A list's room for the title and the detail after it, out of `available` cells:
  # `{summary_room, summary_gap, title_room}`. Titles come first; the detail gets at most a
  # third, and none in fewer than 16 cells.
  defp columns(available, titles, summaries) do
    available = max(available, 0)
    summary_room = if available >= 16, do: min(summaries, min(24, div(available, 3))), else: 0
    summary_gap = if summary_room > 0, do: 2, else: 0
    {summary_room, summary_gap, min(titles, max(available - summary_room - summary_gap, 0))}
  end

  # Control appends provenance as " · since …", followed by the cause. Keep the
  # supplied summary (including owner/progress) without inferring workflow state.
  # The complete detail stays in the model and the item's detail presentation.
  defp row_summary(nil), do: ""

  defp row_summary(detail) do
    case :binary.match(detail, " · since ") do
      {at, _} -> detail |> binary_part(0, at) |> single_line()
      :nomatch -> single_line(detail)
    end
  end
end
