defmodule AtlasControl.PagesTest do
  use ExUnit.Case, async: true

  alias AtlasControl.{Pages, Shop}

  # The neutral model as Control serves it, and the same shop with one thing more or
  # different (`AtlasControl.Shop`).
  @d AtlasControl.Model.catalog(Shop)
  defp shop(variant), do: AtlasControl.Model.catalog(Module.concat(Shop, variant))

  test "answer viewers use the model's decider, never a caller-supplied fallback" do
    model = Map.put(@d, :actors, %{"decider" => %{"key" => "ada"}})
    form = %{by: "bob", by_kind: "member", assists: "ada", decider: "bob"}

    assert Pages.AnswerPage.answer_viewer(model, form) ==
             %{key: "bob", kind: "member", assists: "ada", decider: "ada"}
  end

  defp fact(key, values, version \\ "v1"),
    do: %{"key" => key, "values" => values, "version" => version}

  # A page from Facts' answers to its reads; a fact whose work is presented carries the
  # presentation Facts derives from its runs (`running/4`).
  defp render(route, m, answers, form \\ %{}), do: Pages.render(route, m, answers, form)

  # The actions a fact's page offers beside the flow's next steps: its actions block's,
  # none when it has no such block.
  defp more({:item, _, _} = route, m, answers, form \\ %{}) do
    %{blocks: blocks} = render(route, m, answers, form)

    case Enum.find(blocks, &(&1["id"] == "actions")) do
      %{"type" => "actions", "props" => %{"actions" => actions}} -> actions
      nil -> []
    end
  end

  # The page while the run that presents its work is active in `state`.
  defp render_run(route, m, state, answers, form \\ %{}),
    do: render(route, m, running(answers, route, m, state), form)

  # Facts' answers to `route`'s reads, with the work on each fact a presenter writes on
  # presented as Facts derives it while the run that presents it is active in `state`:
  # what is expected is what Flow wrote, while what Flow wrote agrees with the run's state;
  # why and the todo are the state's; the owner is who the owner relation links.
  defp running(answers, route, m, state) do
    module = if is_map(m), do: m.module, else: m
    reads = Pages.reads(route, m)
    {read, rest} = Enum.split(answers, length(reads))

    presented =
      for {{kind, content}, answer} <- Enum.zip(reads, read) do
        p =
          content["presentation"] == true &&
            Enum.find(module.presentation(), &(&1["kind"] == kind))

        # A fixture that gives its own presentation (a run that ended, say) keeps it.
        present = &Map.put_new_lazy(&1, "presentation", fn -> view(p, &1, state) end)

        case {p, answer} do
          {nil, _} ->
            answer

          {false, _} ->
            answer

          {_, %{"fact" => %{} = fact}} ->
            %{answer | "fact" => present.(fact)}

          {_, %{"facts" => facts}} when is_list(facts) ->
            %{answer | "facts" => Enum.map(facts, present)}

          _ ->
            answer
        end
      end

    presented ++ rest
  end

  defp view(p, fact, state) do
    values = fact["values"] || %{}
    agrees = p["state_field"] == nil or values[p["state_field"]] == state
    shown = p["states"][state] || %{}
    origin = get_in(fact, ["origins", p["owner_relation"] || ""]) || %{}
    blank = &if(&1 in [nil, ""], do: nil, else: &1)

    %{
      "state" => state,
      "status" => "active",
      "flow" => "f",
      "reopened" => false,
      "actionable" => agrees,
      "expected" => if(agrees, do: blank.(p["field"] && values[p["field"]])),
      "why" => shown["why"],
      "todo" => if(agrees, do: shown["todo"]),
      "owner" => (p["owner_relation"] && get_in(fact, ["links", p["owner_relation"]])) || [],
      "manual" => origin["by"] not in [nil, "flow", "migration"],
      "handover" => nil,
      "deadline" => blank.(p["deadline_field"] && values[p["deadline_field"]])
    }
  end

  test "failed reads preserve typed codes without deriving them from prose" do
    for code <- ["exact_identity_required", "store_error", nil] do
      failure = %{"error" => ":exact_identity_required"}
      failure = if code, do: Map.put(failure, "code", code), else: failure
      page = render({:list, "widget"}, @d, [failure])
      assert [%{"type" => "confirm", "props" => props}] = page.blocks
      assert props["code"] == code
      assert props["text"] =~ ":exact_identity_required"
    end
  end

  test "only kinds without a parent are on top; one top kind opens its list at once" do
    assert Pages.Kinds.top_kinds(@d) == ["widget"]
    assert Pages.reads(:home, @d) == [{"widget", %{}}]
    page = render(:home, @d, [%{"facts" => []}])
    assert %{title: "Widgets", back: nil, blocks: [%{"type" => "list"}]} = page
  end

  test "routes and paths are each other's inverse" do
    for route <- [
          {:list, "widget"},
          {:new, "widget"},
          {:item, "widget", "W-1"},
          {:edit, "widget", "W 1"},
          {:delete, "widget", "W/1"}
        ] do
      assert Pages.route(Pages.path(route)) == route
    end
  end

  test "Control serves exactly the contract's pages: each one, and nothing else" do
    for page <- AtlasControl.Blocks.pages() do
      params = Map.new(page.params, &{&1, "x #{&1}"})
      path = AtlasControl.Blocks.path(page.name, params)
      route = Pages.route(path)

      refute route == :unknown, "page #{page.name} (#{path}) is not served"

      # The Workers board's path (deprecated) shows the Machines page, at its own path.
      if page.name == :workers,
        do: assert(Pages.path(route) == "/machines"),
        else: assert(Pages.path(route) == path)
    end

    for path <- ["/nothing", "/k", "/k/widget/W-1/sideways", "/k/widget/W-1/links", "/k/"] do
      assert Pages.route(path) == :unknown

      assert %{title: "No such page", blocks: [%{"props" => %{"text" => text}}]} =
               render(Pages.route(path), @d, [])

      assert text == "Control serves no page at this path."
    end
  end

  test "every destination a page names is a page of the contract" do
    widget = Map.put(fact("W-1", %{"title" => "One"}), "links", %{"checked_by" => ["ada"]})
    part = Map.put(fact("P-1", %{"title" => "Wheel"}), "links", %{"of_widget" => ["W-1"]})
    list = %{"facts" => [widget]}

    pages = [
      render(:home, @d, [list]),
      render(:kinds, @d, []),
      render({:list, "widget"}, @d, [list]),
      render({:new, "widget"}, @d, []),
      render({:new, "part", {"of_widget", "W-1"}}, @d, []),
      render({:item, "widget", "W-1"}, @d, [
        %{"fact" => widget, "incoming" => %{}},
        %{"facts" => [part]}
      ]),
      render({:item, "part", "P-1"}, @d, [%{"fact" => part}, %{"facts" => []}]),
      render({:edit, "part", "P-1"}, @d, [%{"fact" => part}, list]),
      render({:delete, "part", "P-1"}, @d, [%{"fact" => part, "incoming" => %{}}])
    ]

    destinations =
      for page <- pages,
          to <- [page.back | destinations(page.blocks)],
          is_binary(to),
          not String.contains?(to, "<key>"),
          do: to

    assert length(destinations) > 20

    for to <- destinations,
        do: assert({:ok, _, _} = AtlasControl.Blocks.match(to), "#{to} is no page")
  end

  test "every submit endpoint of the contract acts on a page; every form submits to one" do
    submits = for %{call: :submit} = e <- AtlasControl.Blocks.endpoints(), do: e

    for endpoint <- submits do
      params = Map.new(endpoint.params, &{&1, "x #{&1}"})
      route = Pages.submit_route(endpoint.name, params)

      # The page a submit endpoint acts on is the one at the same path: its form's own.
      assert Pages.route(Pages.path(route)) == route

      assert {:ok, endpoint.name, params} ==
               AtlasControl.Blocks.endpoint(:submit, Pages.path(route))

      assert %{takes: :values, replies: [%{name: :stored}, %{name: :refused}]} = endpoint
    end

    part = Map.put(fact("P-1", %{"title" => "Wheel"}), "links", %{"of_widget" => ["W-1"]})

    forms = [
      render({:new, "widget"}, @d, []),
      render({:new, "part", {"of_widget", "W-1"}}, @d, []),
      render({:edit, "part", "P-1"}, @d, [%{"fact" => part}, %{"facts" => []}]),
      render({:delete, "part", "P-1"}, @d, [%{"fact" => part, "incoming" => %{}}])
    ]

    submits_to =
      for page <- forms,
          %{"props" => props} <- page.blocks,
          to <- [props["submit_to"], props["confirm_to"]],
          is_map(to),
          do: to

    assert length(submits_to) == 4

    for to <- submits_to,
        do: assert({:ok, _, _} = Pages.submit_call(to), "#{inspect(to)} is no submit")

    assert AtlasControl.Blocks.endpoint(:submit, "/k/widget") == :error
  end

  defp destinations(value) when is_map(value) do
    Enum.flat_map(value, fn
      {key, to} when key in ~w(to back cancel_to submit_to confirm_to) and is_binary(to) -> [to]
      {_key, inner} -> destinations(inner)
    end)
  end

  defp destinations(value) when is_list(value), do: Enum.flat_map(value, &destinations/1)
  defp destinations(_value), do: []

  test "a list shows each fact's primary value, key and chosen values, sorted by key" do
    answer = %{
      "facts" => [
        fact("W-2", %{"title" => "Two", "done" => true}),
        fact("W-1", %{"title" => "One", "shade" => "dark"})
      ]
    }

    %{blocks: [%{"props" => list}]} = render({:list, "widget"}, @d, [answer])

    assert [
             %{"id" => "W-1", "label" => "One", "detail" => "Dark", "to" => "/k/widget/W-1"},
             %{"id" => "W-2", "label" => "Two", "detail" => "done"}
           ] = list["rows"]

    assert [%{"key" => "c", "to" => "/k/widget/new", "label" => "Create widget"}] =
             list["actions"]
  end

  test "a row names its item's kind in plain words" do
    answer = %{"facts" => [fact("W-1", %{"title" => "One"})]}
    %{blocks: [%{"props" => list}]} = render({:list, "widget"}, @d, [answer])
    assert [%{"id" => "W-1", "kind" => "Widget"}] = list["rows"]
  end

  test "a row has its kind's icon, as the model names it; a kind without one, none" do
    answer = %{"facts" => [fact("W-1", %{"title" => "One"})]}
    %{blocks: [%{"props" => list}]} = render({:list, "widget"}, @d, [answer])
    assert [%{"id" => "W-1", "icon" => "widget"}] = list["rows"]

    answer = %{"facts" => [fact("P-1", %{"title" => "One"})]}
    %{blocks: [%{"props" => list}]} = render({:list, "part"}, @d, [answer])
    assert [%{"id" => "P-1"} = row] = list["rows"]
    refute Map.has_key?(row, "icon")
  end

  test "rows that all say the same detail say none; one that differs keeps every detail" do
    dark = fn key -> fact(key, %{"title" => key, "shade" => "dark"}) end

    %{blocks: [%{"props" => list}]} =
      render({:list, "widget"}, @d, [%{"facts" => [dark.("W-1"), dark.("W-2")]}])

    assert Enum.map(list["rows"], &Map.has_key?(&1, "detail")) == [false, false]

    # One row alone keeps its detail: nothing else says it.
    %{blocks: [%{"props" => list}]} =
      render({:list, "widget"}, @d, [%{"facts" => [dark.("W-1")]}])

    assert [%{"detail" => "Dark"}] = list["rows"]

    light = fact("W-3", %{"title" => "W-3", "shade" => "light"})

    %{blocks: [%{"props" => list}]} =
      render({:list, "widget"}, @d, [%{"facts" => [dark.("W-1"), dark.("W-2"), light]}])

    assert Enum.map(list["rows"], & &1["detail"]) == ["Dark", "Dark", "Light"]
  end

  test "a row's detail: its choice by its label, then the flags set; also under a parent" do
    # As a row of a kind a connector fills reads "Open · draft".
    fitted = shop(Fitted)

    under = fn key, values ->
      Map.put(fact(key, Map.put(values, "title", key)), "links", %{"of_widget" => ["W-1"]})
    end

    parts = %{
      "facts" => [
        under.("P-1", %{"fit" => "tight", "spare" => true}),
        under.("P-2", %{"fit" => "loose", "spare" => false}),
        under.("P-3", %{})
      ]
    }

    widget = %{"fact" => fact("W-1", %{"title" => "One"}), "incoming" => %{}}
    %{blocks: blocks} = render({:item, "widget", "W-1"}, fitted, [widget, parts])
    assert [list] = for(%{"type" => "list", "props" => %{"rows" => [_ | _]} = p} <- blocks, do: p)
    assert Enum.map(list["rows"], & &1["detail"]) == ["Tight · spare", "Loose", nil]

    %{blocks: [%{"props" => list}]} = render({:list, "part"}, fitted, [parts])
    assert hd(list["rows"])["detail"] == "Tight · spare"
  end

  test "an item shows every described property, and a list of the facts that point at it" do
    answer = %{
      "fact" => fact("W-1", %{"title" => "One", "shade" => "light"}),
      "incoming" => %{"of_widget" => ["P-1"]}
    }

    parts = %{"facts" => [fact("P-1", %{"title" => "Wheel"})]}

    assert Pages.reads({:item, "widget", "W-1"}, @d) == [
             {"widget", %{"key" => "W-1"}},
             {"part", %{"linked" => %{"of_widget" => "W-1"}}}
           ]

    %{
      back: "/k/widget",
      blocks: [
        %{"id" => "item", "type" => "item", "props" => item},
        %{"id" => "actions", "type" => "actions"},
        %{"id" => "list:of_widget", "type" => "list", "props" => list}
      ],
      markup: markup
    } =
      render({:item, "widget", "W-1"}, @d, [answer, parts])

    # Two parts, by what they hold: the main part (the fact) and the related part (the
    # related list, in a section that carries its title). Nothing about how they look.
    assert [
             %{
               "kind" => "part",
               "start" => "item",
               "end" => "actions",
               "props" => %{"title" => "Content", "role" => "main"}
             },
             %{
               "kind" => "part",
               "start" => "list:of_widget",
               "end" => "list:of_widget",
               "props" => %{"title" => "References", "role" => "related"}
             },
             %{
               "kind" => "section",
               "start" => "list:of_widget",
               "end" => "list:of_widget",
               "props" => %{"title" => "Parts"}
             }
           ] = markup

    assert item["title"] == "Widget W-1: One"

    assert Enum.map(item["fields"], &{&1["label"], &1["value"]}) == [
             {"Id", "W-1"},
             {"Title", "One"},
             {"Shade", "Light"},
             {"Done", "no"},
             {"Notes", "—"}
           ]

    refute Map.has_key?(list, "title")
    assert [%{"label" => "Wheel", "to" => "/k/part/P-1"}] = list["rows"]

    refute Map.has_key?(list, "actions")

    # No flow covers it: no next step among the fact's actions...
    assert item["actions"] == []

    # ...the rest are its actions block's, none a page of its own.
    assert [_ | _] = actions = more({:item, "widget", "W-1"}, @d, [answer, parts])
    refute Enum.any?(actions, & &1["page"])

    assert %{
             "label" => "Create part",
             "key" => "c",
             "to" => "/k/part/new/of_widget/W-1",
             "icon" => "create",
             "help" => "Create a new part"
           } in more(
             {:item, "widget", "W-1"},
             @d,
             [answer, parts]
           )

    %{blocks: [_, _, %{"props" => none}]} =
      render({:item, "widget", "W-1"}, @d, [answer, %{"facts" => []}])

    assert none["empty"] == "No parts yet."
  end

  test "a fact that points at a parent names it, and goes back and away to it" do
    part = %{
      "fact" => %{
        "key" => "P-1",
        "values" => %{"title" => "Wheel"},
        "links" => %{"of_widget" => ["W-1"]},
        "version" => "v1"
      }
    }

    %{
      back: "/k/widget/W-1",
      blocks: [%{"props" => item}, %{"id" => "actions"}, parent],
      markup: markup
    } =
      render({:item, "part", "P-1"}, @d, [part])

    assert {"Of widget", "W-1"} in Enum.map(item["fields"], &{&1["label"], &1["value"]})

    # Among its references, to open it from.
    assert %{"id" => "parent:of_widget", "type" => "list", "props" => %{"rows" => rows}} = parent
    assert [%{"id" => "W-1", "label" => "Widget", "to" => "/k/widget/W-1"} = row] = rows
    refute Map.has_key?(row, "detail")

    assert %{"kind" => "section", "props" => %{"title" => "Of widget"}} =
             Enum.find(markup, &(&1["start"] == "parent:of_widget" and &1["kind"] == "section"))

    assert Pages.after_delete(@d, "part", part) == {:item, "widget", "W-1"}
    assert Pages.after_delete(@d, "widget", %{"fact" => fact("W-1", %{})}) == {:list, "widget"}
  end

  test "a form to add a fact under its parent" do
    route = {:new, "part", {"of_widget", "W-1"}}
    assert Pages.route("/k/part/new/of_widget/W-1") == route
    %{back: "/k/widget/W-1", blocks: [%{"props" => form}]} = render(route, @d, [])
    assert form["title"] == "Create part in W-1"

    assert Pages.submit_call(form["submit_to"]) ==
             {:ok, :create_under, %{kind: "part", relation: "of_widget", parent: "W-1"}}

    assert form["cancel_to"] == "/k/widget/W-1"
  end

  test "a client that knows only the parent's key: _parent becomes the kind's parent relation" do
    route = Pages.route("/k/part/new/_parent/W-1")
    assert Pages.resolve(route, @d) == {:new, "part", {"of_widget", "W-1"}}

    assert Pages.resolve(Pages.route("/k/tag/new/_parent/P-1"), @d) ==
             {:new, "tag", {"on_part", "P-1"}}

    # A top kind belongs to no parent.
    assert Pages.resolve(Pages.route("/k/widget/new/_parent/W-1"), @d) == :unknown
    assert Pages.resolve({:list, "part"}, @d) == {:list, "part"}
  end

  test "a client that knows only a key: _ becomes the kind with that id prefix" do
    prefix = fn kind -> Pages.Kinds.kind_view(@d, kind).id.prefix end
    part = prefix.("part") <> "07"
    assert Pages.resolve(Pages.route("/k/_/#{part}"), @d) == {:item, "part", part}
    assert Pages.resolve(Pages.route("/k/_/#{part}/edit"), @d) == {:edit, "part", part}
    assert Pages.resolve(Pages.route("/k/_/#{part}/delete"), @d) == {:delete, "part", part}
    # A key no prefix claims: the one kind without a prefix.
    assert Pages.resolve(Pages.route("/k/_/ada"), @d) == {:item, "member", "ada"}
  end

  test "the kinds page: per kind what a create asks, its id, its parent and its fields" do
    assert Pages.route("/_kinds") == :kinds
    assert Pages.path(:kinds) == "/_kinds"
    %{title: "Kinds", blocks: blocks} = render(:kinds, @d, [])
    items = for %{"type" => "item", "props" => props} <- blocks, do: props

    kinds =
      for item <- items,
          do: Enum.find_value(item["fields"], &(&1["label"] == "Kind" && &1["value"]))

    assert kinds == @d.kinds |> Map.keys() |> Enum.sort()

    part = Enum.find(items, &(&1["title"] =~ "(part)"))
    fields = Map.new(part["fields"], &{&1["label"], &1["value"]})
    assert fields["Belongs under"] == "widget"
    assert fields["Has under it"] == "tag"
    assert fields["Id"] =~ "P-"
    assert fields["Fields"] =~ "title: text; required"
    # A field the model describes: its description after its type.
    assert fields["Fields"] =~ "notes: text of several lines; asked on create — Free text"
    refute fields["Fields"] =~ "title: text; required; asked on create —"
    assert fields["Fields"] =~ "of_widget: the key of a widget; a change moves it there"

    widget = Enum.find(items, &(&1["title"] =~ "(widget)"))

    assert Enum.find_value(widget["fields"], &(&1["label"] == "Belongs under" && &1["value"])) ==
             "nothing; a top kind"
  end

  test "every action is Create, Update or Delete: the same words and keys everywhere" do
    widget = Pages.Kinds.kind_view(@d, "widget")
    assert Pages.operation(:create, widget) == {"Create widget", "c"}
    assert Pages.operation(:update, widget) == {"Update widget", "u"}
    assert Pages.operation(:delete, widget) == {"Delete widget", "d"}
    assert Pages.operation(:update, nil) == {"Update", "u"}

    part = Map.put(fact("P-1", %{"title" => "Wheel"}), "links", %{"of_widget" => ["W-1"]})
    labels = fn actions -> Enum.map(actions, &{&1["key"], &1["label"]}) end

    %{blocks: [%{"props" => list}]} = render({:list, "widget"}, @d, [%{"facts" => []}])
    assert labels.(list["actions"]) == [{"c", "Create widget"}]
    assert list["empty"] == "No widgets yet."

    answers = [%{"fact" => part}, %{"facts" => []}]
    %{blocks: [%{"props" => item} | _]} = render({:item, "part", "P-1"}, @d, answers)

    # No flow covers a part: no next step on the fact; everything is raw, in its actions.
    assert item["actions"] == []

    assert labels.(more({:item, "part", "P-1"}, @d, answers)) ==
             [{"u", "Update part"}, {"d", "Delete part"}, {"c", "Create tag"}]

    %{title: "Create part in W-1", blocks: [%{"props" => create}]} =
      render({:new, "part", {"of_widget", "W-1"}}, @d, [])

    assert {create["title"], create["submit_label"]} == {"Create part in W-1", "Create"}

    %{title: "Update P-1", blocks: [%{"props" => update}]} =
      render({:edit, "part", "P-1"}, @d, [%{"fact" => part}, %{"facts" => []}])

    assert {update["title"], update["submit_label"]} == {"Update P-1", "Update"}

    %{title: "Delete P-1", blocks: [%{"props" => delete}]} =
      render({:delete, "part", "P-1"}, @d, [%{"fact" => part, "incoming" => %{}}])

    assert {delete["title"], delete["confirm_label"]} == {"Delete part P-1?", "Delete"}

    # What an agent's tools are called comes from the same place.
    %{blocks: kinds} = render(:kinds, @d, [])
    %{"props" => kind} = Enum.find(kinds, &(&1["props"]["title"] =~ "(part)"))

    assert Enum.map(kind["actions"], &{&1["key"], &1["label"], &1["to"]}) == [
             {"c", "Create part", "/k/part/new"},
             {"u", "Update part", "/k/_/<key>/edit"},
             {"d", "Delete part", "/k/_/<key>/delete"}
           ]

    # A page with a second related list creates there with the next free key.
    two = shop(Two)
    answers = [%{"fact" => fact("W-1", %{"title" => "One"})}, %{"facts" => []}, %{"facts" => []}]
    %{blocks: [_, _, _, %{"props" => second}]} = render({:item, "widget", "W-1"}, two, answers)

    assert [{"c", "Create part"}, {"s", "Create spare"}] =
             Enum.filter(labels.(more({:item, "widget", "W-1"}, two, answers)), fn {_, label} ->
               label =~ "Create"
             end)

    assert second["empty"] == "No spares yet."
  end

  # Widgets roll up their parts, parts their tags; a widget's shade is shown as "Look".
  @rolled AtlasControl.Model.catalog(Shop.Rolled)

  test "a list shows how far each fact is, as Facts works it out, in place of its own field" do
    answer = %{
      "facts" => [
        Map.put(fact("W-1", %{"title" => "One", "shade" => "dark"}), "progress", %{
          "value" => "fine",
          "label" => "Fine",
          "count" => 2,
          "of" => 3
        }),
        Map.put(
          fact("W-2", %{"title" => "Two", "shade" => "dark"}),
          "progress",
          %{
            "done" => true,
            "label" => "Done",
            "count" => 3,
            "of" => 3
          }
        ),
        Map.put(fact("W-3", %{"title" => "Three", "shade" => "dark"}), "progress", %{
          "value" => "dark",
          "label" => "Dark"
        }),
        fact("W-4", %{"title" => "Four", "shade" => "light"})
      ]
    }

    %{blocks: [%{"props" => list}]} = render({:list, "widget"}, @rolled, [answer])

    assert Enum.map(list["rows"], & &1["detail"]) ==
             ["Fine · 2/3", "Done · 3/3", "Dark", nil]

    # A kind without a rule shows its fields as before.
    %{blocks: [%{"props" => list}]} = render({:list, "widget"}, @d, [answer])
    assert hd(list["rows"])["detail"] == "Dark"
  end

  test "a field shows under the description's label for it, on the page and in its form" do
    answer = %{"fact" => fact("W-1", %{"title" => "One", "shade" => "dark"}), "incoming" => %{}}

    %{blocks: [%{"props" => item} | _]} =
      render({:item, "widget", "W-1"}, @rolled, [answer, %{"facts" => []}])

    assert %{"label" => "Look", "value" => "Dark"} in item["fields"]

    %{blocks: [%{"props" => form}]} = render({:edit, "widget", "W-1"}, @rolled, [answer])
    assert "Look" in Enum.map(form["inputs"], & &1["label"])
  end

  describe "completion: done only when the fact itself is completed" do
    @completing AtlasControl.Model.catalog(Shop.Completing)

    test "the page says how far it is and why it is done, with the fact that did it" do
      origin = %{"since" => "2026-11-03T14:10:00Z", "by" => "ada", "cause" => "tested"}

      answer = %{
        "fact" => %{
          "key" => "W-1",
          "values" => %{"title" => "One"},
          "links" => %{"checked_by" => ["ada"]},
          "origins" => %{"checked_by" => origin},
          "progress" => %{"done" => true, "label" => "Done", "count" => 2, "of" => 2},
          "completion" => %{"done" => true, "by" => "checked_by", "keys" => ["ada"]},
          "version" => "v1"
        },
        "incoming" => %{}
      }

      %{blocks: [%{"props" => item} | _]} =
        render({:item, "widget", "W-1"}, @completing, [answer, %{"facts" => []}])

      assert %{"value" => "Done · 2/2 · checked by ada", "origin" => ^origin} =
               Enum.find(item["fields"], &(&1["label"] == "Progress"))

      part = %{
        "fact" => %{
          "key" => "P-1",
          "values" => %{"title" => "Wheel"},
          "links" => %{"of_widget" => ["W-1"]},
          "progress" => %{"done" => true, "label" => "Done"},
          "completion" => %{
            "done" => true,
            "over" => "on_part",
            "key" => "T-ok-1",
            "value" => "#ok/1"
          },
          "version" => "v1"
        },
        "incoming" => %{}
      }

      %{blocks: [%{"props" => item} | _]} =
        render({:item, "part", "P-1"}, @completing, [part, %{"facts" => []}])

      assert %{"value" => "Done · T-ok-1 #ok/1"} =
               Enum.find(item["fields"], &(&1["label"] == "Progress"))
    end

    test "showing something else while another fact holds: the page says why" do
      answer = %{
        "fact" => %{
          "key" => "P-1",
          "values" => %{"title" => "Wheel"},
          "links" => %{"of_widget" => ["W-1"]},
          "progress" => %{
            "value" => "fine",
            "label" => "Fine",
            "while" => %{
              "over" => "on_part",
              "key" => "T-a-1",
              "field" => "name",
              "value" => "open"
            }
          },
          "version" => "v1"
        },
        "incoming" => %{}
      }

      %{blocks: [%{"props" => item} | _]} =
        render({:item, "part", "P-1"}, @completing, [answer, %{"facts" => []}])

      assert %{"value" => "Fine · T-a-1 open"} =
               Enum.find(item["fields"], &(&1["label"] == "Progress"))
    end

    test "not done, without children: its own field says it; no Progress line" do
      answer = %{
        "fact" => %{
          "key" => "W-1",
          "values" => %{"title" => "One", "shade" => "dark"},
          "links" => %{},
          "progress" => %{"value" => "dark", "label" => "Dark"},
          "version" => "v1"
        },
        "incoming" => %{}
      }

      %{blocks: [%{"props" => item} | _]} =
        render({:item, "widget", "W-1"}, @completing, [answer, %{"facts" => []}])

      refute Enum.find(item["fields"], &(&1["label"] == "Progress"))
    end
  end

  test "a create form asks only what the kind's create rule asks; no id" do
    %{blocks: [%{"type" => "form", "props" => form}]} = render({:new, "widget"}, @d, [])
    assert Enum.map(form["inputs"], & &1["name"]) == ["title", "notes"]
    assert %{"required" => true} = hd(form["inputs"])
    # The description marks notes as text of several lines.
    assert Enum.map(form["inputs"], & &1["kind"]) == ["text", "multiline"]
    assert Pages.submit_call(form["submit_to"]) == {:ok, :create, %{kind: "widget"}}

    # Without a rule: every field a user may set, still no id.
    %{blocks: [%{"props" => plain}]} = render({:new, "part"}, @d, [])
    assert Enum.map(plain["inputs"], & &1["name"]) == ["title", "notes"]
  end

  test "a form shown again keeps what was typed and shows why it was refused" do
    page = render({:new, "widget"}, @d, [], %{values: %{"title" => "Mine"}, errors: ["no"]})
    %{blocks: [%{"props" => form}]} = page
    assert form["errors"] == ["no"]
    assert Enum.find(form["inputs"], &(&1["name"] == "title"))["value"] == "Mine"
  end

  test "a change form shows the id read-only and every field a user may set" do
    answer = %{"fact" => fact("W-01", %{"title" => "One", "ext_ref" => "X-9"})}
    %{blocks: [%{"props" => form}]} = render({:edit, "widget", "W-01"}, @d, [answer])
    inputs = Enum.map(form["inputs"], &{&1["name"], &1["kind"]})
    assert hd(inputs) == {"_key", "readonly"}
    assert Enum.map(inputs, &elem(&1, 0)) == ["_key", "title", "shade", "done", "notes"]

    assert %{
             "kind" => "choice",
             "choices" => [%{"value" => ""}, %{"value" => "light", "label" => "Light"}, _]
           } =
             Enum.find(form["inputs"], &(&1["name"] == "shade"))
  end

  test "a form's input carries its field's model description as its hint; none without one" do
    %{blocks: [%{"props" => create}]} = render({:new, "widget"}, @d, [])
    answer = %{"fact" => fact("W-01", %{"title" => "One"})}
    %{blocks: [%{"props" => edit}]} = render({:edit, "widget", "W-01"}, @d, [answer])

    for form <- [create, edit] do
      hints = Map.new(form["inputs"], &{&1["name"], &1["hint"]})
      assert hints["notes"] == "Free text"
      assert hints["title"] == nil
      refute Map.has_key?(Enum.find(form["inputs"], &(&1["name"] == "title")), "hint")
    end
  end

  test "a change form offers each parent relation: every fact of the parent's kind" do
    part = Map.put(fact("P-1", %{"title" => "Wheel"}), "links", %{"of_widget" => ["W-2"]})
    widgets = %{"facts" => [fact("W-2", %{"title" => "Two"}), fact("W-1", %{"title" => "One"})]}

    assert Pages.reads({:edit, "part", "P-1"}, @d) == [
             {"part", %{"key" => "P-1"}},
             {"widget", %{}}
           ]

    %{blocks: [%{"props" => form}]} =
      render({:edit, "part", "P-1"}, @d, [%{"fact" => part}, widgets])

    assert Enum.map(form["inputs"], & &1["name"]) == ["_key", "title", "notes", "of_widget"]

    # The current parent selected; a fact that has one keeps one, so no empty choice.
    assert %{
             "label" => "Of widget",
             "kind" => "choice",
             "value" => "W-2",
             "required" => true,
             "choices" => [
               %{"value" => "W-1", "label" => "W-1: One"},
               %{"value" => "W-2", "label" => "W-2: Two"}
             ]
           } = Enum.find(form["inputs"], &(&1["name"] == "of_widget"))

    # Without a parent: the empty choice first, and selected.
    loose = Map.put(part, "links", %{})

    %{blocks: [%{"props" => form}]} =
      render({:edit, "part", "P-1"}, @d, [%{"fact" => loose}, widgets])

    assert %{"value" => "", "required" => false, "choices" => [%{"value" => ""} | _]} =
             Enum.find(form["inputs"], &(&1["name"] == "of_widget"))

    assert Pages.Forms.parent_values(@d, "part", part) == %{"of_widget" => "W-2"}
  end

  test "text of several lines keeps its line breaks, on the page and in a change form" do
    notes = "## Why\n\nBecause.\n\n- one\n- two"
    answer = %{"fact" => fact("W-01", %{"title" => "One", "notes" => notes})}

    %{blocks: [%{"props" => item} | _]} = render({:item, "widget", "W-01"}, @d, [answer])
    assert Enum.find(item["fields"], &(&1["label"] == "Notes"))["value"] == notes

    %{blocks: [%{"props" => form}]} = render({:edit, "widget", "W-01"}, @d, [answer])

    assert %{"kind" => "multiline", "value" => ^notes} =
             Enum.find(form["inputs"], &(&1["name"] == "notes"))

    assert Pages.Forms.values_for(Pages.Kinds.kind_view(@d, "widget"), %{"notes" => notes}) == %{
             "notes" => notes
           }
  end

  test "fields with syntax remain in the item" do
    notes = "# Heading\n\n- one\n- two"
    answer = %{"fact" => fact("W-01", %{"title" => "One", "notes" => notes})}

    catalog = fn syntax ->
      update_in(@d, [:kinds, "widget", :fields], fn fields ->
        Enum.map(fields, fn field ->
          if field.name == "notes", do: Map.put(field, :syntax, syntax), else: field
        end)
      end)
    end

    for syntax <- ["markdown", nil, "future-syntax"] do
      %{blocks: blocks} = render({:item, "widget", "W-01"}, catalog.(syntax), [answer])
      item = Enum.find(blocks, &(&1["id"] == "item"))
      pair = Enum.find(item["props"]["fields"], &(&1["label"] == "Notes"))
      assert pair["value"] == notes
      assert pair["syntax"] == syntax
      if is_nil(syntax), do: refute(Map.has_key?(pair, "syntax"))
    end
  end

  test "a field only a connector fills shows on the page only when it has a value" do
    labels = fn values ->
      %{blocks: [%{"props" => item} | _]} =
        render({:item, "widget", "W-01"}, @d, [%{"fact" => fact("W-01", values)}])

      Enum.map(item["fields"], & &1["label"])
    end

    refute "Ext ref" in labels.(%{"title" => "One"})
    assert "Ext ref" in labels.(%{"title" => "One", "ext_ref" => "X-9"})
  end

  test "a primary a connector fills names the fact once filled; until then its id's source" do
    d = shop(Named)

    tags = %{
      "facts" => [
        fact("T-a-1", %{"name" => "#a/1"}),
        fact("T-b-2", %{"name" => "#b/2", "note" => "Two"})
      ]
    }

    %{blocks: [%{"props" => list}]} = render({:list, "tag"}, d, [tags])
    assert [%{"label" => "#a/1"}, %{"label" => "Two"}] = list["rows"]
  end

  test "a copy of an outside fact says when it was last read, and why a read failed" do
    last_read = fn copy ->
      answer = %{"fact" => fact("T-a-1", %{"name" => "#a/1", "note" => "x"}), "copy" => copy}
      %{blocks: [%{"props" => item} | _]} = render({:item, "tag", "T-a-1"}, @d, [answer])
      Enum.find_value(item["fields"], &(&1["label"] == "Last read" && &1["value"]))
    end

    refute last_read.(nil)

    assert last_read.(%{"source" => "Outside", "read_at" => "2026-11-03T14:05:09Z"}) ==
             "2026-11-03 14:05 UTC from Outside"

    assert last_read.(%{
             "source" => "Outside",
             "read_at" => "2026-11-03T14:05:09Z",
             "failed_at" => "2026-11-03T14:10:00Z",
             "failure" => "it answered 503"
           }) ==
             "2026-11-03 14:05 UTC from Outside; the read at 2026-11-03 14:10 UTC failed: " <>
               "it answered 503; it is tried again"

    assert last_read.(%{
             "source" => "Outside",
             "read_at" => nil,
             "failed_at" => "2026-11-03T14:10:00Z",
             "failure" => "it answered 404"
           }) =~ "never from Outside; the read at 2026-11-03 14:10 UTC failed"
  end

  test "the next free key, and the values of a new fact" do
    spec = Pages.Kinds.kind_view(@d, "widget")
    assert Pages.Forms.next_key(spec, []) == {"W-01", 1}
    assert Pages.Forms.next_key(spec, ["W-01", "W-07", "W-x", "Z-99"]) == {"W-08", 8}
    assert Pages.Forms.next_key(spec, ["W-01"], 4) == {"W-05", 5}

    # A ledger whose lower numbers are kept for facts added later starts at its first.
    ledger = Pages.Kinds.kind_view(shop(Logged), "log")

    assert Pages.Forms.next_key(ledger, []) == {"L-0024", 24}
    assert Pages.Forms.next_key(ledger, ["L-0003", "L-0023"]) == {"L-0024", 24}
    assert Pages.Forms.next_key(ledger, ["L-0003", "L-0030"]) == {"L-0031", 31}

    assert Pages.Forms.create_values(@d, "widget", %{
             "title" => "One",
             "notes" => "",
             "shade" => "dark"
           }) ==
             %{"title" => "One", "notes" => "", "shade" => "light", "done" => false}
  end

  test "deleting asks first, and is refused while facts still hang under it" do
    free = %{"fact" => fact("W-1", %{"title" => "One"}), "incoming" => %{"of_widget" => []}}
    %{blocks: [%{"props" => confirm}]} = render({:delete, "widget", "W-1"}, @d, [free])

    assert Pages.submit_call(confirm["confirm_to"]) ==
             {:ok, :delete, %{kind: "widget", key: "W-1"}}

    held = %{
      "fact" => fact("W-1", %{"title" => "One"}),
      "incoming" => %{"of_widget" => ["P-1", "P-2"]}
    }

    %{blocks: [%{"props" => refusal}]} = render({:delete, "widget", "W-1"}, @d, [held])
    refute Map.has_key?(refusal, "confirm_to")
    assert refusal["text"] =~ "still has 2 parts. Remove them first"

    one = %{"fact" => fact("W-1", %{"title" => "One"}), "incoming" => %{"of_widget" => ["P-1"]}}
    %{blocks: [%{"props" => refusal}]} = render({:delete, "widget", "W-1"}, @d, [one])
    assert refusal["text"] =~ "still has 1 part. Remove it first"
    assert refusal["text"] =~ "never deletes it along with its parent"
  end

  test "a kind whose id is made from a property: the key is made, never typed or changed" do
    assert Shop.key("tag", %{"name" => " #a.b/12 "}) == {:ok, "T-a_b-12"}
    assert Shop.key("tag", %{"name" => "a.b"}) == {:error, "name must look like #word/1"}
    assert Pages.Kinds.kind_view(@d, "tag").id.from == "name"
    assert Pages.Kinds.kind_view(@d, "widget").id.from == nil

    %{blocks: [%{"props" => form}]} = render({:new, "tag", {"on_part", "P-1"}}, @d, [])
    assert Enum.map(form["inputs"], &{&1["name"], &1["kind"]}) == [{"name", "text"}]

    stored = %{"fact" => %{"key" => "T-a-1", "values" => %{"name" => "#a/1"}, "version" => "v1"}}

    # Shown, never changed: the id and the property it is made from.
    %{blocks: [%{"props" => edit}]} = render({:edit, "tag", "T-a-1"}, @d, [stored])

    assert Enum.map(edit["inputs"], &{&1["name"], &1["kind"], &1["value"]}) == [
             {"_key", "readonly", "T-a-1"},
             {"name", "readonly", "#a/1"},
             {"on_part", "choice", ""}
           ]

    # Labelled by that property; no field a user may set, but it can move to another part.
    %{blocks: [%{"props" => item} | _]} = render({:item, "tag", "T-a-1"}, @d, [stored])
    assert item["title"] == "Tag T-a-1: #a/1"
    assert item["actions"] == []
    assert Enum.map(more({:item, "tag", "T-a-1"}, @d, [stored]), & &1["key"]) == ["u", "d"]

    # A kind with nothing to set and no parent has nothing to change.
    loose = shop(Loose)
    assert Enum.map(more({:item, "tag", "T-a-1"}, loose, [stored]), & &1["key"]) == ["d"]
  end

  test "a fact with a web address can be opened in a browser, on its page and on its row" do
    site = "https://example.org/tags/1"
    tag = fact("T-a-1", %{"name" => "#a/1", "site" => site})
    link = [%{"label" => "Open in browser", "key" => "o", "url" => site}]

    %{blocks: [%{"props" => item} | _]} =
      render({:item, "tag", "T-a-1"}, @d, [%{"fact" => tag}])

    assert item["links"] == link

    part = %{
      "fact" => fact("P-1", %{"title" => "Wheel"}),
      "incoming" => %{"on_part" => ["T-a-1"]}
    }

    page = render({:item, "part", "P-1"}, @d, [part, %{"facts" => [tag]}])
    [%{"props" => part_item}, %{"id" => "actions"}, %{"props" => tags}] = page.blocks
    refute Map.has_key?(part_item, "links")
    assert [%{"links" => ^link}] = tags["rows"]

    # Nothing to open without a value, nor anything but http and https.
    for values <- [%{"name" => "#a/1"}, %{"name" => "#a/1", "site" => "file:///etc/passwd"}] do
      %{blocks: [%{"props" => item} | _]} =
        render({:item, "tag", "T-a-1"}, @d, [%{"fact" => fact("T-a-1", values)}])

      refute Map.has_key?(item, "links")
    end
  end

  test "form text becomes the described types" do
    spec = Pages.Kinds.kind_view(@d, "widget")

    assert Pages.Forms.values_for(spec, %{
             "_key" => "W-1",
             "title" => "x",
             "done" => "true",
             "shade" => ""
           }) ==
             %{"title" => "x", "done" => true, "shade" => ""}
  end

  # A record a client writes (as the agent keeps its requests): kept off the start page,
  # newest first, made by no key; its entries name the fact they changed.
  @logged AtlasControl.Model.catalog(Shop.Logged)

  test "a kind kept off the start page: an action there opens its list, newest first" do
    assert Pages.Kinds.top_kinds(@logged) == ["widget"]
    %{blocks: [%{"props" => start}]} = render(:home, @logged, [%{"facts" => []}])

    assert [%{"key" => "c"}, %{"key" => "w", "label" => "What happened", "to" => "/k/log"}] =
             start["actions"]

    logs = %{
      "facts" => [fact("L-01", %{"title" => "First"}), fact("L-02", %{"title" => "Second"})]
    }

    %{back: "/", blocks: [%{"props" => list}]} = render({:list, "log"}, @logged, [logs])
    assert Enum.map(list["rows"], & &1["id"]) == ["L-02", "L-01"]
    assert list["actions"] == []
    refute list["empty"] =~ "Press"
  end

  # Helpers, kept off the start page and one key away from it; each row counts the widgets
  # and logs that point at it.
  @counted AtlasControl.Model.catalog(Shop.Counted)

  test "a kind whose rows count what points at it: one plain read per kind it comes from" do
    plain = %{"linked" => %{}, "plain" => true}

    assert Pages.reads({:list, "helper"}, @counted) == [
             {"helper", %{}},
             {"widget", plain},
             {"log", plain}
           ]

    assert Pages.reads({:list, "log"}, @counted) == [{"log", %{}}]

    %{blocks: [%{"props" => start}]} = render(:home, @counted, [%{"facts" => []}])
    # The ways to other lists are the page's actions, not the list's.
    assert %{
             "key" => "g",
             "label" => "Helpers",
             "to" => "/k/helper",
             "page" => true,
             "help" => "Open the list of helpers"
           } in start[
             "actions"
           ]

    helpers = %{"facts" => [fact("ada", %{"name" => "Ada"}), fact("bob", %{"name" => "Bob"})]}

    helped = fn key, by ->
      Map.put(fact(key, %{"title" => key}), "links", %{"helped_by" => by})
    end

    widgets = %{"facts" => [helped.("W-1", ["ada"]), helped.("W-2", ["ada"]), helped.("W-3", [])]}
    logs = %{"facts" => [helped.("L-01", ["ada"])]}

    %{blocks: [%{"props" => list}]} =
      render({:list, "helper"}, @counted, [helpers, widgets, logs])

    assert [%{"id" => "ada", "detail" => "3 helped"}, %{"id" => "bob", "detail" => "0 helped"}] =
             list["rows"]

    # A count whose read failed is left out, never shown as 0.
    %{blocks: [%{"props" => list}]} =
      render({:list, "helper"}, @counted, [helpers, widgets, %{"error" => "busy"}])

    assert [ada, _] = list["rows"]
    refute Map.has_key?(ada, "detail")

    # Every read of the list stands for its rows: which facts it counts matters.
    assert Pages.read_roles({:list, "helper"}, @counted) == [:rows, :rows, :rows]
  end

  # Tasks are made and deleted with something else, changed by hand only; each has an
  # optional time it is due, and is late (Facts says) once that has passed.
  @due AtlasControl.Model.catalog(Shop.Due)

  test "a kind changed by hand only, with a time it is due: shown, marked late, typed" do
    spec = Pages.Kinds.kind_view(@due, "task")

    task =
      fact("T-1", %{"title" => "Wrap", "todo" => "Wrap it", "due" => "2026-11-04T11:00:00Z"})
      |> Map.put("late", true)

    answers =
      [
        %{"fact" => task}
        | for(_ <- tl(Pages.reads({:item, "task", "T-1"}, @due)), do: %{"facts" => []})
      ]

    %{blocks: [%{"props" => item} | _]} = render({:item, "task", "T-1"}, @due, answers)
    assert Enum.map(more({:item, "task", "T-1"}, @due, answers), & &1["key"]) == ["u"]
    assert %{"label" => "Due", "value" => "2026-11-04 11:00 UTC · overdue"} in item["fields"]

    # Not late (Facts left it out): the time alone.
    answers = [%{"fact" => Map.delete(task, "late")} | tl(answers)]
    %{blocks: [%{"props" => item} | _]} = render({:item, "task", "T-1"}, @due, answers)
    assert %{"label" => "Due", "value" => "2026-11-04 11:00 UTC"} in item["fields"]

    # A list says that it is late, first, and when it was due; nothing to make one with.
    %{blocks: [%{"props" => list}]} =
      render({:list, "task"}, @due, [%{"facts" => [task]}])

    assert [%{"detail" => "Overdue · due 2026-11-04 11:00"}] = list["rows"]
    assert list["actions"] == []

    # A form's time is UTC, with or without the T and seconds; an offset is turned to UTC.
    assert Pages.Forms.values_for(spec, %{"due" => "2026-11-04 17:00"}) == %{
             "due" => "2026-11-04T17:00:00Z"
           }

    assert Pages.Forms.values_for(spec, %{"due" => "2026-11-04T18:00:00+01:00"}) == %{
             "due" => "2026-11-04T17:00:00Z"
           }

    assert Pages.Forms.values_for(spec, %{"due" => "tomorrow"}) == %{"due" => "tomorrow"}
    assert Pages.Forms.values_for(spec, %{"due" => ""}) == %{"due" => ""}
  end

  test "a fact Facts says is to be reviewed: the page says why, a list says it first" do
    task =
      fact("T-1", %{"title" => "Wrap", "todo" => "Wrap it"})
      |> Map.put("review", %{
        "label" => "Review: its pattern was replaced",
        "through" => "cut_from",
        "key" => "P-2",
        "field" => "status",
        "value" => "replaced"
      })

    answers =
      [
        %{"fact" => task}
        | for(_ <- tl(Pages.reads({:item, "task", "T-1"}, @due)), do: %{"facts" => []})
      ]

    %{blocks: [%{"props" => item} | _]} = render({:item, "task", "T-1"}, @due, answers)

    assert %{"label" => "Review: its pattern was replaced", "value" => "P-2 replaced"} in item[
             "fields"
           ]

    %{blocks: [%{"props" => list}]} = render({:list, "task"}, @due, [%{"facts" => [task]}])
    assert [%{"detail" => "Review: its pattern was replaced · P-2"}] = list["rows"]

    # Nothing to review (Facts left it out): nothing said.
    answers = [%{"fact" => Map.delete(task, "review")} | tl(answers)]
    %{blocks: [%{"props" => item} | _]} = render({:item, "task", "T-1"}, @due, answers)
    refute Enum.any?(item["fields"], &(&1["label"] =~ "Review"))
  end

  # A widget's card is held by a member (as an Assignment is): Forward to another member
  # with a message and its due time, and Back to whom sent it with a reason (`Pages.Assign`).
  @handed AtlasControl.Model.catalog(Shop.Handed)

  defp card(links, origins),
    do: fact("C-W-1", %{"of" => "W-1"}) |> Map.put("links", links) |> Map.put("origins", origins)

  defp handed(card, route \\ {:item, "widget", "W-1"}) do
    widget = fact("W-1", %{"title" => "One"}) |> Map.put("links", %{"card" => ["C-W-1"]})
    members = [fact("ada", %{"name" => "Ada"}), fact("bob", %{"name" => "Bob"})]

    for read <- Pages.reads(route, @handed) do
      case read do
        {"widget", _} -> %{"fact" => widget}
        {"card", _} -> %{"fact" => card}
        {"member", %{}} -> %{"facts" => members}
        _ -> %{"facts" => []}
      end
    end
  end

  # Every action a page offers, next steps and others, by label.
  defp offered(page) do
    for block <- page.blocks,
        action <- (block["props"] || %{})["actions"] || (block["props"] || %{})["answers"] || [],
        do: action["label"]
  end

  defp as(by), do: %{by: by, by_kind: "member"}

  test "its holder forwards it or sends it back to whom sent it; anyone else only forwards it" do
    sent = %{"position" => 5}

    by_bob =
      card(%{"held_by" => ["ada"], "sent_by" => ["bob"]}, %{"held_by" => sent, "sent_by" => sent})

    labels = offered(render({:item, "widget", "W-1"}, @handed, handed(by_bob), as("ada")))
    assert "Forward" in labels and "Back to bob" in labels

    labels = offered(render({:item, "widget", "W-1"}, @handed, handed(by_bob), as("bob")))
    assert "Forward" in labels
    refute Enum.any?(labels, &String.starts_with?(&1, "Back to"))

    # Moved since by someone who named no sender, or sent by its holder: nobody to go back to.
    stale =
      card(%{"held_by" => ["ada"], "sent_by" => ["bob"]}, %{
        "held_by" => %{"position" => 7},
        "sent_by" => sent
      })

    self =
      card(%{"held_by" => ["ada"], "sent_by" => ["ada"]}, %{"held_by" => sent, "sent_by" => sent})

    for card <- [stale, self] do
      labels = offered(render({:item, "widget", "W-1"}, @handed, handed(card), as("ada")))
      refute Enum.any?(labels, &String.starts_with?(&1, "Back to"))
    end
  end

  test "Forward and Back pass it on (`role` pass_on); the page's edits have no role" do
    sent = %{"position" => 5}

    by_bob =
      card(%{"held_by" => ["ada"], "sent_by" => ["bob"]}, %{"held_by" => sent, "sent_by" => sent})

    page = render({:item, "widget", "W-1"}, @handed, handed(by_bob), as("ada"))

    roles =
      for block <- page.blocks,
          action <-
            (block["props"] || %{})["actions"] || (block["props"] || %{})["answers"] || [],
          into: %{},
          do: {action["label"], action["role"]}

    assert roles["Forward"] == "pass_on"
    assert roles["Back to bob"] == "pass_on"
    assert roles |> Map.drop(["Forward", "Back to bob"]) |> Map.values() |> Enum.all?(&is_nil/1)
  end

  test "Forward goes to another member, with its due time and a message, in one change" do
    route = {:answer, "widget", "W-1", "_forward"}
    held = card(%{"held_by" => ["ada"]}, %{"held_by" => %{"position" => 5}})
    answers = handed(held, route)

    %{blocks: [%{"props" => form}]} = render(route, @handed, answers, as("ada"))
    assert Enum.map(form["inputs"], & &1["name"]) == ["to", "due", "message"]
    assert [%{"value" => "bob"}] = hd(form["inputs"])["choices"]

    assert {:ok, "card", content, "Forwarded to bob by ada: Over to you"} =
             Pages.Assign.change(
               @handed,
               route,
               answers,
               %{"to" => "bob", "message" => " Over to you "},
               as("ada")
             )

    assert content["key"] == "C-W-1"
    # Forward hands it over on purpose: who forwarded it is recorded as such too.
    assert content["links"] == %{
             "held_by" => ["bob"],
             "sent_by" => ["ada"],
             "forwarded_by" => ["ada"]
           }

    assert content["was"] == %{"held_by" => ["ada"]}

    assert {:error, _} = Pages.Assign.change(@handed, route, answers, %{"to" => "ada"}, as("ada"))
  end

  test "Back to its sender asks a reason, and a message for one that needs it" do
    route = {:answer, "widget", "W-1", "_back"}
    sent = %{"position" => 5}

    by_bob =
      card(%{"held_by" => ["ada"], "sent_by" => ["bob"]}, %{"held_by" => sent, "sent_by" => sent})

    answers = handed(by_bob, route)

    %{blocks: [%{"props" => form}]} = render(route, @handed, answers, as("ada"))
    reason = Enum.find(form["inputs"], &(&1["name"] == "reason"))
    # None of the options only while a single choice is open to an answer.
    assert Enum.map(reason["choices"], & &1["value"]) == ["unclear", "question"]

    change = &Pages.Assign.change(@handed, route, answers, &1, as("ada"))

    assert {:error, "Question needs a message."} = change.(%{"reason" => "question"})
    assert {:error, _} = change.(%{"reason" => "none", "message" => "Neither"})

    assert {:ok, "card", content, "Back to bob: Question — Which one?"} =
             change.(%{"reason" => "question", "message" => "Which one?"})

    # Back hands nothing over: it clears who forwarded it.
    assert content["links"] == %{
             "held_by" => ["bob"],
             "sent_by" => ["ada"],
             "forwarded_by" => []
           }

    assert {:ok, "card", _, "Back to bob: Unclear"} = change.(%{"reason" => "unclear"})

    # Only its holder sends it back.
    assert {:error, _} =
             Pages.Assign.change(@handed, route, answers, %{"reason" => "unclear"}, as("bob"))
  end

  test "a kind made by no key: its page has no actions, its entries no add" do
    answer = %{"fact" => fact("L-01", %{"title" => "First"})}
    entries = %{"facts" => [fact("E-01", %{"title" => "Made W-1", "about" => "W-1"})]}
    page = render({:item, "log", "L-01"}, @logged, [answer, entries])
    [item, entry_list] = for b <- page.blocks, do: b["props"]
    assert item["actions"] == []
    refute Map.has_key?(entry_list, "actions")
    assert [%{"id" => "E-01"}] = entry_list["rows"]
  end

  test "an item page lists the facts whose cause field names it" do
    # Every kind with a cause field (entries name what they changed; logs what they redo).
    assert Pages.reads({:item, "widget", "W-1"}, @logged) == [
             {"widget", %{"key" => "W-1"}},
             {"part", %{"linked" => %{"of_widget" => "W-1"}}},
             {"entry", %{}},
             {"log", %{}}
           ]

    answer = %{"fact" => fact("W-1", %{"title" => "One"})}

    entries = %{
      "facts" => [
        fact("E-01", %{"title" => "Made W-1", "about" => "W-1"}),
        fact("E-02", %{"title" => "Made W-2", "about" => "W-2"})
      ]
    }

    page =
      render({:item, "widget", "W-1"}, @logged, [
        answer,
        %{"facts" => []},
        entries,
        %{"facts" => []}
      ])

    assert %{"kind" => "section", "props" => %{"title" => "What happened here"}} =
             Enum.find(page.markup, &(&1["start"] == "cause:entry:about"))

    cause = Enum.find(page.blocks, &(&1["id"] == "cause:entry:about"))
    assert [%{"id" => "E-01", "to" => "/k/entry/E-01"}] = cause["props"]["rows"]

    # Nothing names it: no list.
    page =
      render({:item, "widget", "W-3"}, @logged, [
        answer,
        %{"facts" => []},
        entries,
        %{"facts" => []}
      ])

    refute Enum.any?(page.blocks, &String.starts_with?(&1["id"], "cause:"))
  end

  # A widget has a card, made and deleted with it (a made-up component, as the Assignment).
  @carded AtlasControl.Model.catalog(Shop.Carded)

  test "a fact's page shows its component's fields and associations as its own" do
    reads = Pages.reads({:item, "widget", "W-1"}, @carded)
    assert List.last(reads) == {"card", %{"key" => "C-W-1"}}

    widget = fact("W-1", %{"title" => "One"}) |> Map.put("links", %{"card" => ["C-W-1"]})

    card =
      fact("C-W-1", %{"of" => "W-1", "todo" => "Paint it"})
      |> Map.put("links", %{"held_by" => ["ada"]})
      |> Map.put("origins", %{
        "held_by" => %{"since" => "2026-11-03T10:00:00Z", "cause" => "hers"}
      })

    answers =
      for read <- reads do
        case read do
          {"widget", _} -> %{"fact" => widget}
          {"card", _} -> %{"fact" => card}
          _ -> %{"facts" => []}
        end
      end

    %{blocks: [item | references]} = render({:item, "widget", "W-1"}, @carded, answers)
    fields = Map.new(item["props"]["fields"], &{&1["label"], &1})

    assert fields["Todo"]["value"] == "Paint it"
    assert fields["Held by"]["value"] == "ada"
    assert fields["Held by"]["origin"]["cause"] == "hers"
    # Not the key it is made from, nor the link to it as a field; it opens from References.
    refute Map.has_key?(fields, "Of") or Map.has_key?(fields, "Card")
    assert Enum.any?(references, &(&1["id"] == "parent:card"))
    # What the component points at opens from the fact's page too.
    held = Enum.find(references, &(&1["id"] == "parent:held_by"))
    assert [%{"id" => "ada", "to" => "/k/member/ada"}] = held["props"]["rows"]

    # Without its component yet (before a migration), the fact's own fields only.
    answers = List.replace_at(answers, -1, %{"fact" => nil})
    %{blocks: [item | _]} = render({:item, "widget", "W-1"}, @carded, answers)
    refute Enum.any?(item["props"]["fields"], &(&1["label"] in ["Todo", "Held by"]))
  end

  test "the kinds page says which kinds are not made by hand" do
    by_layer = shop(ByLayer)
    %{blocks: blocks} = render(:kinds, by_layer, [])
    member = Enum.find(blocks, &(&1["id"] == "kind:member"))["props"]
    assert %{"label" => "By hand", "value" => "no"} in member["fields"]
    widget = Enum.find(blocks, &(&1["id"] == "kind:widget"))["props"]
    refute Enum.any?(widget["fields"], &(&1["label"] == "By hand"))
  end

  test "the kinds page says what a component is made with" do
    %{blocks: blocks} = render(:kinds, @carded, [])
    card = Enum.find(blocks, &(&1["id"] == "kind:card"))["props"]
    assert %{"label" => "Made with", "value" => "widget"} in card["fields"]
    widget = Enum.find(blocks, &(&1["id"] == "kind:widget"))["props"]
    refute Enum.any?(widget["fields"], &(&1["label"] == "Made with"))
  end

  test "a component is deleted with its fact, never alone" do
    widget = fact("W-1", %{"title" => "One"}) |> Map.put("links", %{"card" => ["C-W-1"]})
    answer = %{"fact" => widget, "incoming" => %{}}
    %{blocks: [confirm]} = render({:delete, "widget", "W-1"}, @carded, [answer])
    assert confirm["props"]["text"] =~ "will be deleted, with its Card C-W-1."

    card = %{"fact" => fact("C-W-1", %{"of" => "W-1"}), "incoming" => %{"card" => ["W-1"]}}
    # Its page goes back to its fact.
    others = List.duplicate(%{"facts" => []}, 9)
    assert %{back: "/k/_/W-1"} = render({:item, "card", "C-W-1"}, @carded, [card | others])

    %{blocks: [refused]} = render({:delete, "card", "C-W-1"}, @carded, [card])
    assert refused["props"]["text"] == "C-W-1 goes with W-1; delete that instead."
    refute refused["props"]["confirm_to"]
  end

  test "a component has its own page: its fields and links; back goes to its fact" do
    card =
      fact("C-W-1", %{"of" => "W-1", "todo" => "Paint it"})
      |> Map.put("links", %{"held_by" => ["ada"]})

    reads = Pages.reads({:item, "card", "C-W-1"}, @carded)

    answers =
      for read <- reads do
        case read do
          {"card", %{"key" => _}} -> %{"fact" => card, "incoming" => %{"card" => ["W-1"]}}
          _ -> %{"facts" => []}
        end
      end

    page = render({:item, "card", "C-W-1"}, @carded, answers)
    assert %{title: "Card C-W-1", back: "/k/_/W-1", blocks: [item | references]} = page
    assert item["props"]["title"] == "Card C-W-1: W-1"
    fields = Map.new(item["props"]["fields"], &{&1["label"], &1["value"]})
    assert %{"Of" => "W-1", "Todo" => "Paint it", "Held by" => "ada"} = fields

    assert [%{"props" => %{"rows" => [%{"id" => "ada", "to" => "/k/member/ada"}]}}] =
             Enum.filter(references, &(&1["id"] == "parent:held_by"))
  end

  test "each page offers the actions its kind allows" do
    widget = %{"fact" => fact("W-1", %{"title" => "One"}), "incoming" => %{}}
    answers = [widget, %{"facts" => []}]
    %{blocks: [%{"props" => item} | _]} = render({:item, "widget", "W-1"}, @d, answers)
    assert item["actions"] == []

    assert Enum.map(more({:item, "widget", "W-1"}, @d, answers), &{&1["key"], &1["label"]}) ==
             [{"u", "Update widget"}, {"d", "Delete widget"}, {"c", "Create part"}]

    # On its own page the buttons say only the verb; the labels (menus, tools) keep the kind.
    assert Enum.map(more({:item, "widget", "W-1"}, @d, answers), & &1["button"]) ==
             ["Update", "Delete", nil]

    %{title: create} = render({:new, "widget"}, @d, [])
    %{title: update} = render({:edit, "widget", "W-1"}, @d, [widget])
    assert {create, update} == {"Create widget", "Update W-1"}
  end

  test "an association a component holds is set on the component, from the fact's key" do
    assert Pages.resolve({:links, "widget", "W-1", "held_by"}, @carded) ==
             {:links, "card", "C-W-1", "held_by"}

    assert Pages.resolve({:links, "_", "W-1", "held_by"}, @carded) ==
             {:links, "card", "C-W-1", "held_by"}

    # The fact's own associations stay its own.
    assert Pages.resolve({:set, "widget", "W-1", "checked_by"}, @carded) ==
             {:set, "widget", "W-1", "checked_by"}
  end

  test "actions the description adds, only while a field has one of the values in when" do
    logged = @logged

    page = fn state ->
      answer = %{"fact" => fact("E-01", %{"title" => "One", "state" => state})}
      more({:item, "entry", "E-01"}, logged, [answer, %{"facts" => []}])
    end

    assert [%{"key" => "x", "label" => "Undo", "to" => "agent:undo"}] = page.("done")
    assert page.("dropped") == []
  end

  test "a cause field may name a fact of its own kind" do
    logged = @logged

    assert {"log", %{}} in Pages.reads({:item, "log", "L-01"}, logged)
    answer = %{"fact" => fact("L-01", %{"title" => "First"})}
    redo = %{"facts" => [fact("L-02", %{"title" => "Again", "redoes" => "L-01"})]}
    reads = Pages.reads({:item, "log", "L-01"}, logged)

    answers =
      for {kind, content} <- tl(reads),
          do: if(kind == "log" and content == %{}, do: redo, else: %{"facts" => []})

    page = render({:item, "log", "L-01"}, logged, [answer | answers])
    redone = Enum.find(page.blocks, &(&1["id"] == "cause:log:redoes"))
    assert [%{"id" => "L-02"}] = redone["props"]["rows"]
  end

  # An association from two kinds to two kinds, as an owner is (made-up kinds).
  @held AtlasControl.Model.catalog(Shop.Held)

  test "a relation from several kinds: one list per kind on the page it points at" do
    reads = Pages.reads({:item, "keeper", "K-1"}, @held)
    assert {"widget", %{"linked" => %{"held_by" => "K-1"}}} in reads
    assert {"part", %{"linked" => %{"held_by" => "K-1"}}} in reads

    answer = %{"fact" => fact("K-1", %{"title" => "Keeps"})}
    widgets = %{"facts" => [fact("W-1", %{"title" => "One"})]}

    answers =
      for {kind, _} <- tl(reads), do: if(kind == "widget", do: widgets, else: %{"facts" => []})

    page = render({:item, "keeper", "K-1"}, @held, [answer | answers])

    held = Enum.find(page.blocks, &(&1["id"] == "list:held_by:widget"))
    assert [%{"id" => "W-1"}] = held["props"]["rows"]
    # An empty list of an association does not show.
    refute Enum.find(page.blocks, &(&1["id"] == "list:held_by:part"))

    assert %{"props" => %{"title" => "Holdings: Widgets"}} =
             Enum.find(
               page.markup,
               &(&1["kind"] == "section" and &1["start"] == "list:held_by:widget")
             )
  end

  test "a relation to several kinds: the row opens the kind Facts says the key is" do
    answer = %{
      "fact" =>
        fact("W-1", %{"title" => "One"})
        |> Map.put("links", %{"held_by" => ["K-1"]})
        |> Map.put("link_kinds", %{"held_by" => %{"K-1" => "keeper"}})
    }

    reads = Pages.reads({:item, "widget", "W-1"}, @held)

    page =
      render({:item, "widget", "W-1"}, @held, [
        answer | for(_ <- tl(reads), do: %{"facts" => []})
      ])

    held = Enum.find(page.blocks, &(&1["id"] == "parent:held_by"))

    assert [
             %{"id" => "K-1", "label" => "Keeper", "kind" => "Keeper", "to" => "/k/keeper/K-1"} =
               row
           ] = held["props"]["rows"]

    refute Map.has_key?(row, "since")

    # The links page offers the facts of every kind it may point at.
    assert Pages.reads({:links, "widget", "W-1", "held_by"}, @held) == [
             {"widget", %{"key" => "W-1"}},
             {"tag", %{}},
             {"keeper", %{}}
           ]
  end

  test "parent rows use the resolved target and retain their link when it is unavailable" do
    source =
      fact("W-1", %{"title" => "One"})
      |> Map.put("links", %{"held_by" => ["K-1"]})
      |> Map.put("link_kinds", %{"held_by" => %{"K-1" => "keeper"}})

    route = {:item, "widget", "W-1"}
    rest = for _ <- tl(Pages.reads(route, @held)), do: %{"facts" => []}

    row = fn target ->
      answer = %{
        "fact" => source,
        "related" => [%{"kind" => "keeper", "key" => "K-1", "answer" => target}]
      }

      page = render(route, @held, [answer | rest])

      page.blocks
      |> Enum.find(&(&1["id"] == "parent:held_by"))
      |> get_in(["props", "rows"])
      |> hd()
    end

    assert %{"label" => "Kay", "kind" => "Keeper", "to" => "/k/keeper/K-1"} =
             row.(%{"fact" => fact("K-1", %{"title" => "Kay"})})

    assert %{"label" => "Kay", "since" => "2026-11-20T08:00:00Z"} =
             row.(%{
               "fact" => fact("K-1", %{"title" => "Kay"}),
               "work_since" => "2026-11-20T08:00:00Z"
             })

    assert %{"label" => "Kay", "detail" => "work unavailable", "to" => "/k/keeper/K-1"} =
             row.(%{
               "fact" => fact("K-1", %{"title" => "Kay"}),
               "work_error" => "work unavailable"
             })

    assert %{"label" => "Keeper", "detail" => "not reachable", "to" => "/k/keeper/K-1"} =
             row.(%{"error" => "not reachable"})

    assert %{"label" => "Keeper", "detail" => "Not found", "to" => "/k/keeper/K-1"} =
             row.(%{"fact" => nil})
  end

  # A start page of what is assigned to the client (made-up kinds and words).
  @assigning AtlasControl.Model.catalog(Shop.Assigning)

  # The props of a page's blocks, by block id.
  defp by_id(page), do: Map.new(page.blocks, &{&1["id"], &1["props"]})

  # The Overview's counts, by label.
  defp counts(page), do: Map.new(by_id(page)["summary"]["fields"], &{&1["label"], &1["value"]})

  defp kept(key, title, since, cause, extra \\ %{}) do
    fact(key, Map.merge(%{"title" => title}, extra))
    |> Map.put("origins", %{"kept_by" => %{"since" => since, "cause" => cause}})
  end

  # What is assigned is a component (a card, as the Assignment): the start page shows the
  # fact it belongs to, with what is expected on the card and why.
  @carded_start AtlasControl.Model.catalog(Shop.CardedStart)
  test "scope filters browse, assigned and open work before counts" do
    scope = fn kind, fact -> kind == "widget" and fact["key"] == "W-1" end

    widgets = %{
      "facts" =>
        for(
          key <- ["W-1", "W-2"],
          do: fact(key, %{"title" => key}) |> Map.put("links", %{"card" => ["C-" <> key]})
        )
    }

    cards = %{
      "facts" =>
        for(
          key <- ["W-1", "W-2"],
          do:
            fact("C-" <> key, %{"of" => key, "todo" => "Paint"})
            |> Map.put("links", %{"held_by" => ["ada"]})
        )
    }

    browse = render({:list, "widget"}, @d, [widgets], %{scope: scope})
    assert Enum.map(by_id(browse)["list"]["rows"], & &1["id"]) == ["W-1"]

    for {route, model} <- [
          {{:assigned, "ada"}, @carded_start},
          {{:list, "card"}, AtlasControl.Model.catalog(Shop.Open)}
        ] do
      answers = running([cards, widgets], route, model, "open")
      page = render(route, model, answers, %{scope: scope})
      assert Enum.map(by_id(page)["list"]["rows"], & &1["id"]) == ["W-1"]

      if elem(route, 0) == :assigned do
        assert page.group_total == 1
        assert length(Pages.WorkScreens.assigned_facts(model, answers)) == 2
      else
        assert counts(page)["Open"] == "1"
        assert length(Pages.WorkScreens.open_facts(model, answers)) == 2
      end
    end
  end

  test "assigned components select only their owners from full owner lists" do
    assert Pages.reads({:assigned, "ada"}, @carded_start) == [
             {"card", %{"linked" => %{"held_by" => "ada"}, "presentation" => true}},
             {"widget", %{}}
           ]

    held = fn key, of, since, cause ->
      fact(key, %{"of" => of, "todo" => "Paint it"})
      |> Map.put("origins", %{"held_by" => %{"since" => since, "cause" => cause}})
    end

    cards = %{
      "facts" => [
        held.("C-W-1", "W-1", "2026-11-03T10:00:00Z", "hers"),
        held.("C-W-2", "W-2", "2026-11-03T12:00:00Z", "done one")
      ]
    }

    widgets = %{
      "facts" => [
        fact("W-1", %{"title" => "One"}) |> Map.put("links", %{"card" => ["C-W-1"]}),
        fact("W-2", %{"title" => "Two"})
        |> Map.put("links", %{"card" => ["C-W-2"]})
        |> Map.put("completion", %{"done" => true}),
        fact("W-3", %{"title" => "Not held"}) |> Map.put("links", %{"card" => ["C-W-3"]})
      ]
    }

    page = render_run({:assigned, "ada"}, @carded_start, "open", [cards, widgets])
    list = by_id(page)["list"]

    # The fact, its key, not its card; a completed one is not there; what is to be done (the
    # short name of the state its card's flow is in).
    assert [
             %{"id" => "W-1", "label" => "One", "to" => "/k/widget/W-1", "detail" => "open"}
           ] = list["rows"]

    assert page.group_total == 1

    selected_widgets = %{"facts" => Enum.take(widgets["facts"], 2)}

    assert render_run({:assigned, "ada"}, @carded_start, "open", [cards, widgets]) ==
             render_run({:assigned, "ada"}, @carded_start, "open", [cards, selected_widgets])

    assert Pages.WorkScreens.assigned_facts(@carded_start, [%{"facts" => []}, widgets]) == []

    assert render_run({:assigned, "ada"}, @carded_start, "open", [
             %{"facts" => []},
             widgets
           ]).group_total == 0
  end

  test "a row this session answered stays, pending, until Flow settles; then it leaves" do
    # This session answered on W-2; Flow already ended its run, but has not settled past the
    # write: the card still says what it said, and its presentation has nothing to do.
    ended = %{"actionable" => false, "manual" => false, "expected" => nil}

    cards = %{
      "facts" => [
        fact("C-W-1", %{"of" => "W-1", "todo" => "Paint it"})
        |> Map.put("presentation", %{ended | "actionable" => true, "expected" => "Paint it"}),
        fact("C-W-2", %{"of" => "W-2", "todo" => "Paint it"}) |> Map.put("presentation", ended)
      ]
    }

    widgets = %{
      "facts" =>
        for(
          {key, title} <- [{"W-1", "One"}, {"W-2", "Two"}],
          do: fact(key, %{"title" => title}) |> Map.put("links", %{"card" => ["C-" <> key]})
        )
    }

    route = {:assigned, "ada"}
    answers = [cards, widgets]
    marks = AtlasControl.Freshness.Marks.mark(%{}, 7, [%{"key" => "W-2"}])

    # Marked: the row stays where it was, and the page flags it pending.
    page = render_run(route, @carded_start, "open", answers, %{marked: Map.keys(marks)})
    blocks = AtlasControl.Freshness.RowKey.put(page.blocks)

    {blocks, flagged} = AtlasControl.Freshness.Marks.overlay(blocks, %{}, marks)
    rows = by_id(%{blocks: blocks})["list"]["rows"]

    assert Enum.map(rows, & &1["key"]) == ["W-1", "W-2"]
    assert Enum.find(rows, &(&1["key"] == "W-2"))["pending"] == true
    assert flagged == ["W-2"]
    assert page.group_total == 2
    # The pending row counts.
    assert length(rows) == 2

    # Flow settled past the write: the mark goes, and so does the row.
    marks = AtlasControl.Freshness.Marks.settled(marks, 7)
    page = render_run(route, @carded_start, "open", answers, %{marked: Map.keys(marks)})
    rows = by_id(%{blocks: AtlasControl.Freshness.RowKey.put(page.blocks)})["list"]["rows"]
    assert Enum.map(rows, & &1["key"]) == ["W-1"]
    refute Enum.any?(rows, &Map.has_key?(&1, "pending"))
    assert page.group_total == 1
  end

  test "what is assigned shows the work its presentation has open, and an owner set by hand" do
    # Each card says Paint it still; Facts presents the work on it: open on W-1, ended on
    # W-2 (its run completed; what is written there is stale), and on W-3 ended too, but
    # someone handed it to ada by hand.
    card = fn key, of, shown ->
      fact(key, %{"of" => of, "todo" => "Paint it"})
      |> Map.put("origins", %{"held_by" => %{"since" => "2026-11-03T10:00:00Z"}})
      |> Map.put("presentation", shown)
    end

    open = %{"actionable" => true, "manual" => false, "expected" => "Paint it", "flow" => "f"}
    ended = %{"actionable" => false, "manual" => false, "expected" => nil, "flow" => "f"}

    cards = %{
      "facts" => [
        card.("C-W-1", "W-1", open),
        card.("C-W-2", "W-2", ended),
        card.("C-W-3", "W-3", %{ended | "manual" => true})
      ]
    }

    widgets = %{
      "facts" =>
        for(
          {key, title} <- [{"W-1", "One"}, {"W-2", "Two"}, {"W-3", "Three"}],
          do: fact(key, %{"title" => title}) |> Map.put("links", %{"card" => ["C-" <> key]})
        )
    }

    page = render_run({:assigned, "ada"}, @carded_start, "open", [cards, widgets])
    list = by_id(page)["list"]

    assert Enum.map(list["rows"], & &1["to"]) |> Enum.sort() == ["/k/widget/W-1", "/k/widget/W-3"]

    # The flow it is in, while its presentation expects something: none on work whose run ended.
    rows = Map.new(list["rows"], &{&1["to"], &1["detail"]})
    assert rows["/k/widget/W-1"] == "F"
    assert rows["/k/widget/W-3"] == ""
    # The owner set by hand keeps it on the page.
    assert rows["/k/widget/W-3"] != nil
  end

  test "each row says where its work stands for the viewer, with one meaning on every list" do
    card = fn key, shown ->
      fact(key, %{"of" => String.replace_prefix(key, "C-", "")})
      |> Map.put("links", %{"held_by" => shown["owner"] || []})
      |> Map.put("origins", %{"held_by" => %{"since" => "2026-11-01T09:00:00Z"}})
      |> Map.put("presentation", shown)
    end

    # W-1 waits on ada; W-2 is bob's in a flow cy supervises: under way; W-3's run ended.
    cards = %{
      "facts" => [
        card.("C-W-1", %{
          "actionable" => true,
          "status" => "active",
          "owner" => ["ada"],
          "since" => "2026-11-20T08:00:00Z"
        }),
        card.("C-W-2", %{
          "actionable" => true,
          "status" => "active",
          "owner" => ["bob"],
          "supervisor" => ["cy"],
          "since" => "2026-11-24T10:30:00Z"
        }),
        card.("C-W-3", %{
          "actionable" => false,
          "status" => "completed",
          "since" => "2026-11-25T16:00:00Z"
        })
      ]
    }

    # W-1 already counts as completed, but its run still waits on ada: that wins.
    widgets = %{
      "facts" =>
        for(
          {key, title} <- [{"W-1", "One"}, {"W-2", "Two"}, {"W-3", "Three"}],
          do: fact(key, %{"title" => title}) |> Map.put("links", %{"card" => ["C-" <> key]})
        )
        |> List.update_at(0, &Map.put(&1, "completion", %{"done" => true}))
    }

    # The widgets' list reads their cards, with how Facts presents the work on each, as a
    # lookup: the rows stay the widgets.
    assert List.last(Pages.reads({:list, "widget"}, @carded_start)) ==
             {"card", %{"linked" => %{}, "plain" => true, "presentation" => true}}

    assert List.last(Pages.read_roles({:list, "widget"}, @carded_start)) == :lookup

    page = render({:list, "widget"}, @carded_start, [widgets, cards], %{by: "ada"})
    [list] = for %{"type" => "list", "props" => props} <- page.blocks, do: props

    assert for(row <- list["rows"], do: {row["id"], row["tone"], row["since"]}) == [
             {"W-1", "attention", "2026-11-20T08:00:00Z"},
             {"W-2", "active", "2026-11-24T10:30:00Z"},
             {"W-3", "done", "2026-11-25T16:00:00Z"}
           ]

    # Whose the next step is decides: for bob, W-2 needs him and W-1 waits on someone else
    # in a flow nobody supervises.
    page = render({:list, "widget"}, @carded_start, [widgets, cards], %{by: "bob"})
    [list] = for %{"type" => "list", "props" => props} <- page.blocks, do: props
    assert Enum.map(list["rows"], & &1["tone"]) == ["waiting", "attention", "done"]

    # What is assigned (Facts answers ada's cards; it leaves completed facts out) says the
    # same of the same work; with no run to date it, since it was assigned.
    [first | _] = cards["facts"]
    undated = %{first | "presentation" => Map.delete(first["presentation"], "since")}
    open = %{"facts" => Enum.map(widgets["facts"], &Map.delete(&1, "completion"))}
    page = render({:assigned, "ada"}, @carded_start, [%{"facts" => [undated]}, open])

    assert [%{"id" => "W-1", "tone" => "attention", "since" => "2026-11-01T09:00:00Z"}] =
             by_id(page)["list"]["rows"]
  end

  # Open work: the list of the cards is what is held, for everyone; a card is due by a time.
  @open AtlasControl.Model.catalog(Shop.Open)

  test "what is assigned is calm: groups and a calm list, no Overview, no technical details" do
    card = fn key, shown, values ->
      fact(key, Map.merge(%{"of" => String.replace_prefix(key, "C-", "")}, values))
      |> Map.put("links", %{"held_by" => ["ada"]})
      |> Map.put("presentation", Map.merge(%{"actionable" => true}, shown))
    end

    since = "2026-11-03T10:00:00.123456Z"

    cards = %{
      "facts" => [
        card.(
          "C-W-1",
          %{
            "expected" => "Paint it",
            "status" => "blocked",
            "flow" => "f",
            "run" => "R-7",
            "state" => "open",
            "owner" => ["ada", "bob"],
            "manual" => true,
            "handover" => %{"from" => ["cy"], "position" => 3},
            "deadline" => "2026-11-05T12:00:00Z"
          },
          %{"todo" => "Paint it"}
        )
        |> Map.put("origins", %{"held_by" => %{"since" => since, "cause" => "Flow f: → ada"}}),
        card.("C-W-2", %{"expected" => "Sand it", "status" => "active"}, %{
          "due" => "2020-01-02T12:00:00Z"
        })
        |> Map.put("late", true),
        card.("C-W-3", %{"status" => "active"}, %{})
      ]
    }

    widgets = %{
      "facts" =>
        for(
          {key, title} <- [{"W-1", "One"}, {"W-2", "Two"}, {"W-3", "Three"}],
          do: fact(key, %{"title" => title}) |> Map.put("links", %{"card" => ["C-" <> key]})
        )
    }

    # W-1 is to be reviewed: a blocker the reader sees first.
    widgets =
      update_in(widgets, ["facts", Access.at(0)], fn w1 ->
        Map.put(w1, "review", %{"label" => "Needs a look", "key" => "R-9"})
      end)

    page = render({:assigned, "ada"}, @open, [cards, widgets])
    blocks = by_id(page)

    # The groups, then the list; ids stable. No Overview: the tab and the groups count.
    # No technical details: those are `atlas get`'s.
    assert Enum.map(page.blocks, & &1["id"]) == ["groups", "list"]

    # Calm rows, deadlines first, soonest at the top (W-2's due date, then the deadline
    # Facts presents on W-1): each item's key; no since, cause or owner; what is to be done
    # (its state's short name), blocked, late.
    rows = blocks["list"]["rows"]
    assert Enum.map(rows, & &1["to"]) == ~w(/k/widget/W-2 /k/widget/W-1 /k/widget/W-3)
    assert Enum.map(rows, & &1["id"]) == ~w(W-2 W-1 W-3)
    [two, one, three] = Enum.map(rows, & &1["detail"])
    assert one == "Needs a look · open · blocked"
    assert two =~ ~r/^Late · due 2020-01-02 12:00$/
    assert three in [nil, ""]
    refute Enum.any?([one, two], &(&1 =~ ~r/since|cause|ada|C-W-|R-9/))
    assert page.markup == []
    # No details to fold: the page's only own keys go through its groups.
    assert Enum.map(page.console_actions, & &1.keys) == [["["], ["]"]]
  end

  test "a row is blocked as the link's presentation says, else as the fact's" do
    card = fn key, shown ->
      fact(key, %{"of" => String.replace_prefix(key, "C-", "")})
      |> Map.put("links", %{"held_by" => ["ada"]})
      |> Map.put("presentation", Map.merge(%{"actionable" => true}, shown))
    end

    widget = fn key, shown ->
      fact(key, %{"title" => key})
      |> Map.put("links", %{"card" => ["C-" <> key]})
      |> Map.put("presentation", shown)
    end

    cards = %{
      "facts" => [
        # Active on the card, blocked on the fact: the card's presentation decides.
        card.("C-W-1", %{"status" => "active"}),
        # Nothing on the card: the fact's says blocked.
        card.("C-W-2", %{})
      ]
    }

    widgets = %{
      "facts" => [
        widget.("W-1", %{"status" => "blocked"}) |> Map.put("late", true),
        widget.("W-2", %{"status" => "blocked"})
      ]
    }

    page = render({:assigned, "ada"}, @open, [cards, widgets])

    # W-1 is not blocked, W-2 is.
    assert Map.new(by_id(page)["list"]["rows"], &{&1["to"], &1["detail"]}) == %{
             "/k/widget/W-1" => "",
             "/k/widget/W-2" => "blocked"
           }
  end

  test "open work: the same rows for everyone, with who holds each; late first" do
    assert Pages.WorkScreens.open_work?(@open, "card")
    refute Pages.WorkScreens.open_work?(@open, "widget")
    refute Pages.WorkScreens.open_work?(@carded_start, "card")

    assert Pages.reads({:list, "card"}, @open) == [
             {"card", %{"presentation" => true}},
             {"widget", %{}}
           ]

    # The cards are the rows; the widgets only resolve whose card each is.
    assert Pages.read_roles({:list, "card"}, @open) == [:rows, :lookup]

    card = fn key, by, values, since ->
      fact(key, Map.merge(%{"of" => String.replace_prefix(key, "C-", "")}, values))
      |> Map.put("links", %{"held_by" => by})
      |> Map.put("origins", %{"held_by" => %{"since" => since, "cause" => "why"}})
    end

    cards = %{
      "facts" => [
        card.("C-W-1", ["ada"], %{"todo" => "Paint it"}, "2026-11-03T12:00:00Z"),
        card.(
          "C-W-2",
          ["bob"],
          %{"todo" => "Sand it", "due" => "2020-01-02T12:00:00Z"},
          "2026-11-03T10:00:00Z"
        )
        |> Map.put("late", true),
        # Nobody holds it and nothing is expected: not open work.
        card.("C-W-3", [], %{}, nil),
        card.("C-W-4", ["ada"], %{"todo" => "Paint it"}, "2026-11-03T13:00:00Z")
      ]
    }

    widget = fn key, title ->
      fact(key, %{"title" => title}) |> Map.put("links", %{"card" => ["C-" <> key]})
    end

    widgets = %{
      "facts" => [
        widget.("W-1", "One"),
        widget.("W-2", "Two"),
        widget.("W-3", "Three"),
        widget.("W-4", "Done") |> Map.put("completion", %{"done" => true})
      ]
    }

    %{title: "All held", back: "/"} =
      page = render_run({:list, "card"}, @open, "open", [cards, widgets])

    assert Enum.map(page.blocks, & &1["id"]) == ["summary", "list"]
    list = by_id(page)["list"]
    # The page's title says it: the list does not repeat it.
    assert list["title"] == nil

    # Late first; each with its key, who holds it, the flow it is in (never the sentence of
    # what is expected), and its time; calm: no since or cause.
    assert [
             %{"id" => "W-2", "to" => "/k/widget/W-2"} = late,
             %{"id" => "W-1", "to" => "/k/widget/W-1"} = one
           ] = list["rows"]

    assert late["detail"] == "bob · F · Late · due 2020-01-02 12:00"
    assert one["detail"] == "ada · F"

    # Everyone's: nobody unassigned, so no such count.
    assert counts(page) == %{"Open" => "2", "Late" => "1"}

    page =
      render_run({:list, "card"}, @open, "open", [%{"facts" => []}, %{"facts" => []}])

    assert Enum.map(page.blocks, & &1["id"]) == ["summary", "list"]
    assert counts(page) == %{"Open" => "0"}
    empty = by_id(page)["list"]
    assert empty["rows"] == [] and empty["empty"] == "Nothing is held."
  end

  test "open work is calm: an overview, who each is with, no technical details" do
    card = fn key, by, shown, values ->
      fact(key, Map.merge(%{"of" => String.replace_prefix(key, "C-", "")}, values))
      |> Map.put("links", %{"held_by" => by})
      |> Map.put("presentation", Map.merge(%{"actionable" => true}, shown))
    end

    since = "2026-11-03T12:00:00.123456Z"

    cards = %{
      "facts" => [
        card.("C-W-1", ["ada", "bob"], %{"expected" => "Paint it", "status" => "blocked"}, %{})
        |> Map.put("origins", %{"held_by" => %{"since" => since, "cause" => "Flow f: → ada"}}),
        card.("C-W-2", ["cy"], %{"expected" => "Sand it"}, %{"due" => "2020-01-02T12:00:00Z"})
        |> Map.put("late", true),
        # Nobody holds it, but something is expected of it: open, and unassigned.
        card.("C-W-3", [], %{"expected" => "Oil it"}, %{})
      ]
    }

    widgets = %{
      "facts" =>
        for(
          {key, title} <- [{"W-1", "One"}, {"W-2", "Two"}, {"W-3", "Three"}],
          do: fact(key, %{"title" => title}) |> Map.put("links", %{"card" => ["C-" <> key]})
        )
    }

    widgets =
      update_in(widgets, ["facts", Access.at(0)], fn w1 ->
        Map.put(w1, "review", %{"label" => "Needs a look", "key" => "R-9"})
      end)

    page = render({:list, "card"}, @open, [cards, widgets])
    blocks = by_id(page)

    # Overview, then the list (as before: its title, empty words, no actions); nothing else.
    assert Enum.map(page.blocks, & &1["id"]) == ["summary", "list"]
    assert blocks["summary"]["title"] == "Overview"
    assert counts(page) == %{"Open" => "3", "Late" => "1", "Blocked" => "1", "Unassigned" => "1"}
    assert page.title == "All held" and blocks["list"]["title"] == nil
    assert blocks["list"]["empty"] == "Nothing is held."
    assert blocks["list"]["actions"] in [nil, []]

    # Calm rows, late first: the key; who it is with, why reviewed, blocked, late; no flow
    # names one (its presentation says no flow), and no sentence of what is expected.
    rows = blocks["list"]["rows"]
    assert Enum.map(rows, & &1["to"]) == ~w(/k/widget/W-2 /k/widget/W-1 /k/widget/W-3)
    assert Enum.map(rows, & &1["id"]) == ~w(W-2 W-1 W-3)

    assert Enum.map(rows, & &1["detail"]) == [
             "cy · Late · due 2020-01-02 12:00",
             "ada, bob · Needs a look · blocked",
             "unassigned"
           ]

    refute Enum.any?(rows, &(&1["detail"] =~ ~r/since|cause|C-W-|R-9/))
    assert page.markup == []
    refute Map.has_key?(page, :console_actions)

    # Rows keep their key, and a row this session wrote is flagged pending.
    marks = AtlasControl.Freshness.Marks.mark(%{}, 7, [%{"key" => "W-1"}])
    blocks = AtlasControl.Freshness.RowKey.put(page.blocks)
    {blocks, flagged} = AtlasControl.Freshness.Marks.overlay(blocks, %{}, marks)
    rows = by_id(%{blocks: blocks})["list"]["rows"]
    assert Enum.map(rows, & &1["key"]) == ["W-2", "W-1", "W-3"]
    assert Enum.map(rows, & &1["pending"]) == [nil, true, nil]
    assert flagged == ["W-1"]

    # No open work: the Overview and the empty list.
    page = render({:list, "card"}, @open, [%{"facts" => []}, %{"facts" => []}])
    assert Enum.map(page.blocks, & &1["id"]) == ["summary", "list"]
    assert page.markup == []
    refute Map.has_key?(page, :console_actions)
    assert counts(page) == %{"Open" => "0"}
  end

  test "open work exposes partial and total collection failures instead of authoritative rows" do
    description = shop(AssigningOpen)

    visible =
      kept("W-1", "Still open", "2026-11-03T12:00:00Z", "assigned")
      |> Map.put("links", %{"kept_by" => ["ada"]})

    success = %{"facts" => [visible]}

    failed = %{
      "error" => "Collection read failed",
      "error_kind" => "answered",
      "code" => "store_error"
    }

    for answers <- [[success, failed], [failed, success], [failed, failed]] do
      page = render({:list, "widget"}, description, answers)
      assert [%{"type" => "confirm", "props" => props}] = page.blocks
      assert props["text"] =~ failed["error"]
      assert props["code"] == "store_error"
      refute Map.has_key?(props, "confirm_to")
      refute JSON.encode!(page) =~ "Nothing is open."
    end
  end

  test "open work recovery restores current rows and only successful emptiness shows the empty message" do
    description = shop(AssigningOpen)

    failed = %{"error" => "Private backend unavailable", "error_kind" => "unreachable"}

    assert [%{"type" => "confirm"}] =
             render({:list, "widget"}, description, [failed, failed]).blocks

    current =
      kept("W-2", "Fresh work", "2026-11-03T13:00:00Z", "new assignment")
      |> Map.put("links", %{"kept_by" => ["ada"]})

    completed = Map.put(current, "completion", %{"done" => true})

    recovered =
      render({:list, "widget"}, description, [
        %{"facts" => [current]},
        %{"facts" => []}
      ])

    assert ["summary", "list"] = Enum.map(recovered.blocks, & &1["id"])

    assert [%{"to" => "/k/widget/W-2", "label" => "Fresh work"}] =
             by_id(recovered)["list"]["rows"]

    empty =
      render({:list, "widget"}, description, [
        %{"facts" => [completed]},
        %{"facts" => []}
      ])

    assert ["summary", "list"] = Enum.map(empty.blocks, & &1["id"])
    assert %{"rows" => [], "empty" => "Nothing is open."} = by_id(empty)["list"]
  end

  # What to do (IS-Atlas-54): a flow on widgets, on their card; its state is the card's step.
  @todo AtlasControl.Model.catalog(Shop.Todo)

  defmodule SectionPage do
    use Shop.Composition,
      name: "shop-section-page",
      concepts: Shop.Base.concepts() ++ [Shop.Card, Shop.Runs, Shop.Flows.Checked],
      subflows: [Shop.Flows.Checked]

    extend_entity(:widget, page: [items: [relation: :of_widget, empty: [check: "No parts."]]])
  end

  test "a declared page shows the owner's section before its items" do
    model = AtlasControl.Model.catalog(SectionPage)
    route = {:item, "widget", "W-1"}
    widget = fact("W-1", %{"title" => "One", "notes" => "Check: Please clarify."})

    card =
      fact("C-W-1", %{"of" => "W-1", "todo" => "Check it", "step" => "check"})
      |> Map.put("links", %{"held_by" => ["ada"]})

    answers =
      for {kind, _} <- Pages.reads(route, model) do
        case kind do
          "widget" -> %{"fact" => widget}
          "card" -> %{"fact" => card}
          _ -> %{"facts" => []}
        end
      end

    page = render_run(route, model, "check", answers, %{by: "ada"})
    ids = Enum.map(page.blocks, & &1["id"])
    assert Enum.find_index(ids, &(&1 == "todo")) < Enum.find_index(ids, &(&1 == "list:of_widget"))

    assert Enum.any?(
             by_id(page)["todo"]["fields"],
             &(&1["label"] == "Check" and &1["value"] == "Please clarify.")
           )

    other = render_run(route, model, "check", answers, %{by: "bob"})
    refute "todo" in Enum.map(other.blocks, & &1["id"])
  end

  test "a fact's owner who decides sees one line of what to do, what is judged, then the fact" do
    notes = "Some intro.\n\nCheck: the paint is even\nand dry.\n\n## Later\nnot this"

    widget =
      fact("W-1", %{"title" => "One", "notes" => notes})
      |> Map.put("links", %{"card" => ["C-W-1"]})

    card =
      fact("C-W-1", %{"of" => "W-1", "todo" => "Check it", "step" => "check"})
      |> Map.put("links", %{"held_by" => ["ada"]})
      |> Map.put("origins", %{
        "held_by" => %{
          "since" => "2026-11-03T10:00:00Z",
          "by" => "flow",
          "cause" => "Flow f: painted → ada"
        }
      })

    part =
      fact("P-1", %{"title" => "Lid", "notes" => "\n# Round\nand flat", "of_widget" => "W-1"})

    answers =
      for read <- Pages.reads({:item, "widget", "W-1"}, @todo) do
        case read do
          {"widget", _} -> %{"fact" => widget}
          {"card", _} -> %{"fact" => card}
          {"part", _} -> %{"facts" => [part]}
          _ -> %{"facts" => []}
        end
      end

    page = render_run({:item, "widget", "W-1"}, @todo, "check", answers, %{by: "ada"})

    # What to do in one line, with the section it names; what is under it, each saying
    # what it is about; then the fact's details, in a part of their own.
    assert ["todo", "answers", "actions", "list:of_widget", "item"] =
             Enum.map(page.blocks, & &1["id"])

    assert %{"start" => "list:of_widget", "props" => %{"title" => "Parts"}} = hd(page.markup)

    assert [%{"start" => "item", "end" => "item", "props" => %{"role" => "details"}}] =
             Enum.filter(page.markup, &(&1["kind"] == "part"))

    todo = by_id(page)["todo"]
    assert todo["title"] == "Your move: Check it"
    assert [%{"key" => "a", "label" => "Approve"}] = by_id(page)["answers"]["answers"]
    assert by_id(page)["item"]["actions"] == []
    assert [%{"label" => "Check", "value" => "the paint is even\nand dry."}] = todo["fields"]
    assert [%{"id" => "P-1", "label" => "Lid — Round"}] = by_id(page)["list:of_widget"]["rows"]

    # The details say only what says something: not its title, nor why it came to its
    # owner or how (those are `atlas get`'s), nor its card as a list; for whom, from whom
    # and since when, they do.
    details = by_id(page)["item"]
    # No title of its own: the page's header has the key and title.
    assert details["title"] == ""
    labels = Enum.map(details["fields"], & &1["label"])
    refute "Title" in labels or "Because" in labels or "How" in labels

    assert Enum.any?(
             details["fields"],
             &match?(%{"value" => "ada", "origin" => %{"by" => "flow"}}, &1)
           )

    # The state is not a field of the fact.
    item = Enum.find(page.blocks, &(&1["id"] == "item"))
    refute Enum.any?(item["props"]["fields"], &(&1["label"] == "Step"))

    # Not the owner, or no state written yet: no such part.
    for {form, answers} <- [
          {%{by: "bob"}, answers},
          {%{by: nil}, answers},
          {%{by: "ada"},
           List.replace_at(answers, -1, %{"fact" => put_in(card, ["values", "step"], nil)})}
        ] do
      page = render_run({:item, "widget", "W-1"}, @todo, "check", answers, form)
      refute Enum.any?(page.blocks, &(&1["id"] == "todo"))
    end
  end

  # A to-do shown as its steps (`Shop.Stepped`): the widget's notes are its steps.
  @stepped AtlasControl.Model.catalog(Shop.Stepped)

  defp stepped_reads(route, values, holder \\ "ada") do
    widget =
      fact("W-1", Map.merge(%{"title" => "Rotate the key", "done" => false}, values))
      |> Map.put("links", %{"card" => ["C-W-1"]})

    card =
      fact("C-W-1", %{"of" => "W-1", "todo" => "Do it", "step" => "doing"})
      |> Map.put("links", %{"held_by" => [holder]})
      |> Map.put("origins", %{"held_by" => %{"since" => "2026-11-20T10:00:00Z", "by" => "flow"}})

    for read <- Pages.reads(route, @stepped) do
      case read do
        {"widget", _} -> %{"fact" => widget}
        {"card", _} -> %{"fact" => card}
        _ -> %{"facts" => []}
      end
    end
  end

  @steps """
  Why: the old key leaked.

  1. Make a new key.
     https://console.example.com/keys
  2. Drop the old tags.
     $ git tag -d v12
     $ git tag -d v13
  3. Remove the old file.
     > Finder > Home > ".keys > old"
     $ rm old.key
  """

  test "its owner sees the to-do as stacked blocks: header, why, every step in full, answers, details" do
    route = {:item, "widget", "W-1"}
    reads = stepped_reads(route, %{"notes" => @steps})
    page = render_run(route, @stepped, "doing", reads, %{by: "ada"})

    assert [
             {"header", "header"},
             {"why", "text"},
             {"step-1", "instruction"},
             {"step-2", "instruction"},
             {"step-3", "instruction"},
             {"answers", "answers"},
             {"actions", "actions"},
             {"list:of_widget", "list"},
             {"item", "item"}
           ] = Enum.map(page.blocks, &{&1["id"], &1["type"]})

    blocks = by_id(page)

    # The header carries the icon of the fact's kind, as its rows do, and its owner's step.
    assert blocks["header"] == %{
             "eyebrow" => "CARRY IT OUT",
             "key" => "W-1",
             "title" => "Rotate the key",
             "icon" => "widget",
             "step" => "Do it"
           }

    # The intro paragraph has no label: nothing on the page says "Why:".
    assert blocks["why"] == %{
             "text" => "the old key leaked.",
             "since" => "2026-11-20T10:00:00Z"
           }

    refute inspect(page.blocks) =~ "Why"

    # Every step whole, its lines in the order written; none is current or done.
    assert blocks["step-1"] == %{
             "n" => 1,
             "lines" => [
               %{"kind" => "text", "text" => "Make a new key."},
               %{"kind" => "link", "text" => "https://console.example.com/keys"}
             ]
           }

    assert blocks["step-2"]["lines"] == [
             %{"kind" => "text", "text" => "Drop the old tags."},
             %{"kind" => "command", "text" => "git tag -d v12"},
             %{"kind" => "command", "text" => "git tag -d v13"}
           ]

    assert blocks["step-3"]["lines"] == [
             %{"kind" => "text", "text" => "Remove the old file."},
             %{"kind" => "route", "parts" => ["Finder", "Home", ".keys > old"]},
             %{"kind" => "command", "text" => "rm old.key"}
           ]

    # Its answers on their keys, Done and Won't do asking a note; nothing moves a step.
    assert [%{"key" => "x", "label" => "Done", "to" => "/k/widget/W-1/answer/x", "note" => true}] =
             Enum.filter(blocks["answers"]["answers"], &(&1["key"] == "x"))

    # Each says its weight: Done the main one, Won't do the no, the rest other.
    weights = Map.new(blocks["answers"]["answers"], &{&1["label"], &1["weight"]})
    assert %{"Done" => "main", "Won't do" => "decline", "Later" => "other"} = weights
    assert Enum.count(weights, &(elem(&1, 1) == "main")) == 1
    assert Enum.count(weights, &(elem(&1, 1) == "decline")) == 1

    refute Enum.any?(blocks["answers"]["answers"], &(&1["key"] in ~w(Enter Up Down)))
    refute Enum.any?(page.blocks, &(&1["type"] == "steps"))

    # Then the item's details, in a part of their own: not the notes, nor the Id, nor
    # actions of its own (the answers block has them).
    assert %{"kind" => "part", "end" => "item", "props" => props} =
             Enum.find(page.markup, &(&1["start"] == "item"))

    assert props == %{"title" => "Details", "role" => "details"}
    labels = Enum.map(blocks["item"]["fields"], & &1["label"])
    refute "Notes" in labels or "Id" in labels
    assert blocks["item"]["actions"] == []
    refute Enum.any?(page.blocks, &(&1["id"] == "todo"))
    refute Map.has_key?(page, :console_actions)
  end

  test "unstructured notes are one step without a why; anyone else sees no steps; no step page" do
    route = {:item, "widget", "W-1"}
    reads = stepped_reads(route, %{"notes" => "Tidy it."})
    page = render_run(route, @stepped, "doing", reads, %{by: "ada"})

    assert ["header", "step-1", "answers" | _] = Enum.map(page.blocks, & &1["id"])

    assert by_id(page)["step-1"] == %{
             "n" => 1,
             "lines" => [%{"kind" => "text", "text" => "Tidy it."}]
           }

    page = render_run(route, @stepped, "doing", reads, %{by: "bob"})
    refute Enum.any?(page.blocks, &(&1["type"] in ~w(header instruction answers)))

    assert Pages.route("/k/widget/W-1/step/2") == :unknown
  end

  # Answers (IS-Atlas-56): approve sets checked_by, a widget association; send back removes
  # it, also when it is not set.
  @answering AtlasControl.Model.catalog(Shop.Answering)

  defp answering_reads(route, card_owner) do
    widget = fact("W-1", %{"title" => "One"}) |> Map.put("links", %{"card" => ["C-W-1"]})

    card =
      fact("C-W-1", %{"of" => "W-1", "todo" => "Check it", "step" => "check"})
      |> Map.put("links", %{"held_by" => [card_owner]})

    for read <- Pages.reads(route, @answering) do
      case read do
        {"widget", %{"key" => _}} -> %{"fact" => widget}
        {"card", _} -> %{"fact" => card}
        _ -> %{"facts" => []}
      end
    end
  end

  test "the owner's answers are actions, in place of one on the same key; nobody else's" do
    route = {:item, "widget", "W-1"}

    form = %{by: "ada", by_kind: "member"}
    reads = answering_reads(route, "ada")
    page = render_run(route, @answering, "check", reads, form)
    answers = Enum.find(page.blocks, &(&1["id"] == "answers"))["props"]["answers"]

    # The answers are the flow's next step; the rest are the actions block's, none on
    # their keys.
    assert [
             %{"key" => "v", "label" => "Approve", "to" => "/k/widget/W-1/set/checked_by"},
             %{"key" => "z", "label" => "Send back", "to" => "/k/widget/W-1/remove/checked_by"}
           ] = answers

    more = more(route, @answering, running(reads, route, @answering, "check"), form)
    refute Enum.any?(more, &(&1["key"] in ["v", "z"]))

    reads = answering_reads(route, "bob")
    page = render_run(route, @answering, "check", reads, form)
    refute inspect(page.blocks) =~ "Send back"

    # The association's own action, as before; no answers.
    assert %{
             "key" => "v",
             "label" => "Check",
             "to" => "/k/widget/W-1/set/checked_by",
             "icon" => "hand_over",
             "help" => "Check"
           } in more(
             route,
             @answering,
             running(reads, route, @answering, "check"),
             form
           )
  end

  test "an answer that removes asks for a note, also when nothing is set; else it is refused" do
    route = {:remove, "widget", "W-1", "checked_by"}
    form = %{by: "ada", by_kind: "member"}

    %{blocks: [%{"type" => "form", "props" => send_back}]} =
      render_run(route, @answering, "check", answering_reads(route, "ada"), form)

    assert send_back["title"] == "Send back W-1"
    assert [%{"name" => "_key"}, %{"name" => "note", "kind" => "multiline"}] = send_back["inputs"]

    # Not the owner: nothing to remove, as before.
    %{blocks: [%{"type" => "confirm", "props" => refused}]} =
      render_run(route, @answering, "check", answering_reads(route, "bob"), form)

    assert refused["text"] == "W-1 has no checked by."
  end

  test "a client of a kind the start's relation points at opens on what points at it" do
    assert Pages.WorkScreens.assigned_start?(@assigning, "keeper")
    refute Pages.WorkScreens.assigned_start?(@assigning, nil)
    refute Pages.WorkScreens.assigned_start?(@d, "keeper")

    assert Pages.reads({:assigned, "K-1"}, @assigning) == [
             {"widget", %{"linked" => %{"kept_by" => "K-1"}, "presentation" => true}},
             {"part", %{"linked" => %{"kept_by" => "K-1"}}}
           ]

    widgets = %{
      "facts" => [
        kept("W-1", "Older", "2026-11-03T10:00:00Z", "first", %{"shade" => "dark"}),
        kept("W-2", "Done", "2026-11-03T12:00:00Z", "done")
        |> Map.put("completion", %{"done" => true})
      ]
    }

    parts = %{"facts" => [kept("P-1", "Newer", "2026-11-03T11:00:00Z", "second")]}
    answers = [widgets, parts]

    %{title: "Kept by you", back: nil} =
      page = render_run({:assigned, "K-1"}, @assigning, "open", answers)

    list = by_id(page)["list"]
    refute Map.has_key?(list, "title")

    # Oldest waiting first, one that says no since last; a completed one is not there;
    # what is to be done in it.
    assert [%{"to" => "/k/widget/W-1"} = older, %{"to" => "/k/part/P-1"}] = list["rows"]
    assert older["detail"] == "open"
    assert [%{"key" => "s", "label" => "Widgets", "to" => "/k/widget"}] = list["actions"]
    assert page.group_total == 2

    # Its groups: all, then one per kind it may hold, each its own page with only those.
    groups = for g <- by_id(page)["groups"]["groups"], do: {g["to"], g["count"], g["active"]}

    assert groups == [
             {"/", 2, true},
             {"/_assigned/widget", 1, false},
             {"/_assigned/part", 1, false}
           ]

    assert Pages.route("/_assigned/part") == {:group, :assigned, "part", nil}
    part = {:group, :assigned, "part", "K-1"}
    assert Pages.reads(part, @assigning) == Pages.reads({:assigned, "K-1"}, @assigning)

    %{title: "Kept by you · " <> _, back: "/"} =
      page = render_run(part, @assigning, "open", answers)

    assert [%{"to" => "/k/part/P-1"}] = by_id(page)["list"]["rows"]
    refute Map.has_key?(by_id(page)["list"], "title")

    # Nothing kept: show the empty list without a filter that has no alternative.
    page =
      render_run({:assigned, "K-1"}, @assigning, "open", [%{"facts" => []}, %{"facts" => []}])

    refute by_id(page)["groups"]
    assert page.console_actions == []
    assert page.markup == []
    empty = by_id(page)["list"]
    refute Map.has_key?(empty, "title")
    assert empty["rows"] == [] and empty["empty"] == "Nothing is kept by you."
  end

  test "with a start of assignments, the only top kind's list goes back to it" do
    answer = %{"facts" => []}

    assert %{back: nil} =
             render_run({:list, "widget"}, @assigning, "open", [answer], %{by_kind: nil})

    assert %{back: "/"} =
             render_run({:list, "widget"}, @assigning, "open", [answer], %{by_kind: "keeper"})
  end

  test "the kinds page names the kinds that hold a record" do
    %{blocks: blocks} =
      render(:kinds, @logged, [])

    log = Enum.find(blocks, &(&1["id"] == "kind:log"))["props"]
    assert %{"label" => "Agent record", "value" => "request"} in log["fields"]
  end

  test "a read that failed says what happened: no answer, no connection, or rela's error" do
    page = fn answer ->
      %{title: title, blocks: [%{"props" => confirm}]} =
        render({:list, "widget"}, @d, [answer])

      {title, confirm["text"]}
    end

    assert page.(%{"error" => "Facts did not answer"}) ==
             {"Facts did not answer",
              "Facts did not answer. Showing nothing rather than something old."}

    assert {"rela is not reachable", "rela is not reachable. " <> _} =
             page.(%{"error" => "rela is not reachable", "error_kind" => "unreachable"})

    older = "rela does not know widget: its description is older than this build; run x"

    assert {"rela answered with an error", ^older <> ". Showing nothing" <> _} =
             page.(%{"error" => older, "error_kind" => "answered"})
  end

  test "a page about a kind rela does not describe says so" do
    assert %{blocks: [%{"type" => "confirm"}]} =
             render({:list, "gadget"}, @d, [%{"facts" => []}])
  end

  describe "associations: a concept a kind has by being in a relation's from" do
    test "an association is no parent: it moves nothing on top, nor the way back" do
      # widget is in checked_by's from, at most one, and still on top; member is reached
      # only through what points at it.
      assert Pages.Kinds.top_kinds(@d) == ["widget"]

      assert Pages.resolve(Pages.route("/k/part/new/_parent/W-1"), @d) ==
               {:new, "part", {"of_widget", "W-1"}}

      part = %{
        "fact" => %{
          "key" => "P-1",
          "values" => %{"title" => "Wheel"},
          "links" => %{"of_widget" => ["W-1"], "checked_by" => ["ada"]},
          "version" => "v1"
        }
      }

      assert %{back: "/k/widget/W-1"} = render({:item, "part", "P-1"}, @d, [part])
      assert Pages.after_delete(@d, "part", part) == {:item, "widget", "W-1"}
    end

    test "the page shows the link with the fact that set it: since, by, why" do
      origin = %{"since" => "2026-11-03T14:10:00Z", "by" => "ada", "cause" => "tested it"}

      answer = %{
        "fact" => %{
          "key" => "W-1",
          "values" => %{"title" => "One"},
          "links" => %{"checked_by" => ["ada"], "seen_in" => ["T-a-1", "T-b-2"]},
          "origins" => %{"checked_by" => Map.put(origin, "keys", ["ada"])},
          "version" => "v1"
        },
        "incoming" => %{}
      }

      %{blocks: [%{"props" => item} | _]} =
        render({:item, "widget", "W-1"}, @d, [answer, %{"facts" => []}])

      fields = Map.new(item["fields"], &{&1["label"], &1})
      assert %{"value" => "ada", "origin" => ^origin} = fields["Checked by"]
      assert %{"value" => "T-a-1, T-b-2"} = fields["Also seen in"]
      refute Map.has_key?(fields["Also seen in"], "origin")
    end

    test "a removed link shows as removed while that is the latest fact about it" do
      answer = %{
        "fact" => %{
          "key" => "W-1",
          "values" => %{"title" => "One"},
          "links" => %{},
          "origins" => %{"checked_by" => %{"keys" => [], "by" => "ada", "cause" => "broke"}},
          "version" => "v1"
        },
        "incoming" => %{}
      }

      %{blocks: [%{"props" => item} | _]} =
        render({:item, "widget", "W-1"}, @d, [answer, %{"facts" => []}])

      assert %{"value" => "—", "origin" => %{"cause" => "broke"}} =
               Enum.find(item["fields"], &(&1["label"] == "Checked by"))
    end

    test "facts that point here through an association are listed, with nothing to add" do
      answer = %{"fact" => fact("T-a-1", %{"name" => "#a/1"}), "incoming" => %{}}
      seen = %{"facts" => [fact("W-1", %{"title" => "One"})]}

      %{blocks: blocks} =
        render({:item, "tag", "T-a-1"}, @d, [answer, seen])

      assert [%{"props" => list}] = for(%{"type" => "list"} = b <- blocks, do: b)
      refute Map.has_key?(list, "actions")
      assert [%{"label" => "One"}] = list["rows"]

      # None: no list at all.
      %{blocks: blocks} =
        render({:item, "tag", "T-a-1"}, @d, [answer, %{"facts" => []}])

      assert for(%{"type" => "list"} = b <- blocks, do: b) == []
    end

    test "a form sets or removes the links of an association, with a note" do
      route = Pages.route("/k/widget/W-1/links/checked_by")
      assert route == {:links, "widget", "W-1", "checked_by"}
      assert Pages.path(route) == "/k/widget/W-1/links/checked_by"
      assert Pages.resolve(Pages.route("/k/_/W-1/links/checked_by"), @d) == route
      assert Pages.reads(route, @d) == [{"widget", %{"key" => "W-1"}}, {"member", %{}}]

      answer = %{
        "fact" =>
          %{fact("W-1", %{"title" => "One"}) | "version" => "v1"}
          |> Map.put("links", %{"checked_by" => ["ada"]})
      }

      members = %{"facts" => [fact("bob", %{"name" => "Bob"}), fact("ada", %{"name" => "Ada"})]}

      %{back: "/k/widget/W-1", blocks: [%{"type" => "form", "props" => form}]} =
        render(route, @d, [answer, members])

      inputs = Map.new(form["inputs"], &{&1["name"], &1})
      assert inputs["to"]["value"] == "ada"
      assert Enum.map(inputs["to"]["choices"], & &1["value"]) == ["", "ada", "bob"]
      assert inputs["note"]["kind"] == "multiline"

      assert Pages.submit_call(form["submit_to"]) ==
               {:ok, :link, %{kind: "widget", key: "W-1", relation: "checked_by"}}

      assert Pages.Links.link_keys("ada, bob ada") == ["ada", "bob"]
      assert Pages.Links.link_keys("") == []
    end

    test "a link a migration sets, or a parent, is never set through a form" do
      answer = %{"fact" => fact("W-1", %{"title" => "One"})}

      %{blocks: [%{"type" => "confirm", "props" => confirm}]} =
        render({:links, "widget", "W-1", "seen_in"}, @d, [answer, %{"facts" => []}])

      assert confirm["text"] =~ "only a migration sets it"
      refute Pages.Kinds.settable_relation?(@d, "seen_in")
      refute Pages.Kinds.settable_relation?(@d, "of_widget")
      assert Pages.Kinds.settable_relation?(@d, "checked_by")
    end

    test "a member has no section on the start page, though no fact is above it" do
      assert Pages.Kinds.top_kinds(@d) == ["widget"]
      assert Pages.reads(:home, @d) == [{"widget", %{}}]

      shown = shop(Shown)
      assert Enum.sort(Pages.Kinds.top_kinds(shown)) == ["member", "widget"]
    end

    test "the kinds page lists a kind's associations" do
      %{blocks: blocks} = render(:kinds, @d, [])
      widget = Enum.find(blocks, &(&1["props"]["title"] =~ "(widget)"))
      links = Enum.find_value(widget["props"]["fields"], &(&1["label"] == "Links" && &1["value"]))
      assert links =~ "checked_by: to member, at most one; set checked_by=<key>"
      assert links =~ "seen_in: to tag; set by a migration, never by hand"
    end
  end

  describe "a link only one of its targets sets, to itself: approve and withdraw" do
    @member %{by: "ada", by_kind: "member"}
    @agent %{by: "agent", by_kind: nil}

    defp widget(links),
      do: %{
        "fact" => %{
          "key" => "W-1",
          "values" => %{"title" => "One"},
          "links" => links,
          "version" => "v1"
        },
        "incoming" => %{}
      }

    test "the page offers approve to a member, withdraw once approved; nothing to an agent" do
      keys = fn answers, form ->
        for a <- more({:item, "widget", "W-1"}, @d, answers, form),
            do: {a["key"], a["label"], a["to"]}
      end

      keys = &keys.([&1, %{"facts" => []}], &2)
      assert {"a", "Approve", "/k/widget/W-1/set/approved_by"} in keys.(widget(%{}), @member)

      approved = widget(%{"approved_by" => ["ada"]})
      # One action on one key: approve until approved, withdraw after.
      assert {"a", "Withdraw", "/k/widget/W-1/remove/approved_by"} in keys.(approved, @member)
      refute {"a", "Approve", "/k/widget/W-1/set/approved_by"} in keys.(approved, @member)

      refute Enum.any?(keys.(widget(%{}), @agent), &(elem(&1, 0) == "a"))
    end

    test "approve asks first, also while a fact under it is open (Facts says so); not an agent" do
      route = Pages.route("/k/widget/W-1/set/approved_by")
      assert route == {:set, "widget", "W-1", "approved_by"}
      assert Pages.resolve(Pages.route("/k/_/W-1/set/approved_by"), @d) == route
      assert Pages.reads(route, @d) == Pages.reads({:item, "widget", "W-1"}, @d)

      done = Map.put(fact("P-1", %{"title" => "Wheel"}), "completion", %{"done" => true})
      open = fact("P-2", %{"title" => "Spoke"})

      %{blocks: [%{"props" => confirm}]} =
        render(route, @d, [widget(%{}), %{"facts" => [done]}], @member)

      assert Pages.submit_call(confirm["confirm_to"]) ==
               {:ok, :accept, %{kind: "widget", key: "W-1", relation: "approved_by"}}

      assert confirm["text"] =~ "will be approved by ada"

      # What is under it is the model's rule for Facts (requires_completed_children).
      %{blocks: [%{"props" => confirm}]} =
        render(route, @d, [widget(%{}), %{"facts" => [done, open]}], @member)

      assert confirm["confirm_to"]

      %{blocks: [%{"props" => no}]} =
        render(route, @d, [widget(%{}), %{"facts" => []}], @agent)

      assert no["text"] =~ "only a member approves"
      refute no["confirm_to"]

      assert Pages.Links.set_problem(@d, route, [widget(%{"approved_by" => ["ada"]})]) =~
               "already"

      assert Pages.Links.set_problem(@d, route, [widget(%{})]) == nil
    end

    test "withdraw asks for a note; an agent cannot" do
      route = Pages.route("/k/widget/W-1/remove/approved_by")
      approved = widget(%{"approved_by" => ["ada"]})

      %{blocks: [%{"type" => "form", "props" => form}]} =
        render(route, @d, [approved], @member)

      assert form["submit_label"] == "Withdraw"

      assert %{"kind" => "multiline", "required" => true} =
               Enum.find(form["inputs"], &(&1["name"] == "note"))

      %{blocks: [%{"type" => "confirm", "props" => no}]} =
        render(route, @d, [approved], @agent)

      assert no["text"] =~ "only a member approves"
    end

    test "the links form: only the member itself, or the migration" do
      route = {:links, "widget", "W-1", "approved_by"}

      %{blocks: [%{"type" => "confirm", "props" => no}]} =
        render(route, @d, [widget(%{}), %{"facts" => []}], @agent)

      assert no["text"] == "Approved by is not set here: only a member approves."
      # What the page offers; who may set it to what, Facts checks (only_target).
      assert Pages.Links.may_link?(@d, "approved_by", "ada", "member")
      assert Pages.Links.may_link?(@d, "approved_by", "migration", nil)
      refute Pages.Links.may_link?(@d, "approved_by", "agent", nil)
    end

    test "approved by shows only once approved, with who did it; progress then says so" do
      approving = shop(Approving)

      fields = fn answer ->
        %{blocks: [%{"props" => item} | _]} =
          render({:item, "widget", "W-1"}, approving, [answer, %{"facts" => []}], @member)

        Map.new(item["fields"], &{&1["label"], &1})
      end

      refute Map.has_key?(fields.(widget(%{})), "Approved by")

      origin = %{"since" => "2026-11-03T14:10:00Z", "by" => "ada", "cause" => nil}

      approved =
        widget(%{"approved_by" => ["ada"]})
        |> put_in(["fact", "origins"], %{"approved_by" => origin})
        |> put_in(["fact", "progress"], %{
          "done" => true,
          "label" => "Done",
          "count" => 1,
          "of" => 1
        })
        |> put_in(["fact", "completion"], %{
          "done" => true,
          "by" => "approved_by",
          "keys" => ["ada"]
        })

      approved = fields.(approved)
      assert %{"value" => "ada", "origin" => %{"by" => "ada"}} = approved["Approved by"]
      assert %{"value" => "Done · 1/1 · approved by ada"} = approved["Progress"]
    end
  end

  test "generated owner answers are offered only in the declared states, with note-only rejection" do
    # A subflow reviews each widget: in its check state the card's holder accepts or
    # rejects, with a note.
    description = shop(Reviewed)

    route = {:item, "widget", "W-1"}
    reads = answering_reads(route, "ada")
    form = %{by: "ada", by_kind: "member"}
    page = render_run(route, description, "check", reads, form)
    answers = Enum.find(page.blocks, &(&1["id"] == "answers"))["props"]["answers"]

    assert [%{"key" => "a", "label" => "Accept"}, %{"key" => "f", "label" => "Reject"} | _] =
             answers

    assert Enum.find(answers, &(&1["key"] == "f"))["to"] ==
             Pages.path({:answer, "widget", "W-1", "f"})

    assert Pages.AnswerPage.declared_answer(
             description,
             "widget",
             "a",
             running(reads, route, description, "check"),
             %{by: "bob"}
           ) ==
             nil

    # Someone else sees the item, but neither the answers nor what to do.
    other = render_run(route, description, "check", reads, %{by: "bob", by_kind: "member"})
    refute inspect(other.blocks) =~ "Accept"
    refute inspect(other.blocks) =~ "/answer/"

    for state <- ["machine", "final", "unknown"] do
      other =
        Enum.map(reads, fn
          %{"fact" => %{"key" => "C-W-1"} = card} ->
            %{"fact" => put_in(card, ["values", "step"], state)}

          answer ->
            answer
        end)

      assert Pages.AnswerPage.declared_answer(
               description,
               "widget",
               "a",
               running(other, route, description, state),
               form
             ) == nil
    end

    %{blocks: [%{"type" => "form", "props" => reject}]} =
      render_run({:answer, "widget", "W-1", "f"}, description, "check", reads, form)

    assert [%{"name" => "note", "required" => true}] = reject["inputs"]

    %{blocks: [%{"type" => "confirm"}]} =
      render_run({:answer, "widget", "W-1", "a"}, description, "check", reads, form)

    # What the answer writes: its values, linked to whoever answers; a reject needs a note.
    item =
      Pages.AnswerPage.answer_item(
        description,
        "widget",
        running(reads, route, description, "check")
      )

    viewer = %{key: "ada", kind: "member"}

    assert {:write,
            %{"values" => %{"state" => "dropped"}, "self" => "checked_by", "note" => true}} =
             Shop.Reviewed.answer("widget", "f", item, viewer)

    assert {:refuse, _} = Shop.Reviewed.answer("widget", "f", item, %{key: "bob", kind: "member"})
    assert {:refuse, _} = Shop.Reviewed.answer("widget", "v", item, viewer)
  end

  # Every action and answer Control sends says what it does in full (`help`, contract
  # 0.41.0): Control's words for its own, the model's (else its label) for the model's.
  test "every action and answer explains itself: on an item, a list and the start page" do
    widget = fact("W-1", %{"name" => "One"})
    route = {:item, "widget", "W-1"}
    answers = [%{"fact" => widget} | for(_ <- tl(Pages.reads(route, @d)), do: %{"facts" => []})]

    for blocks <- [
          render(route, @d, answers).blocks,
          render({:list, "part"}, @d, [%{"facts" => []}]).blocks,
          render(:home, shop(Counted), [%{"facts" => []}]).blocks
        ] do
      offered =
        for b <- blocks,
            props = b["props"] || %{},
            a <- List.wrap(props["actions"]) ++ List.wrap(props["answers"]),
            do: a

      assert offered != []
      for a <- offered, do: assert(is_binary(a["help"]) and a["help"] != "", inspect(a))
    end
  end
end
