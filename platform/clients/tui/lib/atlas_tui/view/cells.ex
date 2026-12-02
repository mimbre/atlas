defmodule AtlasTui.View.Cells do
  @moduledoc false

  alias AtlasTui.Text

  @label_width 16

  @doc false
  def label_width, do: @label_width

  @doc false
  def pad_line(line, width) do
    used = Enum.reduce(line, 0, fn {_, text}, used -> used + display_width(text) end)
    line ++ [{:plain, String.duplicate(" ", max(width - used, 0))}]
  end

  # List prefixes and part frames can leave fewer than ten columns. Use the
  # actual budget; Text.wrap's reading/editor defaults remain unchanged.
  @doc false
  def list_wrap(text, width) do
    text
    |> String.split("\n")
    |> Enum.flat_map(fn line ->
      for {start, length} <- Text.rows(line, max(width, 1)),
          do: line |> String.slice(start, length) |> String.trim_trailing()
    end)
  end

  @doc false
  def text_lines(text, width), do: Enum.map(detail_wrap(text, max(width, 1)), &[{:plain, &1}])

  # `label` before the first line of `text`, the rest under it; under the label when
  # too little room is left beside it.
  @doc false
  def hanging(label, text, width, label_style, text_style) do
    room = width - display_width(label)

    if room >= 12 do
      indent = String.duplicate(" ", display_width(label))
      [first | rest] = detail_wrap(text, room)

      [
        [{label_style, label}, {text_style, first}]
        | Enum.map(rest, &[{:plain, indent}, {text_style, &1}])
      ]
    else
      [
        [{label_style, String.trim_trailing(label)}]
        | Enum.map(detail_wrap(text, width), &[{text_style, &1}])
      ]
    end
  end

  @doc false
  def title(text, width), do: Enum.map(Text.wrap(text, width - 2), &[{:bold, " " <> &1}])

  # How long a row has been where it stands (Control's `since`), compact: `15d`, `6h`,
  # `46m`, `today` (under a minute); empty without a time.
  @doc false
  def age(since, now) do
    case DateTime.from_iso8601(since || "") do
      {:ok, at, _} ->
        seconds = max(DateTime.diff(now, at), 0)

        cond do
          seconds >= 86_400 -> "#{div(seconds, 86_400)}d"
          seconds >= 3_600 -> "#{div(seconds, 3_600)}h"
          seconds >= 60 -> "#{div(seconds, 60)}m"
          true -> "today"
        end

      _ ->
        ""
    end
  end

  @doc false
  def fit(segments, width) do
    {fitted, _} =
      Enum.reduce(segments, {[], width}, fn {style, text}, {acc, left} ->
        text = cell_take(text, max(left, 0))
        {[{style, text} | acc], left - display_width(text)}
      end)

    Enum.reverse(fitted)
  end

  @doc false
  def pad(text, n), do: String.pad_trailing(String.slice(text, 0, n), n)

  # Keep paragraph/list wrapping, then fit by terminal cells without dropping text.
  @doc false
  def detail_wrap(text, width) do
    text |> Text.wrap(width) |> Enum.flat_map(&detail_cell_rows(&1, width))
  end

  defp detail_cell_rows("", _width), do: [""]

  defp detail_cell_rows(text, width) do
    first = cell_take(text, width)

    {first, rest} =
      if first == "",
        do: String.next_grapheme(text),
        else: {first, binary_part(text, byte_size(first), byte_size(text) - byte_size(first))}

    if rest == "", do: [first], else: [first | detail_cell_rows(rest, width)]
  end

  @doc false
  def single_line(nil), do: ""

  def single_line(text), do: text |> String.replace(~r/\s+/u, " ") |> String.trim()

  @doc false
  def cell_pad(text, width) do
    text = cell_cut(text, width)
    text <> String.duplicate(" ", max(width - display_width(text), 0))
  end

  # Use the same native cell widths as OTP's terminal driver, keeping grapheme
  # clusters intact. Joined emoji may reserve extra cells rather than overflow.
  @doc false
  def display_width(text), do: display_width(text, 0)

  def display_width("", width), do: width

  def display_width(text, width) do
    {grapheme, rest} = String.next_grapheme(text)
    display_width(rest, width + grapheme_width(grapheme))
  end

  defp grapheme_width(grapheme) do
    {width, emoji} =
      for <<cp::utf8 <- grapheme>>, reduce: {0, false} do
        {width, emoji} -> {width + :prim_tty.npwcwidth(cp), emoji or cp in [0xFE0F, 0x20E3]}
      end

    if emoji, do: max(width, 2), else: width
  end

  @doc false
  def cell_cut(_text, width) when width <= 0, do: ""

  def cell_cut(text, width) do
    taken = cell_take(text, width)
    if byte_size(taken) == byte_size(text), do: text, else: cell_take(taken, width - 1) <> "…"
  end

  defp cell_take(text, width), do: binary_part(text, 0, cell_bytes(text, width, 0))

  defp cell_bytes("", _width, bytes), do: bytes

  defp cell_bytes(text, width, bytes) do
    {grapheme, rest} = String.next_grapheme(text)
    cells = grapheme_width(grapheme)

    if cells <= width,
      do: cell_bytes(rest, width - cells, bytes + byte_size(grapheme)),
      else: bytes
  end
end
