defmodule AtlasControl.Pages.Frame do
  @moduledoc false

  require AtlasControl.Blocks, as: Blocks

  # A page's header and panel with the icon of the kind of its fact; as they are without one.
  @doc false
  def iconed(blocks, nil), do: blocks

  def iconed(blocks, icon) do
    Enum.map(blocks, fn
      {id, block} when id in ["header", "panel"] -> {id, put_in(block, ["props", "icon"], icon)}
      other -> other
    end)
  end

  # A page's header with the viewer's step on its subject: what their to-do expects of them
  # (`todo.expected`), which a client shows with the step's outcomes and passing on (the
  # answers' and actions' `role`); the page as it is when they have no to-do on it.
  @doc false
  def stepped(page, %{expected: step}) when is_binary(step) and step != "" do
    blocks =
      Enum.map(page.blocks, fn
        %{"type" => "header"} = header -> put_in(header, ["props", "step"], step)
        block -> block
      end)

    %{page | blocks: blocks}
  end

  def stepped(page, _todo), do: page

  # The view model of a page. A block without an id of its own is named by its type; a
  # page holds at most one such block of each type. A list's title that only repeats the
  # page's is not sent: the page's title says it.
  @doc false
  def page(title, back, content, markup \\ []) do
    content =
      Enum.map(content, fn
        {id, block} -> {id, untitled(block, title)}
        block -> {block["type"], untitled(block, title)}
      end)

    Map.merge(%{title: title, back: back}, Blocks.view_model(content, markup))
  end

  defp untitled(%{"type" => "list", "props" => %{"title" => title} = props} = block, title),
    do: unshared(%{block | "props" => Map.delete(props, "title")})

  defp untitled(block, _title), do: unshared(block)

  # A list's rows (two or more) that all have the same detail do not each say it: the list
  # says it (every to-do "Open"). Where they differ, each row keeps its own.
  defp unshared(%{"type" => "list", "props" => %{"rows" => [_, _ | _] = rows} = props} = block) do
    case Enum.uniq_by(rows, & &1["detail"]) do
      [%{"detail" => detail}] when detail not in [nil, ""] ->
        %{block | "props" => %{props | "rows" => Enum.map(rows, &Map.delete(&1, "detail"))}}

      _ ->
        block
    end
  end

  defp unshared(block), do: block

  @doc false
  def missing(title, text, back),
    do: page(title, back, [Blocks.confirm(title: title, text: text, cancel_to: back)])

  # A read that failed, titled by what happened: Facts did not answer at all, rela could not
  # be reached, or rela answered with an error (its own words, and what to do, are in the
  # text). Never "not reachable" when rela answered.
  @doc false
  def unavailable(%{"error" => error} = failed, back) do
    title =
      case failed["error_kind"] do
        "unreachable" -> "rela is not reachable"
        "answered" -> "rela answered with an error"
        _ -> "Facts did not answer"
      end

    page(title, back, [
      Blocks.confirm(
        title: title,
        text: "#{error}. Showing nothing rather than something old.",
        cancel_to: back,
        code: failed["code"]
      )
    ])
  end
end
