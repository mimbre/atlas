defmodule AtlasTui.View.Card do
  @moduledoc false

  alias AtlasTui.Model

  import AtlasTui.View.Cells

  # A card: `lines` on a surface of their own (`AtlasTui.Palette`, cards), a column in from
  # the page's edge, a column of padding left and right, each row filled edge to edge; its
  # top and bottom rows are straight half blocks in the surface's colour; no lines.
  # `kind` is `:card`, `:card_selected` (the one selected: the
  # primary tinted surface) or `:card_error` (what went wrong: a card, its heading in the
  # error colour and saying so). Where the terminal reports no truecolor
  # (`console.truecolor`), a card is its lines behind a left bar ▌, or ▉ when selected.
  # Too narrow for a card: its lines alone. Its lines fit `card_width/1`.
  @doc false
  def card([], _width, _kind, _model), do: []

  def card(lines, width, _kind, _model) when width < 6, do: lines

  def card(lines, width, kind, %Model{console: %{truecolor: false}}) do
    {bar, glyph} =
      %{
        card: {:rest_frame, "▌"},
        card_selected: {:frame, "▉"},
        card_error: {:error_frame, "▌"}
      }[kind]

    for line <- lines,
        do: [{:plain, " "}, {bar, glyph}, {:plain, " "} | fit(line, card_width(width))]
  end

  def card(lines, width, kind, _model) do
    {surface, edge} =
      if kind == :card_selected,
        do: {:card_selected, :card_selected_edge},
        else: {:card, :card_edge}

    inner = card_width(width)
    fill = width - 1
    pad = {{surface, :plain}, " "}

    rows =
      for line <- lines do
        content =
          for {style, text} <- pad_line(fit(line, inner), inner), do: {{surface, style}, text}

        [{:plain, " "}, pad | content] ++ [pad]
      end

    [[{:plain, " "}, {edge, String.duplicate("▄", fill)}]] ++
      rows ++ [[{:plain, " "}, {edge, String.duplicate("▀", fill)}]]
  end

  # The width of a card's lines in a card `width` wide (its margin, padding or bar).
  @doc false
  def card_width(width), do: max(width - 3, 1)
end
