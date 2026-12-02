defmodule AtlasTui.View do
  @moduledoc """
  Draws the model as lines for a terminal of `width` × `height`. Pure, so tests can read
  the screen. Each line is a list of `{style, text}` segments; `to_ansi/1` adds colour.
  """

  alias AtlasControl.Backend.Markup

  alias AtlasTui.Blocks.{Header, Highlight, Instruction, Item, Option, Panel, Part, Plan, Section}

  alias AtlasTui.Blocks.List, as: ListBlock
  alias AtlasTui.Blocks.Text, as: TextBlock
  alias AtlasTui.{Columns, Model}
  alias AtlasTui.View.Blocks
  alias AtlasTui.View.Card
  alias AtlasTui.View.Footer
  alias AtlasTui.View.Scroll

  import AtlasTui.View.Cells

  # Markup says what a stretch of a page means; how it looks is this view's choice. A page
  # in parts shows them side by side from this width; narrower, one above the other.
  @side_by_side 120
  # The details beside the page start this far into their column, clear of the page's text.
  @gap 4
  # The card surfaces a segment on a card is wrapped in (`{surface, role}`).
  @surfaces AtlasTui.Palette.surfaces()

  @doc """
  The contract's names this view knows: the blocks it draws, and the kinds of markup it
  draws or, for now, passes through. A test fails when the contract has one it does not.
  """
  def known,
    do: %{
      blocks:
        ~w(list groups item option panel header text instruction answers actions form confirm plan console_action unknown),
      markup: ~w(part section highlight legend)
    }

  @doc "The screen: exactly `height` lines of plain segments."
  def render(%Model{} = model, width, height, reconcile_seconds) do
    {rows, _model} = frame(model, width, height, reconcile_seconds)
    rows
  end

  @doc "Render a frame and retain its pane bounds for subsequent paging operations."
  def frame(%Model{} = model, width, height, reconcile_seconds) do
    width = max(width, 1)
    height = max(height, 1)
    model = put_in(model.console.viewport, {width, height})
    header = AtlasTui.ConsoleView.header(model, width)
    help = Footer.footer_help(model)
    status = Footer.status(model, reconcile_seconds, width)
    room = max(height - length(header) - 2 - length(status) - length(help), 1)

    {body, viewports} =
      if Columns.shown?(model) do
        in_columns(model, width, room)
      else
        measure = body_width(model, width)
        {lines, _long, viewports} = laid_out(model, measure, room)
        {body, viewport} = Scroll.window(lines, model, room)
        viewports = if viewport, do: Map.put(viewports, nil, viewport), else: viewports
        {body ++ Elixir.List.duplicate([], room - length(body)), viewports}
      end

    footer =
      help ++ [[{:dim, String.duplicate("─", width)}], Footer.console_notice(model)] ++ status

    rows = Enum.map(Enum.take(header ++ body ++ footer, height), &fit(&1, width))

    visible =
      (model.columns.list == nil or model.path == model.columns.list or
         model.columns.focus in [:page, :details]) and
        Enum.any?(rows, fn row ->
          Enum.any?(row, fn {style, text} ->
            subject_style?(style) and Regex.match?(~r/[\p{L}\p{N}]/u, text)
          end)
        end)

    rows =
      Enum.map(rows, fn row ->
        Enum.map(row, fn {style, text} -> {without_subject(style), text} end)
      end)

    {rows, %{model | viewports: Map.put(viewports, :subject_visible, visible)}}
  end

  @doc "The screen as plain text, for tests and evidence."
  def plain(lines),
    do:
      Enum.map_join(lines, "\n", fn line ->
        line |> Enum.map_join(&elem(&1, 1)) |> String.trim_trailing()
      end)

  @doc "The screen as ANSI, ready to write from the top-left corner."
  def to_ansi(lines, theme, truecolor \\ true) do
    base = AtlasTui.Palette.ansi(:plain, theme, truecolor)

    rows =
      Enum.map(lines, fn line ->
        [
          base,
          Enum.map(line, fn {style, text} ->
            [AtlasTui.Palette.ansi(style, theme, truecolor), text]
          end),
          base,
          "\e[K"
        ]
      end)

    ["\e[H", Enum.intersperse(rows, "\r\n"), base, "\e[J"]
  end

  # Body

  # Without Control's content the body stays empty: nothing old is shown as if it were
  # current, and the status line says why and what happens next (`Footer.status/2`).
  defp body(%Model{connected: false, closed: true}, _width, _room), do: []

  # Waiting for a page that is not shown yet; a page kept for it (back, a tab) shows.
  defp body(%Model{console: %{expected: target, restoring: false}, path: path}, _width, _room)
       when target != nil and target != path,
       do: [[], [{:pending, " Loading…"}]]

  defp body(%Model{console: %{legend: legend}} = model, width, room) when legend != nil,
    do: AtlasTui.LegendView.render(model, width, room)

  defp body(%Model{connected: false}, _width, _room), do: []

  # The agent's plan shows over the page; the page stays underneath and follows hints.
  defp body(%Model{plan: %Plan{}} = model, width, room) do
    block = Model.step_form(model) || %{model.plan | steps: Model.plan_steps(model)}
    Blocks.block(block, 0, model, width, room)
  end

  defp body(%Model{blocks: []}, _width, _room), do: []

  defp body(model, width, room), do: nodes(content(model), model, width, room)

  @doc """
  How wide the page's body is drawn, from the terminal's left edge: the page and, from
  140 wide, its details as a column beside it (`AtlasTui.Columns.place/3`, the layout rule);
  parts side by side take the full width. The chrome (tabs, title, footer, status) always
  spans the terminal (docs/design/clients.md, Layout A).
  """
  def body_width(model, width) do
    if width >= @side_by_side and in_parts?(model),
      do: width,
      else: model |> body_columns(width) |> Enum.map(&elem(&1, 2)) |> Enum.sum()
  end

  defp body_columns(model, width),
    do: Columns.place(width, if(details_part(model), do: [:details], else: []))

  defp page_shown?(model) do
    model.connected and model.blocks != [] and model.plan == nil and
      model.console.legend == nil and
      (model.console.expected in [nil, model.path] or model.console.restoring)
  end

  defp in_parts?(model), do: page_shown?(model) and Model.parts(model) != []

  # The page's details (a part of role details among blocks in no part), when shown.
  defp details_part(model) do
    if page_shown?(model) and Model.parts(model) == [],
      do: Enum.find(content(model), &details?/1)
  end

  defp details?({:markup, %{"value" => %Part{role: "details"}}, _}), do: true
  defp details?(_node), do: false

  # The body's lines, and whether it is longer than its room. A page in parts fills its
  # room exactly, each part scrolled on its own; a part that is cut says so itself. With
  # room for them: the details in their column beside the rest, both scrolled as one.
  defp laid_out(model, width, room) do
    cond do
      in_parts?(model) ->
        parts(content(model), model, width, room)

      true ->
        case body_columns(model, width) do
          [{:page, _, page}, {:details, _, side}] -> beside(model, page, side, room)
          _ -> plain_layout(model, width, room)
        end
    end
  end

  defp beside(model, page, side, room) do
    {details, main} = Enum.split_with(content(model), &details?/1)
    main = nodes(main, model, page, room)
    side = nodes(details, model, side - @gap, room)
    gap = [{:plain, String.duplicate(" ", @gap)}]

    lines =
      for row <- 0..(max(length(main), length(side)) - 1) do
        pad_line(fit(Enum.at(main, row) || [], page), page) ++
          gap ++ (Enum.at(side, row) || [])
      end

    {lines, length(lines) > room, %{}}
  end

  defp plain_layout(model, width, room) do
    lines = body(model, width, room)
    {lines, length(lines) > room, %{}}
  end

  # The view model as a tree, top down: blocks (with where their rows start in the page's
  # one selection), and markup around them.
  defp content(%Model{markup: []} = model),
    do: Enum.map(with_offsets(model), fn {_id, block, at} -> {:block, block, at} end)

  defp content(model) do
    by_id = Map.new(with_offsets(model), fn {id, block, at} -> {id, {block, at}} end)

    model.ids
    |> Markup.tree(model.markup)
    |> blocks_in(by_id)
  end

  defp with_offsets(model) do
    {placed, _} =
      model.ids
      |> Enum.zip(model.blocks)
      |> Enum.map_reduce(0, fn
        {id, %ListBlock{rows: rows} = block}, at ->
          {{id, block, at}, at + length(rows || [])}

        {id, block}, at ->
          {{id, block, at}, at}
      end)

    placed
  end

  defp blocks_in(tree, by_id) do
    Enum.map(tree, fn
      {:block, id} ->
        {block, at} = Map.fetch!(by_id, id)
        {:block, block, at}

      {:markup, entry, children} ->
        {:markup, entry, blocks_in(children, by_id)}
    end)
  end

  # A page in parts: side by side when the terminal is wide enough (the first part the
  # wider), else one above the other, each given the room it needs as far as there is
  # room. Each part scrolls on its own; the one with the focus has a bright frame.
  defp parts(parts, model, width, room) do
    focus = Model.part(model)

    drawn =
      parts
      |> Enum.with_index()
      |> Enum.map(fn {node, i} -> {i, node} end)

    if width >= @side_by_side do
      first = div(width * 3, 5)
      widths = [first | List.duplicate(width - first, length(parts) - 1)]

      columns =
        for {{i, node}, w} <- Enum.zip(drawn, widths),
            do: {part(node, model, i == focus, model.scrolls[i], w, room), w, i}

      lines =
        for row <- 0..(room - 1) do
          Enum.flat_map(columns, fn {{lines, _cut, _viewport}, w, _i} ->
            line = Enum.at(lines, row) || []
            pad_line(fit(line, w), w)
          end)
        end

      viewports = Map.new(columns, fn {{_, _, viewport}, _, i} -> {i, viewport} end)
      {lines, Enum.any?(columns, fn {{_, cut, _}, _, _} -> cut end), viewports}
    else
      needs = for {_i, node} <- drawn, do: length(part_lines(node, model, width)) + 2
      heights = share(needs, room, todo_part(parts) || related_part(parts) || lists_part(model))

      drawn =
        for {{i, node}, h} <- Enum.zip(drawn, heights),
            do: {part(node, model, i == focus, model.scrolls[i], width, h), i}

      lines = Enum.flat_map(drawn, fn {{lines, _, _}, _} -> lines end)
      viewports = Map.new(drawn, fn {{_, _, viewport}, i} -> {i, viewport} end)
      {Enum.take(lines, room), Enum.any?(drawn, fn {{_, cut, _}, _} -> cut end), viewports}
    end
  end

  # Room for parts one above the other: each its need when all fit. Else the part with
  # the lists first, so long content never pushes them away, while every other part keeps
  # a third of the room (or what it needs, when less); the rest is shared equally.
  defp share(needs, room, first) do
    cond do
      Enum.sum(needs) <= room ->
        needs

      first == nil ->
        equal(needs, room, List.duplicate(0, length(needs)))

      true ->
        others = List.delete_at(needs, first)
        kept = others |> Enum.map(&min(&1, max(div(room, 3), 5))) |> Enum.sum()
        need = Enum.at(needs, first)
        top = need |> min(room - kept) |> max(min(need, 3))
        given = equal(others, room - top, List.duplicate(0, length(others)))
        List.insert_at(given, first, top)
    end
  end

  defp equal(needs, room, given) do
    open = for {need, i} <- Enum.with_index(needs), Enum.at(given, i) < need, do: i
    left = room - Enum.sum(given)

    if open == [] or left <= 0 do
      given
    else
      each = max(div(left, length(open)), 1)

      given =
        Enum.reduce(open, given, fn i, given ->
          left = room - Enum.sum(given)
          add = Enum.min([each, Enum.at(needs, i) - Enum.at(given, i), left])
          List.update_at(given, i, &(&1 + max(add, 0)))
        end)

      if room - Enum.sum(given) == left, do: given, else: equal(needs, room, given)
    end
  end

  # The owner's part (what to do, IS-Atlas-54), if any: given room first, before the lists.
  defp todo_part(parts),
    do: Enum.find_index(parts, &match?({:markup, %{"value" => %Part{role: "todo"}}, _}, &1))

  # The part whose role is related (what the page links to), if any: given room first.
  defp related_part(parts) do
    Enum.find_index(parts, &match?({:markup, %{"value" => %Part{role: "related"}}, _}, &1))
  end

  # The part that holds the page's lists, if any.
  defp lists_part(model) do
    lists = for {id, %ListBlock{}} <- Enum.zip(model.ids, model.blocks), do: id
    Enum.find_index(Model.parts(model), fn ids -> Enum.any?(ids, &(&1 in lists)) end)
  end

  # What a part holds, at the width inside its frame.
  defp part_lines({:markup, %{"value" => %Part{}}, children}, model, width),
    do: nodes(children, model, width - 4, :all)

  defp part_lines(node, model, width), do: nodes([node], model, width, :all)

  # One part, `height` lines: its frame and title, and its lines from where it is
  # scrolled to (by hand, or to keep its selected row in sight). When it holds more than
  # fits, its last line says how much more there is.
  defp part(node, model, focused, scrolled, width, height) do
    title =
      case node do
        {:markup, %{"value" => %Part{title: title}}, _} -> title
        _ -> nil
      end

    inner = width - 4

    {body, cut, viewport} =
      Scroll.scrolled(part_lines(node, model, width), scrolled, max(height - 2, 1))

    style = if focused, do: :bold, else: :dim
    label = if title, do: "─ " <> title <> " ", else: ""
    top = " ┌" <> label <> String.duplicate("─", max(inner - String.length(label), 0)) <> "┐"

    framed =
      for line <- body do
        line = fit(line, inner)
        [{style, " │"} | pad_line(line, inner)] ++ [{style, "│"}]
      end

    lines =
      ([[{style, top}]] ++ framed ++ [[{style, " └" <> String.duplicate("─", inner) <> "┘"}]])
      |> Enum.take(height)

    {lines, cut, viewport}
  end

  # Columns (`AtlasTui.Columns`): the sidebar, the list, the page of its selected row and
  # that page's details, each scrolled on its own under its heading, one thin grey line
  # between two columns and nothing else; the column with the focus has its heading lit.
  defp in_columns(model, width, room) do
    focus = Columns.focus(model)
    geometry = Columns.geometry(width)
    beside? = Enum.any?(geometry, &match?({:details, _, _}, &1))
    {main, details} = page_nodes(model)

    drawn =
      for {column, x, w} <- geometry do
        inner = w - 3

        {lines, title} =
          case column do
            :sidebar ->
              {sidebar_lines(model, inner), "Tabs"}

            :list ->
              list = Columns.list_model(model)
              {nodes(content(list), list, inner, :all), list_title(model, list)}

            :page ->
              title =
                cond do
                  focus == :details and not beside? -> details_title(details)
                  Columns.nothing_open?(model) -> "Page"
                  true -> model.title
                end

              {page_lines(model, main, if(beside?, do: [], else: details), inner, room), title}

            :details when details == [] ->
              {[[], [{:dim, " No details beside this page."}]], "Details"}

            :details ->
              {nodes(Enum.flat_map(details, &inside/1), model, inner, :all),
               details_title(details)}
          end

        # The sidebar and the list follow their selection; the page opens at its top as in
        # one column (a page about one fact, `model.scroll`) until the arrows move in it; the
        # details at their top until they have the focus.
        scroll =
          case column do
            :sidebar -> nil
            :list -> nil
            :page -> model.columns.scroll[:page] || model.scroll
            :details -> model.columns.scroll[:details] || if(focus != :details, do: 0)
          end

        {body, _cut, viewport} = Scroll.scrolled(lines, scroll, max(room - 1, 1))
        focused = column == focus or (column == :page and focus == :details and not beside?)
        {column, w, headed(body, title, focused, x > 0, w), viewport}
      end

    lines =
      for row <- 0..(room - 1) do
        Enum.flat_map(drawn, fn {_, w, lines, _} -> pad_line(Enum.at(lines, row) || [], w) end)
      end

    {lines, Map.new(drawn, fn {column, _, _, viewport} -> {column, viewport} end)}
  end

  # The top-level tabs under their section headings, with counts and selection.
  defp sidebar_lines(model, width) do
    at = Columns.sidebar_at(model)

    {lines, _section} =
      model
      |> Columns.sidebar_rows()
      |> Enum.with_index()
      |> Enum.flat_map_reduce(nil, fn {row, i}, section ->
        heading =
          if row.section == section,
            do: [],
            else:
              if(section, do: [[]], else: []) ++
                [[{:dim, if(row.section == "work", do: "Work", else: "Browse")}]]

        style = if i == at, do: :selected, else: :plain
        lead = if(i == at, do: "› ", else: "  ")
        count = if row.count, do: " #{row.count}", else: ""
        label = cell_cut(single_line(row.label), max(width - String.length(lead <> count), 1))
        line = lead <> label
        pad = String.duplicate(" ", max(width - display_width(line) - String.length(count), 0))
        {heading ++ [[{style, line <> pad <> count}]], row.section}
      end)

    lines
  end

  # A column: its heading (lit with the focus, else grey), then its lines, a cell clear
  # either side; from the second column on, a thin grey line at its left edge.
  defp headed(body, title, focused, line?, width) do
    inner = width - 3
    edge = {:rest_frame, if(line?, do: "│", else: " ")}
    heading = {if(focused, do: :lit, else: :dim), cell_cut(title, inner)}

    [[edge, if(focused, do: {:header, "▸"}, else: {:plain, " "}), heading]] ++
      Enum.map(body, &([edge, {:plain, " "}] ++ pad_line(fit(&1, inner), inner)))
  end

  defp list_title(model, list) do
    tabs = (model.console.shell || %{})["tabs"] || []

    case Enum.find(tabs, &(&1["to"] == list.path)) do
      %{"label" => label} -> label
      nil -> list.title
    end
  end

  defp details_title([{:markup, %{"value" => %Part{title: title}}, _} | _]), do: title
  defp details_title(_details), do: "Details"

  # The page column: the page open beside the list, the details under it when they do not
  # stand beside it; while one is on its way, as a page on its way shows.
  defp page_lines(model, main, details, width, room) do
    cond do
      Columns.nothing_open?(model) and model.console.expected in [nil, model.path] ->
        [[], [{:dim, " Nothing open: the list has no row to show."}]]

      page_shown?(model) ->
        nodes(main ++ details, model, width, :all)

      true ->
        body(model, width, room)
    end
  end

  # The page's top-level nodes as the columns draw them: its details (parts of role
  # details or related) apart; its other parts unframed, under their titles.
  defp page_nodes(model) do
    if page_shown?(model) and not Columns.nothing_open?(model) do
      {details, main} = Enum.split_with(content(model), &related?/1)
      {Enum.map(main, &unframed/1), Enum.map(details, &unframed/1)}
    else
      {[], []}
    end
  end

  defp related?({:markup, %{"value" => %Part{role: role}}, _}), do: role in ["details", "related"]
  defp related?(_node), do: false

  defp unframed({:markup, %{"value" => %Part{role: "details"}}, _children} = node), do: node

  defp unframed({:markup, %{"value" => %Part{title: title}} = entry, children}),
    do: {:markup, %{entry | "value" => %Section{title: title}}, children}

  defp unframed(node), do: node

  # What the details column holds: the details without their own heading (its title).
  defp inside({:markup, %{"value" => %Part{role: "details"}}, children}), do: children
  defp inside({:markup, %{"value" => %Section{}}, children}), do: children
  defp inside(node), do: [node]

  # A tolerant reader (D-0105): a block that cannot be drawn as its type (a property it
  # needs is missing) is drawn plainly, and markup that cannot be drawn leaves its blocks
  # as they are; never a crash.
  defp nodes(tree, model, width, room) do
    tree
    |> Enum.map(fn
      {:block, block, at} ->
        lines =
          try do
            Blocks.block(block, at, model, width, room)
          rescue
            _ -> Blocks.block(Blocks.plainly(block), at, model, width, room)
          end

        tag_subject(lines, subject_block?(block, model))

      {:markup, %{"value" => value}, children} ->
        try do
          markup(value, children, model, width, room)
        rescue
          _ -> nodes(children, model, width, room)
        end
    end)
    |> Enum.reduce([], fn
      lines, [] -> [lines]
      # A heading that opens on its own empty row needs no blank between it and before.
      [[] | _] = lines, acc -> [lines | acc]
      lines, acc -> [lines, [[]] | acc]
    end)
    |> Enum.reverse()
    |> Enum.concat()
  end

  defp tag_subject(lines, false), do: lines

  defp tag_subject(lines, true) do
    Enum.map(lines, fn line ->
      Enum.map(line, fn {style, text} -> {{:inbox_subject, style}, text} end)
    end)
  end

  defp subject_block?(block, model) do
    (match?(%Header{}, block) or match?(%TextBlock{}, block) or
       match?(%Instruction{}, block) or match?(%Item{}, block) or
       match?(%Panel{}, block) or match?(%Option{}, block)) and
      match?({:ok, :item, _}, AtlasTui.Blocks.match(model.path))
  end

  defp subject_style?({:inbox_subject, _}), do: true
  defp subject_style?({surface, style}) when surface in @surfaces, do: subject_style?(style)
  defp subject_style?(_), do: false

  defp without_subject({:inbox_subject, style}), do: style

  defp without_subject({surface, style}) when surface in @surfaces,
    do: {surface, without_subject(style)}

  defp without_subject(style), do: style

  # Parts frame content; Console highlights retain the supplied semantic tone as
  # a text badge as well as a color, without inferring status from entity text.
  # A section's heading has a rule after it, except on a card.
  defp markup({:on_card, %Section{} = section}, children, model, width, room),
    do: section(section, children, model, width, room, false)

  defp markup(%Section{} = section, children, model, width, room),
    do: section(section, children, model, width, room, true)

  # Details retain their compact card.
  defp markup(%Part{role: "details", title: title}, children, model, width, room) do
    heading = if title, do: [[{:bold, single_line(title)}], []], else: []

    children = Enum.map(children, &on_card/1)

    Card.card(
      heading ++ nodes(children, model, Card.card_width(width), room),
      width,
      :card,
      model
    )
  end

  defp markup(%Part{title: title}, children, model, width, room) do
    inner = width - 4
    label = if title, do: "─ " <> title <> " ", else: ""
    top = " ┌" <> label <> String.duplicate("─", max(inner - String.length(label), 0)) <> "┐"

    lines =
      for line <- nodes(children, model, inner, room) do
        line = fit(line, inner)
        used = Enum.reduce(line, 0, fn {_, text}, used -> used + display_width(text) end)
        [{:dim, " │"} | line] ++ [{:plain, String.duplicate(" ", inner - used)}, {:dim, "│"}]
      end

    [[{:dim, top}]] ++ lines ++ [[{:dim, " └" <> String.duplicate("─", inner) <> "┘"}]]
  end

  defp markup(%Highlight{tone: tone}, children, model, width, room) do
    {style, label} =
      case tone do
        "ok" -> {:ok, "OK"}
        "pending" -> {:pending, "Pending"}
        "error" -> {:error, "Error"}
        "info" -> {:info, "Info"}
        other -> {:dim, other || "Status"}
      end

    badge = for line <- list_wrap("[#{label}]", width), do: [{style, line}]
    badge ++ nodes(children, model, width, max(room - length(badge), 1))
  end

  defp section(%Section{title: title}, children, model, width, room, rule?) do
    heading = [{:bold, " " <> title} | rule(rule?, width - String.length(title) - 3)]
    [heading, []] ++ nodes(children, model, width, room)
  end

  defp rule(false, _width), do: []
  defp rule(true, width), do: [{:dim, " " <> String.duplicate("─", max(width, 0))}]

  defp on_card({:markup, %{"value" => %Section{} = section} = entry, children}),
    do: {:markup, %{entry | "value" => {:on_card, section}}, children}

  defp on_card(node), do: node
end
