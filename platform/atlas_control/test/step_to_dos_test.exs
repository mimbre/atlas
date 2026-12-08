defmodule AtlasControl.StepToDosTest do
  use ExUnit.Case, async: true

  # A To-Do that carries a step of another fact's work (`Shop.Carrying`: a chore carries
  # the check of a widget's review, as a Decide To-Do carries a decision's decide step):
  # one entry in what is held, and the chore's page is where the step is answered, on the
  # widget.

  alias AtlasControl.{Pages, Shop}

  @m AtlasControl.Model.catalog(Shop.Carrying)
  @ada %{by: "ada", by_kind: "member"}

  defp presenter(subject),
    do: Enum.find(Shop.Carrying.presentation(), &(&1["subject"] == subject))

  # Facts' presentation of the work on a card while `subject`'s run is active in `state`,
  # held by `owners`, with the To-Do that carries its step (`to_do`).
  defp shown(subject, state, owners, to_do \\ nil) do
    p = presenter(subject)["states"][state]

    %{
      "flow" => if(subject == "widget", do: "review", else: "chore"),
      "state" => state,
      "status" => "active",
      "actionable" => true,
      "reopened" => false,
      "expected" => p["expected"],
      "why" => p["why"],
      "todo" => p["todo"],
      "owner" => owners,
      "manual" => false,
      "to_do" => to_do
    }
  end

  defp card(of, owners, presentation),
    do: %{
      "key" => "C-" <> of,
      "values" => %{"of" => of},
      "links" => %{"held_by" => owners},
      "presentation" => presentation
    }

  defp widget(key \\ "W-01"),
    do: %{
      "key" => key,
      "values" => %{"title" => "Paint", "state" => "open"},
      "links" => %{"card" => ["C-" <> key]}
    }

  defp chore(key \\ "CH-01", about \\ "W-01"),
    do: %{
      "key" => key,
      "values" => %{
        "title" => "Check: Paint",
        "instructions" => "Check the paint of W-01.",
        "status" => "open"
      },
      "links" => %{"card" => ["C-" <> key], "about" => [about]}
    }

  # The reads of what is held by ada (`Pages.reads({:assigned, "ada"})`), answered.
  defp held(cards, widgets, chores),
    do: [%{"facts" => cards}, %{"facts" => widgets}, %{"facts" => chores}]

  defp ids(page),
    do:
      for(row <- Enum.find(page.blocks, &(&1["type"] == "list"))["props"]["rows"], do: row["id"])

  describe "what is held by you" do
    test "a fact whose step a held To-Do carries is listed once: as the To-Do" do
      answers =
        held(
          [
            card("W-01", ["ada"], shown("widget", "check", ["ada"], "CH-01")),
            card("CH-01", ["ada"], shown("chore", "open", ["ada"]))
          ],
          [widget()],
          [chore()]
        )

      page = Pages.render({:assigned, "ada"}, @m, answers, @ada)
      assert ids(page) == ["CH-01"]
      assert page.group_total == 1
      assert [{"chore", _, _}] = Pages.WorkScreens.assigned_facts(@m, answers)
    end

    test "without that To-Do among the rows, the fact is listed as itself" do
      step = shown("widget", "check", ["ada"], "CH-01")
      w = card("W-01", ["ada"], step)

      # No To-Do yet; one that is closed (its run ended, nothing to do); one held by bob.
      for chores <- [
            [],
            [card("CH-01", ["ada"], %{shown("chore", "open", ["ada"]) | "actionable" => false})],
            [card("CH-01", ["bob"], shown("chore", "open", ["bob"]))]
          ] do
        mine = Enum.filter(chores, &("ada" in &1["links"]["held_by"]))
        answers = held([w | mine], [widget()], [chore()])
        assert ids(Pages.render({:assigned, "ada"}, @m, answers, @ada)) == ["W-01"]
      end

      # A To-Do that carries another step leaves this one listed.
      answers =
        held(
          [
            card("W-01", ["ada"], shown("widget", "check", ["ada"], "CH-02")),
            card("CH-01", ["ada"], shown("chore", "open", ["ada"]))
          ],
          [widget()],
          [chore()]
        )

      assert Enum.sort(ids(Pages.render({:assigned, "ada"}, @m, answers, @ada))) ==
               ["CH-01", "W-01"]

      # A scope that leaves the To-Do out leaves the fact listed.
      answers =
        held(
          [
            card("W-01", ["ada"], step),
            card("CH-01", ["ada"], shown("chore", "open", ["ada"]))
          ],
          [widget()],
          [chore()]
        )

      scoped = Map.put(@ada, :scope, fn kind, _fact -> kind == "widget" end)
      assert ids(Pages.render({:assigned, "ada"}, @m, answers, scoped)) == ["W-01"]
    end
  end

  # The chore's page reads (`Pages.reads({:item, "chore", key})`), answered; and the page
  # of the widget it may carry a step of, as the session reads it next.
  defp chore_answers(chore_card), do: [%{"fact" => chore()}, %{"fact" => chore_card}]

  defp carried(widget_card),
    do:
      {{:item, "widget", "W-01"},
       [%{"fact" => widget()}, %{"facts" => [chore()]}, %{"fact" => widget_card}]}

  defp chore_page(
         widget_card,
         chore_card \\ card("CH-01", ["ada"], shown("chore", "open", ["ada"])),
         form \\ @ada
       ),
       do:
         Pages.render(
           {:item, "chore", "CH-01"},
           @m,
           chore_answers(chore_card),
           Map.put(form, :carried, carried(widget_card))
         )

  # Every action a page offers, wherever a block holds it.
  defp actions(%{blocks: blocks}), do: actions(blocks)
  defp actions(list) when is_list(list), do: Enum.flat_map(list, &actions/1)

  defp actions(%{} = map) do
    own = if is_binary(map["key"]) and (map["to"] || map["submit_to"]), do: [map], else: []
    own ++ (map |> Map.values() |> actions())
  end

  defp actions(_), do: []

  defp keys(page), do: page |> actions() |> Enum.map(& &1["key"]) |> Enum.uniq() |> Enum.sort()

  # The actions on the chore itself or its card (its own answers, Update, Delete, Hand to…).
  defp own_actions(page),
    do:
      Enum.filter(
        actions(page),
        &String.starts_with?(&1["to"] || "", ["/k/chore/CH-01/", "/k/card/C-CH-01/"])
      )

  describe "the To-Do's page" do
    test "names the fact it carries a step of, read after it" do
      assert Pages.carrier({:item, "chore", "CH-01"}, @m, chore_answers(nil)) ==
               {:item, "widget", "W-01"}

      # A fact whose own steps are carried carries none; a chore about nothing neither.
      assert Pages.carrier({:item, "widget", "W-01"}, @m, [%{"fact" => widget()}]) == nil
      loose = %{chore() | "links" => %{"card" => ["C-CH-01"]}}
      assert Pages.carrier({:item, "chore", "CH-01"}, @m, [%{"fact" => loose}]) == nil
    end

    test "while it carries the step: the To-Do, then the step's answers, each given on the fact" do
      page = chore_page(card("W-01", ["ada"], shown("widget", "check", ["ada"], "CH-01")))

      assert %{"type" => "header", "props" => %{"key" => "CH-01", "title" => "Check: Paint"}} =
               Enum.find(page.blocks, &(&1["id"] == "to_do"))

      texts = inspect(page.blocks)
      assert texts =~ "Check the paint of W-01."

      by_key = Map.new(actions(page), &{&1["key"], &1})
      assert by_key["a"]["to"] == Pages.path({:answer, "widget", "W-01", "a"})
      assert by_key["f"]["to"] == Pages.path({:answer, "widget", "W-01", "f"})

      # Nothing of the To-Do's own while it carries the step: no answer (Done), no Update,
      # Delete or Hand to… (of it, or of its card).
      assert own_actions(page) == []

      # Its secondary menu neither; it has them once the step is not its own.
      more = fn widget_card ->
        Pages.render(
          {:more, "chore", "CH-01"},
          @m,
          chore_answers(card("CH-01", ["ada"], shown("chore", "open", ["ada"]))),
          Map.put(@ada, :carried, carried(widget_card))
        )
      end

      assert own_actions(more.(card("W-01", ["ada"], shown("widget", "check", ["ada"], "CH-01")))) ==
               []

      assert own_actions(more.(card("W-01", ["ada"], shown("widget", "check", ["ada"])))) != []
    end

    test "the same answers as the fact's own page, on the same keys and routes" do
      widget_card = card("W-01", ["ada"], shown("widget", "check", ["ada"], "CH-01"))
      {_route, answers} = carried(widget_card)
      own = Pages.render({:item, "widget", "W-01"}, @m, answers, @ada)
      step = chore_page(widget_card)

      answers_of = fn page ->
        for a <- actions(page),
            String.contains?(a["to"] || "", "/answer/"),
            uniq: true,
            do: {a["key"], a["to"]}
      end

      assert Enum.sort(answers_of.(step)) == Enum.sort(answers_of.(own))
      assert answers_of.(own) != []
    end

    test "sent back, the step is reworked from the To-Do: Propose again, on the fact" do
      page = chore_page(card("W-01", ["ada"], shown("widget", "rework", ["ada"], "CH-01")))
      by_key = Map.new(actions(page), &{&1["key"], &1})
      assert by_key["p"]["to"] == Pages.path({:answer, "widget", "W-01", "p"})
      refute Map.has_key?(by_key, "a")
      refute Map.has_key?(by_key, "x")
    end

    test "once the step is no longer its To-Do's, the To-Do is itself again" do
      for widget_card <- [
            card("W-01", ["ada"], shown("widget", "check", ["ada"])),
            card("W-01", ["ada"], shown("widget", "check", ["ada"], "CH-09"))
          ] do
        page = chore_page(widget_card)
        assert Enum.sort(for(a <- own_actions(page), uniq: true, do: a["key"])) == ~w(d h u x)
        refute "a" in keys(page)
      end

      # Without the fact's page read (no carrier) the same.
      page =
        Pages.render(
          {:item, "chore", "CH-01"},
          @m,
          chore_answers(card("CH-01", ["ada"], shown("chore", "open", ["ada"]))),
          @ada
        )

      assert "x" in keys(page)
    end

    test "someone else sees what the step is, and neither its answers nor the To-Do's" do
      page =
        chore_page(
          card("W-01", ["ada"], shown("widget", "check", ["ada"], "CH-01")),
          card("CH-01", ["ada"], shown("chore", "open", ["ada"])),
          %{by: "bob", by_kind: "member"}
        )

      assert Enum.find(page.blocks, &(&1["id"] == "to_do"))
      refute Enum.any?(keys(page), &(&1 in ["a", "f", "x"]))
    end
  end
end
