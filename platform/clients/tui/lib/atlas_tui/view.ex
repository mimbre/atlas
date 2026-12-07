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
  alias AtlasTui.View.Parts
  alias AtlasTui.View.Scroll

  import AtlasTui.View.Cells

  # Markup says what a stretch of a page means; how it looks is this view's choice. A page
  # in parts shows them side by side from this width; narrower, one above the other.
  @side_by_side 120

  @doc false
  def side_by_side, do: @side_by_side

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
        AtlasTui.View.Columns.in_columns(model, width, room)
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
  @doc false
  def body(%Model{connected: false, closed: true}, _width, _room), do: []

  # Waiting for a page that is not shown yet; a page kept for it (back, a tab) shows.
  def body(%Model{console: %{expected: target, restoring: false}, path: path}, _width, _room)
      when target != nil and target != path,
      do: [[], [{:pending, " Loading…"}]]

  def body(%Model{console: %{scope: %{picker: picker}}} = model, width, room) when picker != nil,
    do: AtlasTui.ScopePicker.render(model, width, room)

  def body(%Model{console: %{legend: legend}} = model, width, room) when legend != nil,
    do: AtlasTui.LegendView.render(model, width, room)

  def body(%Model{connected: false}, _width, _room), do: []

  # The agent's plan shows over the page; the page stays underneath and follows hints.
  def body(%Model{plan: %Plan{}} = model, width, room) do
    block = Model.step_form(model) || %{model.plan | steps: Model.plan_steps(model)}
    Blocks.block(block, 0, model, width, room)
  end

  def body(%Model{blocks: []}, _width, _room), do: []

  def body(model, width, room), do: nodes(content(model), model, width, room)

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

  @doc false
  def page_shown?(model) do
    model.connected and model.blocks != [] and model.plan == nil and
      model.console.legend == nil and model.console.scope.picker == nil and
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
    if in_parts?(model) do
      Parts.parts(content(model), model, width, room)
    else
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
  @doc false
  def content(%Model{markup: []} = model),
    do: Enum.map(with_offsets(model), fn {_id, block, at} -> {:block, block, at} end)

  def content(model) do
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

  # A tolerant reader (D-0105): a block that cannot be drawn as its type (a property it
  # needs is missing) is drawn plainly, and markup that cannot be drawn leaves its blocks
  # as they are; never a crash.
  @doc false
  def nodes(tree, model, width, room) do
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
