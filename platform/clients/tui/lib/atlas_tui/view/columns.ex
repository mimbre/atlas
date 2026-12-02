defmodule AtlasTui.View.Columns do
  @moduledoc false

  alias AtlasTui.Blocks.Part
  alias AtlasTui.Blocks.Section
  alias AtlasTui.Columns
  alias AtlasTui.View.Scroll

  import AtlasTui.View.Cells

  # Columns (`AtlasTui.Columns`): the sidebar, the list, the page of its selected row and
  # that page's details, each scrolled on its own under its heading, one thin grey line
  # between two columns and nothing else; the column with the focus has its heading lit.
  @doc false
  def in_columns(model, width, room) do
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

              {AtlasTui.View.nodes(AtlasTui.View.content(list), list, inner, :all),
               list_title(model, list)}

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
              {AtlasTui.View.nodes(Enum.flat_map(details, &inside/1), model, inner, :all),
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

      AtlasTui.View.page_shown?(model) ->
        AtlasTui.View.nodes(main ++ details, model, width, :all)

      true ->
        AtlasTui.View.body(model, width, room)
    end
  end

  # The page's top-level nodes as the columns draw them: its details (parts of role
  # details or related) apart; its other parts unframed, under their titles.
  defp page_nodes(model) do
    if AtlasTui.View.page_shown?(model) and not Columns.nothing_open?(model) do
      {details, main} = Enum.split_with(AtlasTui.View.content(model), &related?/1)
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
end
