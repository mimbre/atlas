defmodule AtlasControl.PanelTest do
  # A page where its owner decides, in the state a kind's `panel` names, sends that panel:
  # what to accept (the items under it, each with its details), what to ship (its checks)
  # and what to do with stuck work (what went wrong, and a choice), filled from the fact,
  # what points at it and its latest records (`Shop.Paneled`).
  use ExUnit.Case, async: false

  alias AtlasControl.{FakeStore, Shop}

  defmodule DeclaredPage do
    for {name, arity} <- Shop.Paneled.__info__(:functions), name not in [:kinds, :restart] do
      args = Macro.generate_arguments(arity, __MODULE__)
      defdelegate unquote(name)(unquote_splicing(args)), to: Shop.Paneled
    end

    def kinds do
      Enum.map(Shop.Paneled.kinds(), fn
        %{name: "widget"} = kind ->
          Map.put(kind, :page, %{
            "state" => ["state"],
            "items" => %{"relation" => "of_widget", "empty" => %{}},
            "details" => [%{"title" => "Widget", "fields" => ["shade"]}]
          })

        kind ->
          kind
      end)
    end

    def restart(
          "widget",
          _fact,
          %{"card" => %{"presentation" => %{"status" => "completed"}}},
          %{key: "ada"},
          _actors
        ),
        do: %{label: "Restart", key: "g", run: "R-1"}

    def restart(kind, fact, parts, viewer, actors),
      do: Shop.Paneled.restart(kind, fact, parts, viewer, actors)
  end

  setup do
    Application.put_env(:atlas_bus, :store, "store-#{System.unique_integer([:positive])}")
    AtlasBus.drop_hints(0)
    start_supervised!({FakeStore, model: Shop.Paneled})
    start_supervised!(AtlasControl.FakeFlow)
    name = :"gateway_#{System.unique_integer([:positive])}"
    start_supervised!({AtlasControl.Gateway, port: 0, name: name, model: Shop.Paneled})

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(AtlasControl.Sessions),
          do: DynamicSupervisor.terminate_child(AtlasControl.Sessions, pid)
    end)

    Application.put_env(:atlas_control, :tui_user, "ada")
    on_exit(fn -> Application.delete_env(:atlas_control, :tui_user) end)
    FakeStore.put("ada", %{"name" => "Ada"}, "member")
    FakeStore.put("C-W-1", %{"of" => "W-1"}, "card", %{"held_by" => ["ada"]})

    FakeStore.origin("card", "C-W-1", "held_by", %{
      "since" => "2026-11-26T09:00:00Z",
      "by" => "flow",
      "cause" => "its parts are proposed"
    })

    %{port: AtlasControl.Gateway.port(name)}
  end

  @since "2026-11-26T09:00:00Z"

  # The work on W-1 in `state`, held by Ada, as Facts presents it.
  defp in_state(state) do
    shown = Enum.find(Shop.Paneled.presentation(), &(&1["kind"] == "card"))["states"][state]
    FakeStore.put("C-W-1", %{"of" => "W-1", "step" => state}, "card", %{"held_by" => ["ada"]})

    FakeStore.present("card", "C-W-1", %{
      "flow" => "review",
      "status" => "active",
      "state" => state,
      "actionable" => true,
      "reopened" => false,
      "expected" => shown["expected"],
      "why" => shown["why"],
      "todo" => shown["todo"],
      "owner" => ["ada"],
      "manual" => false,
      "handover" => nil,
      "deadline" => nil
    })
  end

  defp open(port, path) do
    {:ok, s} =
      :gen_tcp.connect(~c"127.0.0.1", port, [
        :binary,
        packet: :line,
        active: false,
        buffer: 4_194_304
      ])

    on_exit(fn -> :gen_tcp.close(s) end)

    put(s, %{
      "op" => "hello",
      "env" => "test",
      "client" => "tui",
      "surface" => "console",
      "spec" => AtlasControl.Blocks.version()
    })

    assert %{"op" => "welcome", "surface" => "console"} = next(s, "welcome")
    next(s, "page")
    put(s, %{"op" => "open", "to" => path})
    {s, next(s, "page")}
  end

  defp put(s, message), do: :ok = :gen_tcp.send(s, [JSON.encode!(message), "\n"])

  defp next(s, op) do
    {:ok, line} = :gen_tcp.recv(s, 0, 5_000)

    case JSON.decode!(line) do
      %{"op" => ^op} = message -> message
      _ -> next(s, op)
    end
  end

  defp panel(page), do: Enum.find(page["blocks"], &(&1["type"] == "panel"))["props"]

  defp keys(page),
    do: for(%{"type" => "console_action"} = a <- page["blocks"], do: a["props"]["keys"])

  test "Console keeps action-bearing declared pages usable" do
    name = :"declared_gateway_#{System.unique_integer([:positive])}"

    start_supervised!(
      Supervisor.child_spec({AtlasControl.Gateway, port: 0, name: name, model: DeclaredPage},
        id: name
      )
    )

    port = AtlasControl.Gateway.port(name)

    FakeStore.put("W-1", %{"title" => "Lamp", "state" => "open"}, "widget", %{
      "card" => ["C-W-1"]
    })

    for {state, answer_keys} <- [{"check", ~w(a n)}, {"stuck", ~w(r c)}] do
      in_state(state)
      {socket, page} = open(port, "/k/widget/W-1")
      assert page["path"] == "/k/widget/W-1"

      rendered_keys =
        case state do
          "check" ->
            Enum.map(panel(page)["answers"], & &1["key"])

          "stuck" ->
            for %{"type" => "option", "props" => %{"answer" => answer}} <- page["blocks"],
                do: answer["key"]
        end

      assert rendered_keys == answer_keys

      for key <- answer_keys do
        assert Enum.count(keys(page), &(&1 == [key])) == 1
      end

      item = Enum.find(page["blocks"], &(&1["id"] == "item"))
      item_keys = Enum.map(item["props"]["actions"], & &1["key"])
      assert item_keys == if(state == "check", do: answer_keys, else: [])

      put(socket, %{"op" => "open", "to" => "/k/widget"})
      assert %{"path" => "/k/widget"} = next(socket, "page")
    end

    FakeStore.present("card", "C-W-1", %{
      "flow" => "review",
      "run" => "R-1",
      "status" => "completed",
      "state" => "done",
      "owner" => ["ada"]
    })

    {socket, page} = open(port, "/k/widget/W-1")
    assert Enum.count(keys(page), &(&1 == ["g"])) == 1

    assert Enum.any?(page["blocks"], fn block ->
             block["type"] == "answers" and
               Enum.any?(block["props"]["answers"], &(&1["key"] == "g"))
           end)

    assert Enum.find(page["blocks"], &(&1["id"] == "item"))["props"]["actions"] == []
    put(socket, %{"op" => "open", "to" => "/k/widget"})
    assert %{"path" => "/k/widget"} = next(socket, "page")
  end

  test "to accept: the items under it in order, each with what, done and needs; a and n", %{
    port: port
  } do
    FakeStore.put("W-1", %{"title" => "Lamp", "state" => "open"}, "widget", %{
      "card" => ["C-W-1"]
    })

    FakeStore.put(
      "P-2",
      %{"title" => "Switch", "rank" => 2, "notes" => "Turns it on. Done when: it clicks"},
      "part",
      %{"of_widget" => ["W-1"]}
    )

    FakeStore.put("P-1", %{"title" => "Base", "rank" => 1, "notes" => "Holds it."}, "part", %{
      "of_widget" => ["W-1"]
    })

    # The same step as the base: built together with it, needing neither.
    FakeStore.put("P-3", %{"title" => "Cord", "rank" => 1, "notes" => "Feeds it."}, "part", %{
      "of_widget" => ["W-1"]
    })

    for {key, kind} <- [{"I-1", "plan"}, {"I-2", "plan"}, {"I-3", "inspect"}],
        do:
          FakeStore.put(key, %{"title" => key, "kind" => kind}, "inspection", %{
            "inspection_of" => ["W-1"]
          })

    in_state("check")
    {_s, page} = open(port, "/k/widget/W-1")
    p = panel(page)

    assert p["heading"] == "TO ACCEPT"
    assert p["title"] == "Parts of W-1 · Lamp"
    assert p["key"] == "W-1"
    assert p["aside"] == "3 parts"

    assert p["byline"] == [
             %{"text" => "Proposed by I-2"},
             %{"text" => "", "since" => @since},
             %{"text" => "built in this order"}
           ]

    assert [base, cord, switch] = p["items"]
    assert {base["key"], base["label"], base["to"]} == {"P-1", "Base", "/k/part/P-1"}

    assert base["details"] == [
             %{"label" => "What", "value" => "Holds it."},
             %{"label" => "Done", "value" => "—"},
             %{"label" => "Needs", "value" => "—"}
           ]

    assert cord["key"] == "P-3"
    assert List.last(cord["details"]) == %{"label" => "Needs", "value" => "—"}

    assert switch["details"] == [
             %{"label" => "What", "value" => "Turns it on."},
             %{"label" => "Done", "value" => "it clicks"},
             %{"label" => "Needs", "value" => "P-1, P-3"}
           ]

    # The answers are the page's own: Accept at once (the main one), Not accepted with a
    # note (its form; the no).
    assert [
             %{
               "key" => "a",
               "label" => "Accept",
               "to" => "/k/widget/W-1/answer/a",
               "weight" => "main"
             } =
               yes,
             %{"key" => "n", "label" => "Not accepted", "note" => true, "weight" => "decline"} =
               no
           ] = p["answers"]

    refute Map.has_key?(yes, "note")
    refute Map.has_key?(no, "submit_to")

    assert p["actions"] == [
             %{
               "label" => "Full proposal",
               "key" => "i",
               "to" => "/k/inspection/I-2",
               "help" => "Open inspection I-2"
             }
           ]

    assert ["a"] in keys(page) and ["n"] in keys(page) and ["i"] in keys(page)

    # The panel lists the parts: no list of them besides it.
    refute Enum.any?(page["blocks"], &(&1["id"] == "list:of_widget"))
  end

  test "not accepted asks its note first, then answers with it", %{port: port} do
    FakeStore.put("W-1", %{"title" => "Lamp", "state" => "open"}, "widget", %{
      "card" => ["C-W-1"]
    })

    in_state("check")
    {s, _page} = open(port, "/k/widget/W-1")
    put(s, %{"op" => "open", "to" => "/k/widget/W-1/answer/n"})
    form = Enum.find(next(s, "page")["blocks"], &(&1["type"] == "form"))
    assert Enum.any?(form["props"]["inputs"], &(&1["name"] == "note"))

    put(s, %{
      "op" => "submit",
      "to" => "/k/widget/W-1/answer/n",
      "values" => %{"note" => "Too dim"}
    })

    assert %{"reason" => "stored"} = next(s, "page")

    assert %{"cause" => "Too dim", "values" => %{"state" => "dropped"}} =
             List.last(FakeStore.sent())
  end

  test "to ship: its checks from the fact and its latest inspection, its link and record", %{
    port: port
  } do
    FakeStore.put(
      "W-1",
      %{"title" => "Lamp", "shade" => "light", "site" => "https://example.invalid/w/605"},
      "widget",
      %{"card" => ["C-W-1"]}
    )

    FakeStore.put("I-1", %{"title" => "I-1", "kind" => "inspect"}, "inspection", %{
      "inspection_of" => ["W-1"]
    })

    in_state("ship")
    {_s, page} = open(port, "/k/widget/W-1")
    p = panel(page)

    assert p["heading"] == "TO SHIP"
    assert p["title"] == "#605 Lamp"

    assert p["byline"] == [
             %{"text" => "W-1"},
             %{"text" => "by I-1"},
             %{"text" => "waiting", "since" => @since}
           ]

    # An inspection without its verdict says nothing yet.
    assert p["checks"] == [
             %{"label" => "Shade", "state" => "success", "text" => "Light"},
             %{"label" => "Inspection", "state" => "none", "text" => "—"}
           ]

    assert p["answers"] == []

    assert p["links"] == [
             %{"label" => "Open its site", "key" => "o", "url" => "https://example.invalid/w/605"}
           ]

    assert p["actions"] == [
             %{
               "label" => "Full inspection",
               "key" => "r",
               "to" => "/k/inspection/I-1",
               "help" => "Open inspection I-1"
             }
           ]

    # One o on the page: the panel's.
    assert Enum.count(keys(page), &(&1 == ["o"])) == 1

    FakeStore.put(
      "I-2",
      %{
        "title" => "I-2",
        "kind" => "inspect",
        "verdict" => "faulty",
        "answer" => "\n  It flickers.\nMore."
      },
      "inspection",
      %{"inspection_of" => ["W-1"]}
    )

    {_s, page} = open(port, "/k/widget/W-1")

    assert %{"label" => "Inspection", "state" => "error", "text" => "Faulty · It flickers."} =
             Enum.at(panel(page)["checks"], 1)
  end

  test "stuck: a stack of simple blocks, what went wrong, then each answer as an option", %{
    port: port
  } do
    FakeStore.put(
      "W-1",
      %{"title" => "Lamp", "failure" => "The bulb did not fit."},
      "widget",
      %{"card" => ["C-W-1"]}
    )

    FakeStore.put(
      "I-1",
      %{"title" => "I-1", "kind" => "inspect", "attempt" => "2"},
      "inspection",
      %{
        "inspection_of" => ["W-1"]
      }
    )

    in_state("stuck")
    {_s, page} = open(port, "/k/widget/W-1")
    refute panel(page)

    assert [
             {"header", "header",
              %{
                "eyebrow" => "YOUR DECISION",
                "key" => "W-1",
                "title" => "W-1 is stuck: what now?"
              }},
             {"why", "text",
              %{"text" => "inspect · attempt 2 failed · stuck", "since" => @since}},
             {"failure", "text",
              %{
                "label" => "What went wrong",
                "text" => "The bulb did not fit.",
                "role" => "error"
              }},
             {"option-1", "option", retry},
             {"option-2", "option", close},
             {"answers", "answers", %{"answers" => [log | _]}},
             {"actions", "actions", %{"actions" => [_ | _]}},
             {"list:of_widget", "list", _},
             {"item", "item", %{"actions" => []}} | _
           ] =
             for(
               b <- page["blocks"],
               b["type"] != "console_action",
               do: {b["id"], b["type"], b["props"]}
             )

    assert %{
             "n" => 1,
             "text" => "Retry",
             "badge" => "★ Recommended",
             "tone" => "success",
             "fields" => [%{"label" => "Consequences", "value" => "Inspects it again."}],
             "answer" => %{
               "label" => "Choose",
               "key" => "r",
               "to" => "/k/widget/W-1/answer/r",
               "weight" => "main"
             }
           } = retry

    assert %{
             "n" => 2,
             "text" => "Close it",
             "fields" => [%{"label" => "Consequences", "value" => "Ends it."}],
             "answer" => %{
               "label" => "Choose",
               "key" => "c",
               "to" => "/k/widget/W-1/answer/c",
               "weight" => "other"
             }
           } = close

    refute Map.has_key?(close, "badge")
    # Under the options, which carry the main answer, the page's other answers weigh other.
    assert %{
             "label" => "Inspector's log",
             "key" => "l",
             "to" => "/k/inspection/I-1",
             "weight" => "other"
           } = log

    assert ["r"] in keys(page) and ["c"] in keys(page) and ["l"] in keys(page)

    # Nothing recorded of what went wrong: it says so.
    FakeStore.put("W-1", %{"title" => "Lamp", "failure" => "none"}, "widget", %{
      "card" => ["C-W-1"]
    })

    {_s, page} = open(port, "/k/widget/W-1")
    assert Enum.find(page["blocks"], &(&1["id"] == "failure"))["props"]["text"] == "—"
  end

  test "someone who does not hold the work sees no panel", %{port: port} do
    FakeStore.put("W-1", %{"title" => "Lamp"}, "widget", %{"card" => ["C-W-1"]})
    in_state("check")
    Application.put_env(:atlas_control, :tui_user, "bob")
    {_s, page} = open(port, "/k/widget/W-1")
    refute Enum.any?(page["blocks"], &(&1["type"] == "panel"))
  end
end
