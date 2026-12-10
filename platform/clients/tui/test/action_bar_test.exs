defmodule AtlasTui.ActionBarTest do
  @moduledoc """
  The action bar (`AtlasTui.View.ActionBar`): while an item the viewer has a step on is open,
  the bottom line says the step, its Finished outcomes and passing it on, on their keys,
  and acts on that item from the list beside it too; edits stay in the legend. Without
  such an item the bottom line is the navigation it was.
  """
  use ExUnit.Case, async: true

  alias AtlasTui.{ConsoleProjectionFixture, Model, PanelFixture, View}

  @widget "/k/widget/K-1"

  defp answer(label, key, role, extra),
    do:
      Map.merge(
        %{"label" => label, "key" => key, "to" => @widget <> "/answer/" <> key, "role" => role},
        extra
      )

  defp edits,
    do: %{
      "id" => "actions",
      "type" => "actions",
      "props" => %{
        "actions" => [
          %{"label" => "Update", "key" => "u", "to" => @widget <> "/edit"},
          %{"label" => "Delete", "key" => "x", "to" => @widget <> "/delete"}
        ]
      }
    }

  defp header(eyebrow, title, icon, step),
    do: %{
      "id" => "header",
      "type" => "header",
      "props" => %{
        "eyebrow" => eyebrow,
        "key" => "K-1",
        "title" => title,
        "icon" => icon,
        "step" => step
      }
    }

  defp page(blocks, markup \\ []),
    do: %{
      "op" => "page",
      "path" => @widget,
      "title" => "Widget K-1",
      "reason" => "open",
      "blocks" => blocks,
      "markup" => markup
    }

  defp forward, do: answer("Forward", "f", "pass_on", %{"weight" => "other"})
  defp back, do: answer("Back to bo", "B", "pass_on", %{"weight" => "other"})

  # An Instruction: its steps, Carried out, and passing it on.
  defp instruction do
    page([
      header("CARRY IT OUT", "Rotate the signing key", "checklist", "Carry it out"),
      %{
        "id" => "step-1",
        "type" => "instruction",
        "props" => %{"n" => 1, "lines" => [%{"kind" => "text", "text" => "Rotate it."}]}
      },
      %{
        "id" => "answers",
        "type" => "answers",
        "props" => %{
          "answers" => [
            answer("Carried out", "d", "outcome", %{"weight" => "main"}),
            forward(),
            back()
          ]
        }
      },
      edits()
    ])
  end

  # Something to accept: what it is made of in a panel with Accept and Not accepted, Suggest
  # among its answers, Forward and Back to its sender.
  defp to_accept do
    panel =
      PanelFixture.page(:accept)["blocks"]
      |> hd()
      |> update_in(["props", "answers"], fn answers ->
        Enum.map(answers, &Map.put(&1, "role", "outcome"))
      end)
      |> put_in(["props", "actions"], [])

    page([
      header("TO ACCEPT", "A newcomer finds their way", "frame", "Accept the proposals"),
      panel,
      %{
        "id" => "answers",
        "type" => "answers",
        "props" => %{
          "answers" => [
            answer("Suggest", "s", "outcome", %{"weight" => "other", "note" => true}),
            forward(),
            back()
          ]
        }
      },
      edits()
    ])
  end

  # A proposal: its only card, answered by Accept, and Decline.
  defp proposal do
    original = PanelFixture.page(:proposal)

    blocks =
      Enum.map(original["blocks"], fn
        %{"type" => "header"} = block ->
          block
          |> put_in(["props", "step"], "Decide how we store examples")
          |> put_in(["props", "icon"], "scales")

        %{"type" => "option"} = block ->
          put_in(block, ["props", "answer", "role"], "outcome")

        %{"type" => "answers"} = block ->
          update_in(block, ["props", "answers"], fn answers ->
            Enum.map(answers, &Map.put(&1, "role", "outcome")) ++ [forward()]
          end)

        block ->
          block
      end)

    %{original | "blocks" => blocks}
  end

  # Stuck work as Control sends it: an option each for Retry and Close it (their Choose
  # the outcomes), its agent's log (no outcome) and Forward among the answers.
  defp stuck do
    option = fn n, text, key, weight ->
      %{
        "id" => "option-#{n}",
        "type" => "option",
        "props" => %{
          "n" => n,
          "text" => text,
          "fields" => [],
          "answer" => answer("Choose", key, "outcome", %{"weight" => weight})
        }
      }
    end

    page([
      header("WIDGET", "Build", "ticket", "Decide what to do with it"),
      # Control's Retry is on `r`, which takes Refresh's key; the fixture keeps Refresh.
      option.(1, "Retry", "t", "main"),
      option.(2, "Close it", "c", "other"),
      %{
        "id" => "answers",
        "type" => "answers",
        "props" => %{
          "answers" => [
            %{"label" => "Agent's log", "key" => "l", "to" => "/k/run/W-134"},
            forward()
          ]
        }
      },
      edits()
    ])
  end

  defp bottom(model, width), do: View.plain([segments(model, width)])

  # The bar stands right above the rule over the notice and the status line.
  defp segments(model, width) do
    rows = View.render(model, width, 30, 5)
    rule = Enum.find_index(rows, &(View.plain([&1]) == String.duplicate("─", width)))
    Enum.at(rows, rule - 1)
  end

  defp style(segments, text), do: for({style, ^text} <- segments, do: style)

  test "an Instruction: the step, Carried out, then passing it on; no edits" do
    bar = instruction() |> PanelFixture.projected() |> bottom(140)

    assert bar =~ ~r/^ ■ Carry it out   d Carried out   │   f Forward   B Back to bo +\? Keys$/
    refute bar =~ "Update"
    refute bar =~ "Delete"
    assert String.length(bar) == 140
  end

  test "outcomes in the answers' style, passing on quieter" do
    segments = instruction() |> PanelFixture.projected() |> segments(140)

    assert style(segments, "d") == [:key]
    assert style(segments, " Carried out") == [:info]
    assert style(segments, "f") == [:muted]
    assert style(segments, " Forward") == [:muted]
    assert style(segments, "?") == [:key]
  end

  test "something to accept: Accept, Not accepted and Suggest are its outcomes" do
    bar = to_accept() |> PanelFixture.projected() |> bottom(190)

    assert bar =~
             ~r/^ ▰ Accept the proposals   a Accept   n Not accepted   s Suggest   │   f Forward   B Back to bo +\? Keys$/
  end

  test "a proposal: its card is the answers' Accept, then Decline" do
    bar = proposal() |> PanelFixture.projected() |> bottom(140)

    assert bar =~
             ~r/^ ◆ Decide how we store examples   1 Accept   2 Decline   │   f Forward +\? Keys$/
  end

  test "a decision's alternatives: each Choose says its option, in Control's order" do
    original = PanelFixture.page(:choice)

    blocks =
      Enum.map(original["blocks"], fn
        %{"type" => "header"} = block ->
          put_in(block, ["props", "step"], "Decide")

        %{"type" => "option"} = block ->
          put_in(block, ["props", "answer", "role"], "outcome")

        %{"type" => "answers"} = block ->
          update_in(block, ["props", "answers"], fn [decline | rest] ->
            [Map.put(decline, "role", "outcome") | rest]
          end)

        block ->
          block
      end)

    bar = %{original | "blocks" => blocks} |> PanelFixture.projected() |> bottom(140)

    assert bar =~ ~r/^ ◆ Decide   1 Use files   2 Use memory   3 Decline all +\? Keys$/
    refute bar =~ "Recommended"
    refute bar =~ "log"
  end

  test "stuck work: Retry and Close; its agent's log is no outcome" do
    bar = stuck() |> PanelFixture.projected() |> bottom(140)

    assert bar =~
             ~r/^ • Decide what to do with it   t Retry   c Close it   │   f Forward +\? Keys$/

    refute bar =~ "log"
  end

  test "narrower: passing on gives way first, from its right, then the outcomes; never wraps" do
    model = to_accept() |> PanelFixture.projected()

    assert bottom(model, 100) =~
             ~r/^ ▰ Accept the proposals   a Accept   n Not accepted   s Suggest   │   f Forward   … +\? Keys$/

    assert bottom(model, 80) =~
             ~r/^ ▰ Accept the proposals   a Accept   n Not accepted   s Suggest   … +\? Keys$/

    assert bottom(model, 60) =~ ~r/^ ▰ Accept the proposals   a Accept   … +\? Keys$/
    assert bottom(model, 40) =~ ~r/^ ▰ Accept the proposals   … +\? Keys$/

    for width <- [100, 80, 60, 40, 30, 20] do
      assert String.length(bottom(model, width)) == width, inspect(width)
      assert bottom(model, width) =~ "? Keys", inspect(width)
    end
  end

  test "only the step left and still too wide: the step is cut" do
    model = to_accept() |> PanelFixture.projected()
    assert bottom(model, 24) =~ ~r/^ ▰ Accept[^…]*…   … +\? Keys$/
  end

  test "only keys Control projects now: an answer it does not bind is not shown" do
    page = instruction()
    message = PanelFixture.message(page)

    message =
      Map.update!(message, "blocks", fn blocks ->
        Enum.map(blocks, fn
          %{"type" => "console_action", "props" => %{"keys" => ["B"]}} = action ->
            put_in(action, ["props", "available"], false)

          block ->
            block
        end)
      end)

    model = ConsoleProjectionFixture.projected(page, message)
    bar = bottom(model, 140)
    assert bar =~ "f Forward"
    refute bar =~ "Back to bo"
  end

  test "no step on the page: the bottom line is the legend's key, as before" do
    page = Map.update!(instruction(), "blocks", &tl/1)
    assert page |> PanelFixture.projected() |> bottom(140) =~ ~r/^ \? Keys *$/
  end

  test "a form open on the item: its own keys, not the bar" do
    model = instruction() |> PanelFixture.projected()
    model = %{model | ask: "what now"}
    refute bottom(model, 140) =~ "Carried out"
  end

  # In columns: the list, the item's page beside it.

  @tabs [%{"id" => "assigned", "label" => "Inbox", "to" => "/", "section" => "work"}]

  defp inbox do
    %{
      "op" => "page",
      "path" => "/",
      "title" => "Inbox",
      "reason" => "open",
      "blocks" => [
        %{
          "id" => "list",
          "type" => "list",
          "props" => %{"rows" => [%{"label" => "Widget K-1", "id" => "K-1", "to" => @widget}]}
        }
      ]
    }
  end

  defp columns(width, page) do
    model = Model.new("test")

    model = %{
      model
      | connected: true,
        console: %{
          model.console
          | phase: :ready,
            stale: false,
            viewport: {width, 36},
            shell: %{"revision" => "fixture", "title" => "Atlas Console", "tabs" => @tabs}
        }
    }

    {model, [{:send, %{"op" => "open", "to" => @widget}}]} =
      ConsoleProjectionFixture.receive(model, inbox())

    {model, []} = AtlasTui.Console.receive(model, PanelFixture.message(page))
    model
  end

  test "in columns, with the focus on the list: the bar of the item open beside it" do
    model = columns(190, to_accept())
    assert AtlasTui.Columns.focus(model) == :list

    assert bottom(model, 190) =~
             ~r/^ ▰ Accept the proposals   a Accept   n Not accepted   s Suggest   │   f Forward   B Back to bo +\? Keys$/

    # The same with the focus on the page.
    {model, []} = Model.key(model, :right)
    assert AtlasTui.Columns.focus(model) == :page
    assert bottom(model, 190) =~ ~r/^ ▰ Accept the proposals   a Accept/
  end

  test "in columns, its keys act on the item from the list" do
    model = columns(190, to_accept())
    assert AtlasTui.Columns.focus(model) == :list

    {_model, effects} = Model.key(model, {:char, "a"})
    assert [{:send, %{"op" => "submit", "endpoint" => "answer"}}] = effects

    {_model, effects} = Model.key(model, {:char, "f"})
    assert [{:send, %{"op" => "open", "to" => @widget <> "/answer/f"}}] = effects
  end

  test "in columns, the list alone (nothing open beside it): the navigation as before" do
    model = Model.new("test")

    model = %{
      model
      | connected: true,
        console: %{
          model.console
          | phase: :ready,
            stale: false,
            viewport: {190, 36},
            shell: %{"revision" => "fixture", "title" => "Atlas Console", "tabs" => @tabs}
        }
    }

    page = put_in(inbox()["blocks"], [hd(inbox()["blocks"]) |> put_in(["props", "rows"], [])])
    {model, []} = ConsoleProjectionFixture.receive(model, page)
    bar = bottom(model, 190)
    refute bar =~ "│"
    assert bar =~ "? Keys"
  end
end
