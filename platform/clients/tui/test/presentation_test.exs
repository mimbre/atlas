defmodule AtlasTui.PresentationTest do
  use ExUnit.Case, async: true
  alias AtlasTui.{Console, Model, Palette, View}

  defp model do
    model = Model.new("test")

    model = %{
      model
      | connected: true,
        console: %{
          model.console
          | phase: :ready,
            stale: false,
            shell: %{
              "title" => "Atlas Console",
              "revision" => "fixture",
              "tabs" => [
                %{
                  "id" => "widgets",
                  "label" => "Widgets",
                  "to" => "/k/widget",
                  "section" => "work"
                }
              ]
            }
        }
    }

    page = %{
      "op" => "page",
      "path" => "/k/widget",
      "title" => "Widgets",
      "blocks" => [
        %{
          "id" => "list",
          "type" => "list",
          "props" => %{
            "title" => "Widgets",
            "rows" => [
              %{
                "id" => "W-01",
                "to" => "/k/widget/W-01",
                "label" => "A title that remains readable at narrow widths",
                "detail" => "Descriptive metadata without workflow inference"
              },
              %{
                "id" => "W-02",
                "to" => "/k/widget/W-02",
                "label" => "Second title",
                "detail" => "Another detail"
              }
            ]
          }
        }
      ]
    }

    actual =
      __DIR__ |> Path.join("fixtures/console-actions.json") |> File.read!() |> JSON.decode!()

    page = actual |> Map.merge(page) |> Map.put("blocks", page["blocks"] ++ actual["blocks"])
    {model, []} = Console.receive(model, page)
    assert model.console.action_error == nil
    model
  end

  test "both themes keep all text roles above 4.5:1 contrast on their own surface" do
    for theme <- [:light, :dark],
        role <- [
          :plain,
          :bold,
          :dim,
          :selected,
          :cursor,
          :header,
          :env_test,
          :ok,
          :pending,
          :error,
          :info,
          :muted,
          {:selected, :muted},
          {:selected, :regular},
          {:selected, :inbox_read},
          :inbox_read,
          :pending_selected
        ] do
      {fg, bg} = Palette.colors(role, theme)
      [low, high] = Enum.sort([luminance(fg), luminance(bg)])
      assert (high + 0.05) / (low + 0.05) >= 4.5, "#{theme} #{inspect(role)}"
    end
  end

  test "each tone's dot stands out at 3:1 in its own colour in both themes" do
    for theme <- [:light, :dark],
        role <- [:tone_attention, :tone_active, :tone_waiting, :tone_done] do
      {fg, bg} = Palette.colors(role, theme)
      [low, high] = Enum.sort([luminance(fg), luminance(bg)])
      assert (high + 0.05) / (low + 0.05) >= 3, "#{theme} #{inspect(role)}"
    end

    # In dark the dot is the colour itself: waiting reads blue, not near-white.
    assert {{r, g, b}, _} = Palette.colors(:tone_waiting, :dark)
    assert b > r + 100 and b > g + 100
  end

  test "unread icons are primary and distinguishable on both surfaces" do
    for theme <- [:light, :dark], role <- [:inbox_unread, {:selected, :inbox_unread}] do
      {fg, bg} = Palette.colors(role, theme)
      assert Palette.contrast(fg, bg) >= 3
      assert elem(fg, 2) > elem(fg, 0) + 100
    end

    for theme <- [:light, :dark],
        tone <- [:tone_attention, :tone_active, :tone_waiting, :tone_done] do
      {fg, bg} = Palette.colors({:selected, tone}, theme)
      assert Palette.contrast(fg, bg) >= 4.5
      assert bg == elem(Palette.colors(:selected, theme), 1)
    end

    for theme <- [:light, :dark] do
      ansi = Palette.ansi({:selected, :regular}, theme) |> IO.iodata_to_binary()
      refute ansi =~ ~r/^\e\[0;[12];/

      assert Palette.contrast(
               elem(Palette.colors({:selected, :regular}, theme), 0),
               elem(Palette.colors({:selected, :regular}, theme), 1)
             ) >= 4.5
    end
  end

  test "both themes keep the columns' frames above 3:1 on their own surface" do
    for theme <- [:light, :dark], role <- [:frame, :rest_frame] do
      {fg, bg} = Palette.colors(role, theme)
      [low, high] = Enum.sort([luminance(fg), luminance(bg)])
      assert (high + 0.05) / (low + 0.05) >= 3, "#{theme} #{inspect(role)}"
    end
  end

  test "a column without the focus draws its selection quiet: legible, grey, never bold" do
    for theme <- [:light, :dark] do
      {fg, bg} = Palette.colors(:selected_quiet, theme)
      {_text, page} = Palette.colors(:plain, theme)
      {_, lit} = Palette.colors(:selected, theme)
      assert Palette.contrast(fg, bg) >= 4.5
      assert bg != page and bg != lit
      {r, g, b} = bg
      assert r == g and g == b
      refute IO.iodata_to_binary(Palette.ansi(:selected_quiet, theme)) =~ ~r/^\e\[0;1;/
      assert Palette.colors({:selected_quiet, :muted}, theme) == {fg, bg}
    end
  end

  test "the header bar is primary in every environment and only a non-prod one is badged" do
    for env <- ["prod", "test"], count <- [nil, "3"], width <- [20, 60] do
      base = model()
      [bar | _] = AtlasTui.ConsoleView.header(%{base | env: env, count: count}, width)
      {badged, rest} = Enum.split_with(bar, fn {style, _} -> style == :env_test end)

      assert Enum.all?(rest, fn {style, _} -> style == :header end), inspect(bar)
      cells = Enum.sum(Enum.map(bar, &String.length(elem(&1, 1))))
      assert if(count, do: cells >= width, else: cells == width)
      # Production is plain bar text; test wears the warning badge.
      assert badged == if(env == "prod", do: [], else: [{:env_test, " #{env} "}])
    end

    for theme <- [:light, :dark] do
      assert {white, primary} = Palette.colors(:header, theme)
      assert white == {255, 255, 255}
      assert {r, g, b} = primary
      assert b > r and b > g
      # The test badge is orange, Prism's warning, under dark text.
      assert {_, {242, 141, 21}} = Palette.colors(:env_test, theme)
      assert Palette.ansi(:env_test, theme) |> IO.iodata_to_binary() =~ "\e[0;1;"
      assert Palette.ansi(:header, theme) |> IO.iodata_to_binary() =~ "\e[0;1;"
    end
  end

  test "theme selection is deterministic and unknown settings retain dark default" do
    assert Palette.theme("light") == :light
    assert Palette.theme("dark") == :dark
    assert Palette.theme(nil) == :dark
    assert Palette.theme("other") == :dark
  end

  test "actual rendering preserves labels, selection marker and status in either palette" do
    model = model()

    for width <- [20, 38, 100] do
      rows = View.render(model, width, 40, 5)
      text = View.plain(rows)
      assert text =~ "Widgets · 2"
      assert text =~ "› W-01"
      assert text =~ "Second"
      assert text =~ "connected"
      for row <- rows, do: assert(Enum.sum(Enum.map(row, &String.length(elem(&1, 1)))) <= width)
      refute text =~ ~r/[┌└]─* ?Widgets/u

      for theme <- [:light, :dark] do
        ansi = rows |> View.to_ansi(theme) |> IO.iodata_to_binary()
        assert String.replace(ansi, ~r/\e\[[0-9;]*[mKHJ]/, "") |> String.contains?("› W-01")
        assert ansi =~ "48;2;"
      end
    end

    assert model.values == %{}
  end

  test "empty content remains visible and disconnected/error status keeps literal meaning" do
    model = model()

    model = %{
      model
      | blocks: [%AtlasTui.Blocks.List{title: "Widgets", rows: [], empty: "No widgets yet."}]
    }

    assert model |> View.render(60, 20, 5) |> View.plain() =~ "No widgets yet."
    model = %{model | connected: false, notice: %{tone: "error", text: "Cannot save"}}
    text = model |> View.render(60, 20, 5) |> View.plain()
    assert text =~ "not connected"
    assert text =~ "✗ Cannot save"
  end

  test "supplied highlight tones remain labeled without color and do not infer workflow state" do
    for {tone, label, style} <- [
          {"ok", "OK", :ok},
          {"pending", "Pending", :pending},
          {"error", "Error", :error},
          {"info", "Info", :info},
          {"custom", "custom", :dim}
        ] do
      m = model()

      m = %{
        m
        | markup: [
            %{
              "kind" => "highlight",
              "start" => "list",
              "end" => "list",
              "value" => %AtlasTui.Blocks.Highlight{tone: tone}
            }
          ]
      }

      rows = View.render(m, 60, 40, 5)
      assert View.plain(rows) =~ "[#{label}]"
      assert Enum.any?(rows, &Enum.member?(&1, {style, "[#{label}]"}))
      assert View.plain(rows) =~ "W-01"
      refute model() |> View.render(60, 40, 5) |> View.plain() =~ "[#{label}]"
    end
  end

  test "list headings retain their count at every narrow width" do
    for width <- 1..20 do
      rows = View.render(model(), width, 240, 5)

      heading =
        for row <- rows, {style, text} <- row, style == :bold or text =~ "·", into: "", do: text

      assert String.replace(heading, ~r/\s/u, "") =~ "Widgets·2"
      for row <- rows, do: assert(Enum.sum(Enum.map(row, &String.length(elem(&1, 1)))) <= width)
    end
  end

  test "a page's groups show as one filter row with counts, the shown one selected" do
    m = model()

    groups = %AtlasTui.Blocks.Groups{
      groups:
        for {label, count, active} <- [
              {"All", 3, false},
              {"Build", 2, true},
              {"Design", 1, false}
            ] do
          %AtlasTui.Blocks.Group{label: label, count: count, to: "/_open", active: active}
        end
    }

    rows = View.render(%{m | blocks: [groups | m.blocks], ids: ["groups" | m.ids]}, 60, 40, 5)
    assert View.plain(rows) =~ "[All 3] [• Build 2] [Design 1]"
    assert Enum.any?(rows, &Enum.member?(&1, {:active, "[• Build 2]"}))
    assert Enum.any?(rows, &Enum.member?(&1, {:dim, "[All 3]"}))
    assert View.plain(rows) =~ "W-01"
  end

  test "pending targets keep the shell but hide previous content and action affordances" do
    model = model()

    for legend <- [nil, %{scroll: 0}],
        width <- [60, 140] do
      pending = %{
        model
        | console: %{model.console | expected: "/k/part", restoring: false, legend: legend}
      }

      text = pending |> View.render(width, 30, 5) |> View.plain()
      assert text =~ "Atlas Console"
      assert text =~ "Loading…"
      refute text =~ "W-01"
      refute text =~ "Second title"
      refute text =~ "Keys"
    end
  end

  test "reconnection restoration retains the actual request draft rather than a loading body" do
    model = model()
    {model, []} = Model.agent_action(model, "Ask", nil)
    {model, []} = Model.literal(model, {:char, "Draft request"})

    restoring = %{
      model
      | console: %{model.console | expected: model.path, restoring: true}
    }

    text = restoring |> View.render(90, 30, 5) |> View.plain()
    assert text =~ "Draft request"
    assert text =~ "W-01"
    refute text =~ "Loading…"
  end

  test "detail labels and values remain complete and separated across widths" do
    for width <- [24, 38, 80, 140],
        label <- ["Short", "Context window tokens", "Exactly16Letters", "実行状況 é の長いフィールド名"] do
      value = "VALUE" <> String.duplicate("界é", 12) <> "_END"
      origin = %{since: nil, by: "tester", cause: "原因界é_END"}

      item = %AtlasTui.Blocks.Item{
        title: "Details",
        fields: [%{label: label, value: value, origin: origin}]
      }

      rows = View.render(%{model() | blocks: [item], markup: []}, width, 80, 5)
      text = View.plain(rows) |> String.replace(~r/\s/u, "")
      assert text =~ String.replace(label, ~r/\s/u, "")
      assert text =~ value
      assert text =~ "bytester·原因界é_END"

      for row <- rows,
          {left, right} <- Enum.zip(row, Enum.drop(row, 1)),
          elem(left, 0) == :dim and elem(right, 0) == :plain,
          String.contains?(elem(right, 1), "VALUE") do
        assert String.ends_with?(elem(left, 1), " ")
      end
    end
  end

  test "narrower than 80 a row keeps its key and title and drops its state" do
    wide = model() |> View.render(80, 40, 5) |> View.plain()
    assert wide =~ ~r/W-01  .*Descriptive/u

    narrow = model() |> View.render(79, 40, 5) |> View.plain()
    assert narrow =~ ~r/› W-01  A title/u
    refute narrow =~ "Descriptive"
    refute narrow =~ "Another detail"
  end

  test "one column of page content is at most 100 wide from the left edge; the chrome spans the terminal" do
    model = model()

    for {width, body} <- [{140, 100}, {80, 80}] do
      text = model |> View.render(width, 40, 5) |> View.plain() |> String.split("\n")
      header = AtlasTui.ConsoleView.header(model, width)
      assert View.body_width(model, width) == body

      # The body starts at the left edge, not centred, and no page line reaches past its
      # width: the room left over is at the far right.
      row = Enum.find(text, &(&1 =~ "› W-01"))
      assert String.starts_with?(row, " › W-01")
      page = text |> Enum.drop(length(header)) |> Enum.drop(-3)
      assert Enum.all?(page, &(String.length(&1) <= body))
      # The tab/title bar and the footer rule span the whole terminal.
      [bar | _] = header
      assert Enum.sum(Enum.map(bar, &String.length(elem(&1, 1)))) >= width
      assert Enum.any?(text, &(&1 == String.duplicate("─", width)))
    end
  end

  defp luminance({r, g, b}) do
    [r, g, b]
    |> Enum.map(fn value ->
      value = value / 255
      if value <= 0.04045, do: value / 12.92, else: :math.pow((value + 0.055) / 1.055, 2.4)
    end)
    |> Enum.zip([0.2126, 0.7152, 0.0722])
    |> Enum.sum_by(fn {value, weight} -> value * weight end)
  end

  defp narrow_content(width, framed, label, detail) do
    m = model()
    row = %AtlasTui.Blocks.Row{id: "ID12345", label: label, detail: detail, to: "/k/widget/one"}

    markup =
      if framed,
        do: [
          %{
            "kind" => "part",
            "start" => "items",
            "end" => "items",
            "value" => %AtlasTui.Blocks.Part{title: "Part", role: "related"}
          }
        ],
        else: []

    m = %{
      m
      | blocks: [%AtlasTui.Blocks.List{title: "Items", rows: [row]}],
        ids: ["items"],
        markup: markup,
        console: %{m.console | shell: nil},
        updated: nil
    }

    View.render(m, width, 160, 5)
  end

  test "each item occupies one adjacent row with inline metadata and no separators" do
    rows = View.render(model(), 110, 40, 5)
    lines = String.split(View.plain(rows), "\n")
    first = Enum.find_index(lines, &String.contains?(&1, "W-01"))
    second = Enum.find_index(lines, &String.contains?(&1, "W-02"))
    assert second == first + 1
    assert Enum.at(lines, first) =~ "Descriptive"
    assert Enum.at(lines, second) =~ "Second title"
    assert Enum.at(lines, second) =~ "Another detail"

    assert Enum.any?(Enum.at(rows, first), fn {style, text} ->
             style == :dim and String.contains?(text, "Descriptive")
           end)
  end

  test "ID title and compact summary columns align without displaying provenance prose" do
    m = model()
    [list] = m.blocks

    rows = [
      %AtlasTui.Blocks.Row{
        id: "I1",
        label: "Short",
        detail: "Test it · since yesterday · Flow: completed",
        to: "/k/widget/one"
      },
      %AtlasTui.Blocks.Row{
        id: "LONG-ID",
        label: "界語é longer title",
        detail: "Build it · 3/4 · since today · Assigned by someone",
        to: "/k/widget/two"
      },
      %AtlasTui.Blocks.Row{id: nil, label: "No ID", detail: nil, to: "/k/widget/three"}
    ]

    rendered = View.render(%{m | blocks: [%{list | rows: rows}]}, 90, 30, 5) |> View.plain()
    lines = String.split(rendered, "\n")
    first = Enum.find(lines, &String.contains?(&1, "Short"))
    second = Enum.find(lines, &String.contains?(&1, "界語"))
    third = Enum.find(lines, &String.contains?(&1, "No ID"))

    column = fn line, text ->
      line
      |> String.split(text, parts: 2)
      |> hd()
      |> String.graphemes()
      |> Enum.sum_by(&if(&1 in ["界", "語"], do: 2, else: 1))
    end

    assert column.(first, "Short") == column.(second, "界語")
    assert column.(first, "Short") == column.(third, "No ID")
    assert column.(first, "Test it") == column.(second, "Build it")
    assert second =~ "Build it · 3/4"
    refute rendered =~ "since"
    refute rendered =~ "Flow:"
    refute rendered =~ "Assigned by someone"
  end

  test "narrow and framed items stay single-line without splitting wide or combining graphemes" do
    for framed <- [false, true],
        width <- if(framed, do: 8..40, else: 1..40) do
      rows = narrow_content(width, framed, String.duplicate("界語é❤️1️⃣", 20), "meta\nstatus")
      selected = Enum.filter(rows, &Enum.any?(&1, fn {style, _} -> style == :selected end))
      assert length(selected) == 1
      assert View.plain(selected) =~ "›"

      for row <- rows do
        text = Enum.map_join(row, &elem(&1, 1))
        refute text =~ "\n"
        assert String.valid?(text)

        cells =
          text
          |> String.graphemes()
          |> Enum.sum_by(&if(&1 in ["界", "語", "❤️", "1️⃣"], do: 2, else: 1))

        assert cells <= width
      end
    end
  end

  defp toned(width, selected \\ 1, truecolor \\ true) do
    m = put_in(model().console.truecolor, truecolor)
    now = ~U[2026-11-26 12:00:00Z]
    ago = &(now |> DateTime.add(-&1, :second) |> DateTime.to_iso8601())

    rows = [
      %AtlasTui.Blocks.Row{id: "W-0", label: "Nothing said", to: "/k/widget/W-0"},
      %AtlasTui.Blocks.Row{
        id: "W-1",
        label: "Pay the supplier invoice",
        detail: "Decide",
        to: "/k/widget/W-1",
        tone: "attention",
        since: ago.(15 * 86_400 + 600)
      },
      %AtlasTui.Blocks.Row{
        id: "W-2",
        label: "Build the release",
        detail: "Implement",
        to: "/k/widget/W-2",
        tone: "active",
        since: ago.(6 * 3_600 + 60)
      },
      %AtlasTui.Blocks.Row{
        id: "W-3",
        label: "Review the copy",
        to: "/k/widget/W-3",
        tone: "waiting",
        since: ago.(46 * 60)
      },
      %AtlasTui.Blocks.Row{
        id: "W-4",
        label: "Ship it",
        to: "/k/widget/W-4",
        tone: "done",
        since: ago.(5)
      }
    ]

    m = %{
      m
      | blocks: [%AtlasTui.Blocks.List{title: "Widgets", rows: rows}],
        ids: ["list"],
        markup: [],
        console: %{m.console | shell: nil},
        now: now,
        selected: selected
    }

    lines = View.render(m, width, 40, 5)
    Map.new(rows, fn row -> {row.id, Enum.find(lines, &(View.plain([&1]) =~ row.id))} end)
  end

  test "read state, selection and status remain independent" do
    m = model()

    rows = [
      %AtlasTui.Blocks.Row{
        id: "U-1",
        label: "Unread item",
        to: "/u",
        icon: "scales",
        tone: "attention",
        unread: true
      },
      %AtlasTui.Blocks.Row{
        id: "R-1",
        label: "Read item",
        to: "/r",
        icon: "checklist",
        tone: "active",
        unread: false
      },
      %AtlasTui.Blocks.Row{
        id: "N-1",
        label: "Legacy item",
        to: "/n",
        icon: "frame",
        tone: "waiting"
      },
      %AtlasTui.Blocks.Row{
        label: "Keyless item",
        to: "/x",
        icon: "frame",
        tone: "attention",
        unread: true
      }
    ]

    for selected <- 0..3, width <- [60, 100] do
      m = %{
        m
        | blocks: [%AtlasTui.Blocks.List{rows: rows}],
          ids: ["list"],
          markup: [],
          console: %{m.console | shell: nil},
          selected: selected
      }

      lines = View.render(m, width, 40, 5)
      row = fn id -> Enum.find(lines, &(View.plain([&1]) =~ id)) end
      unread = row.("U-1")
      read = row.("R-1")
      legacy = row.("N-1")
      keyless = row.("Keyless item")
      assert View.plain([unread]) =~ "*"
      refute View.plain([read]) =~ "*"
      assert {:tone_waiting, "▰"} in legacy
      refute View.plain([legacy]) =~ "*"

      assert {if(selected == 0, do: {:selected, :inbox_unread}, else: :inbox_unread), "◆"} in unread

      assert {if(selected == 1, do: {:selected, :inbox_read}, else: :inbox_read), "■"} in read

      assert Enum.any?(unread, fn {style, text} ->
               style == if(selected == 0, do: {:selected, :tone_attention}, else: :tone_attention) and
                 text =~ "U-1"
             end)

      assert Enum.any?(read, fn {style, text} ->
               style == if(selected == 1, do: {:selected, :tone_active}, else: :tone_active) and
                 text =~ "R-1"
             end)

      assert Enum.any?(keyless, fn {style, text} ->
               style == if(selected == 3, do: {:selected, :tone_attention}, else: :tone_attention) and
                 text =~ "Keyless item"
             end)

      assert Enum.any?(read, fn {style, text} ->
               style == if(selected == 1, do: {:selected, :regular}, else: :muted) and
                 text =~ "Read item"
             end)

      assert View.plain([unread]) =~ "›" == (selected == 0)
      assert View.plain([read]) =~ "›" == (selected == 1)
    end
  end

  test "monochrome output retains selection, focus and named states without RGB" do
    assert Palette.truecolor?("truecolor", nil)
    assert Palette.truecolor?("24bit", "")
    refute Palette.truecolor?("truecolor", "1")
    refute Palette.truecolor?(nil, nil)

    for style <- [
          :selected,
          {:selected, :muted},
          {:selected, :regular},
          {:selected, :inbox_unread},
          {:selected, :inbox_read},
          {:selected, :tone_attention},
          :active,
          :cursor
        ] do
      assert IO.iodata_to_binary(Palette.ansi(style, :dark, false)) == "\e[0;7m"
    end

    rows = toned(100, 1, false)

    for {id, tone} <- [
          {"W-1", "attention"},
          {"W-2", "active"},
          {"W-3", "waiting"},
          {"W-4", "done"}
        ] do
      assert View.plain([rows[id]]) =~ "[#{tone}]"
    end

    output = View.to_ansi(Map.values(rows), :dark, false) |> IO.iodata_to_binary()
    refute output =~ "38;2;"
    refute output =~ "48;2;"
    assert output =~ "\e[0;7m"
    assert View.to_ansi([[{:plain, "x"}]], :dark) |> IO.iodata_to_binary() =~ "38;2;"
  end

  test "a selected row's dot carries the same colours as on the row unselected" do
    dot = fn lines -> Enum.find(lines["W-1"], &match?({_, "●"}, &1)) |> elem(0) end

    for theme <- [:dark, :light] do
      assert AtlasTui.Palette.colors(dot.(toned(100, 1)), theme) ==
               AtlasTui.Palette.colors(dot.(toned(100, 2)), theme)
    end
  end

  test "each row shows where it stands as a coloured dot, and how long, before its title" do
    lines = toned(100)
    text = Map.new(lines, fn {id, line} -> {id, View.plain([line])} end)

    # The dot comes before the id, in the colour of its meaning on every row, the selected
    # one too; a row Control says nothing of has none.
    for {id, role} <- [{"W-2", :tone_active}, {"W-3", :tone_waiting}, {"W-4", :tone_done}] do
      assert {role, "●"} in lines[id]
      assert String.split(text[id], "●") |> hd() |> String.trim() == ""
    end

    assert {:tone_attention, "●"} in lines["W-1"]
    assert text["W-1"] =~ ~r/›\s*● W-1/
    refute text["W-0"] =~ "●"

    # The age, compact and right-aligned, between the id and the title.
    ends =
      for {id, age, title} <- [
            {"W-1", "15d", "Pay the supplier invoice"},
            {"W-2", "6h", "Build the release"},
            {"W-3", "46m", "Review the copy"},
            {"W-4", "today", "Ship it"}
          ] do
        assert text[id] =~ ~r/#{id}\s+#{age}  #{title}/
        [before | _] = String.split(text[id], age <> "  " <> title)
        String.length(before) + String.length(age)
      end

    assert length(Enum.uniq(ends)) == 1

    # A done row is muted; the others are not.
    assert Enum.any?(lines["W-4"], fn {style, text} -> style == :muted and text =~ "Ship it" end)
    refute Enum.any?(lines["W-2"], &match?({:muted, _}, &1))
  end

  test "a known kind uses its icon for the status, retaining its colour when selected" do
    m = model()

    rows = [
      %AtlasTui.Blocks.Row{
        id: "D-1",
        label: "Pick a store",
        to: "/k/decision/D-1",
        tone: "attention",
        icon: "scales"
      },
      %AtlasTui.Blocks.Row{id: "TD-1", label: "Rotate", to: "/k/to_do/TD-1", icon: "checklist"},
      %AtlasTui.Blocks.Row{id: "X-1", label: "Odd", to: "/k/odd/X-1", icon: "nonsense"}
    ]

    m = %{
      m
      | blocks: [%AtlasTui.Blocks.List{title: "Mixed", rows: rows}],
        ids: ["list"],
        markup: [],
        console: %{m.console | shell: nil}
    }

    lines = View.render(m, 100, 40, 5)

    text =
      Map.new(rows, fn row ->
        {row.id, View.plain([Enum.find(lines, &(View.plain([&1]) =~ row.id))])}
      end)

    assert text["D-1"] =~ ~r/◆ D-1/
    refute text["D-1"] =~ "●"
    assert text["TD-1"] =~ ~r/■ TD-1/
    refute text["X-1"] =~ ~r/[◆■▰▲•]/
    decision = Enum.find(lines, &(View.plain([&1]) =~ "D-1"))
    assert {:tone_attention, "◆"} in decision

    # The keys stay in one column, a row without a known glyph keeping its blank cell.
    columns =
      for id <- ["D-1", "TD-1", "X-1"],
          do: text[id] |> String.split(id) |> hd() |> String.length()

    assert Enum.uniq(columns) |> length() == 1
  end

  test "a narrow list drops the age before it cuts a title" do
    widths = for width <- 20..100, do: {width, View.plain([toned(width)["W-1"]])}

    for {_width, line} <- widths, line =~ "…", do: refute(line =~ "15d")
    assert Enum.any?(widths, fn {_, line} -> line =~ "15d" end)

    assert Enum.any?(widths, fn {_, line} ->
             line =~ "Pay the supplier invoice" and not (line =~ "15d")
           end)
  end

  test "embedded whitespace in item labels and metadata cannot create extra terminal rows" do
    rows = narrow_content(100, false, "first\nsecond\ttitle", "status\r\nmetadata")
    [selected] = Enum.filter(rows, &Enum.any?(&1, fn {style, _} -> style == :selected end))
    text = Enum.map_join(selected, &elem(&1, 1))
    assert text =~ "first second title"
    assert text =~ "status metadata"
  end
end
