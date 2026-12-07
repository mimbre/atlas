defmodule AtlasTui.ScopePicker do
  @moduledoc "Product and project selection from Control's advertised scopes."

  def open(model) do
    if is_list((model.console.shell || %{})["scopes"]) and model.console.expected == nil do
      {put_in(model.console.scope.picker, %{level: :product, product: nil, query: "", selected: 0}),
       []}
    else
      {model, []}
    end
  end

  def options(model) do
    picker = model.console.scope.picker

    options =
      case picker.level do
        :product -> [%{"key" => nil, "label" => "All products"} | model.console.shell["scopes"]]
        :project -> [%{"key" => nil, "label" => "All projects"} | picker.product["projects"]]
      end

    query = String.downcase(picker.query)
    Enum.filter(options, &String.contains?(String.downcase(&1["label"]), query))
  end

  def input(model, key) do
    picker = model.console.scope.picker

    query =
      case key do
        {:char, char} -> picker.query <> char
        :backspace -> String.slice(picker.query, 0, max(String.length(picker.query) - 1, 0))
      end

    {put_in(model.console.scope.picker, %{picker | query: query, selected: 0}), []}
  end

  def move(model, direction) do
    picker = model.console.scope.picker
    selected = (picker.selected + direction) |> max(0) |> min(max(length(options(model)) - 1, 0))
    {put_in(model.console.scope.picker, %{picker | selected: selected}), []}
  end

  def back(%{console: %{scope: %{picker: %{level: :project} = picker}}} = model),
    do:
      {put_in(model.console.scope.picker, %{
         picker
         | level: :product,
           product: nil,
           query: "",
           selected: 0
       }), []}

  def back(model), do: {put_in(model.console.scope.picker, nil), []}

  def choose(model) do
    picker = model.console.scope.picker

    case Enum.at(options(model), picker.selected) do
      nil ->
        {model, []}

      %{"key" => nil} when picker.level == :product ->
        AtlasTui.Console.scope(model, nil, nil)

      product when picker.level == :product ->
        {put_in(model.console.scope.picker, %{
           picker
           | level: :project,
             product: product,
             query: "",
             selected: 0
         }), []}

      project ->
        AtlasTui.Console.scope(model, picker.product["key"], project["key"])
    end
  end

  def render(model, width, room) do
    picker = model.console.scope.picker
    box = min(max(width - 2, 1), 60)
    inner = max(box - 4, 1)
    left = String.duplicate(" ", max(div(width - box, 2), 0))

    title =
      if picker.level == :product, do: "Products", else: "Projects · " <> picker.product["label"]

    line = fn text ->
      text = String.slice(text, 0, inner) |> String.pad_trailing(inner)
      [{:dim, left <> "│ "}, {:plain, text}, {:dim, " │"}]
    end

    available = max(room - 4, 0)
    start = max(picker.selected - available + 1, 0)

    rows =
      options(model)
      |> Enum.with_index()
      |> Enum.slice(start, available)
      |> Enum.map(fn {option, i} ->
        line.(if(i == picker.selected, do: "› ", else: "  ") <> option["label"])
      end)

    top = [{:dim, left <> "┌" <> String.duplicate("─", max(box - 2, 0)) <> "┐"}]
    bottom = [{:dim, left <> "└" <> String.duplicate("─", max(box - 2, 0)) <> "┘"}]
    frame = [top, line.(title), line.("Search: " <> picker.query)] ++ rows ++ [bottom]
    List.duplicate([], max(div(room - length(frame), 2), 0)) ++ Enum.take(frame, room)
  end
end
