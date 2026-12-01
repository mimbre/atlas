defmodule AtlasControl.InboxMembershipTest do
  use ExUnit.Case, async: true

  alias AtlasControl.{InboxMembership, Pages, Shop}

  @catalog InboxMembership.catalog(Shop.Supervised)

  defp fact(key, links \\ %{}), do: %{"key" => key, "values" => %{}, "links" => links}

  defp widget(key, owners, supervisor, waiting \\ nil) do
    span = hd(Pages.WorkScreens.open_for_you_rule(@catalog).spans)

    fact(key, %{"checked_by" => owners})
    |> Map.put("presentation", %{
      "flow" => span.subflow,
      "state" => hd(span.states),
      "status" => "active",
      "supervisor" => supervisor,
      "waiting_for" => waiting,
      "actionable" => true
    })
  end

  defp reader(data) do
    fn reads ->
      {:ok,
       for {kind, query} <- reads do
         facts = Map.get(data, kind, [])

         facts =
           case query["linked"] do
             linked when is_map(linked) ->
               Enum.filter(facts, fn fact ->
                 Enum.all?(linked, fn {relation, key} ->
                   key in (get_in(fact, ["links", relation]) || [])
                 end)
               end)

             _ ->
               facts
           end

         %{"facts" => facts}
       end}
    end
  end

  test "snapshots follow the pages through waiting, unblocking, assignment and re-entry" do
    viewers = [fact("ada"), fact("bob")]
    first = widget("W-1", ["ada"], [])
    waiting = widget("W-2", [], [], "W-1")
    data = %{"member" => viewers, "widget" => [first, waiting]}

    assert {:ok, rows} = InboxMembership.snapshot(@catalog, reader(data))
    assert {"assigned", "widget", "W-1", "ada"} in rows
    assert {"open", "widget", "W-1", nil} in rows
    refute {"open", "widget", "W-2", nil} in rows

    supervised = widget("W-1", ["bob"], ["bob"])
    unblocked = widget("W-2", [], [])
    data = %{data | "widget" => [supervised, unblocked]}
    assert {:ok, rows} = InboxMembership.snapshot(@catalog, reader(data))
    refute {"assigned", "widget", "W-1", "ada"} in rows
    assert {"assigned", "widget", "W-1", "bob"} in rows
    assert {"supervised", "widget", "W-1", "bob"} in rows
    refute {"open", "widget", "W-1", nil} in rows
    assert {"open", "widget", "W-2", nil} in rows

    data = %{data | "widget" => [first, unblocked]}
    assert {:ok, rows} = InboxMembership.snapshot(@catalog, reader(data))
    assert {"assigned", "widget", "W-1", "ada"} in rows
    assert {"open", "widget", "W-1", nil} in rows
    refute {"supervised", "widget", "W-1", "bob"} in rows
  end

  test "component-presented work is identified by its subject, not the component" do
    catalog = InboxMembership.catalog(Shop.SupervisedOnCard)
    span = hd(Pages.WorkScreens.open_for_you_rule(catalog).spans)
    [{relation, _kind, spec}] = Pages.Kinds.components(catalog, "widget")
    card_key = Pages.Kinds.part_key(spec, "W-1")
    subject = fact("W-1", %{"checked_by" => ["ada"], relation => [card_key]})

    card =
      fact(card_key)
      |> Map.put("presentation", %{
        "flow" => span.subflow,
        "state" => hd(span.states),
        "status" => "active",
        "supervisor" => [],
        "actionable" => true
      })

    data = %{"member" => [fact("ada")], "widget" => [subject], "card" => [card]}
    assert {:ok, rows} = InboxMembership.snapshot(catalog, reader(data))
    assert {"open", "widget", "W-1", nil} in rows
    refute Enum.any?(rows, fn {_scope, _kind, key, _person} -> key == card_key end)
  end

  test "assignment targets outside the supervision relation are not treated as viewers" do
    relation = Pages.WorkScreens.assigned_rule(@catalog).relation
    catalog = update_in(@catalog, [:relations, relation, :to], &(&1 ++ ["machine"]))
    read = reader(%{"member" => [fact("ada")], "machine" => [fact("robot")]})

    assert {:ok, []} =
             InboxMembership.snapshot(catalog, fn reads ->
               refute Enum.any?(reads, fn {kind, _} -> kind == "machine" end)
               read.(reads)
             end)
  end

  test "failed or incomplete reads reject the snapshot instead of closing memberships" do
    for response <- [
          {:error, :unavailable},
          {:ok, []},
          {:ok, [%{"error" => "unavailable"}]},
          {:ok, [%{"facts" => [%{}]}]}
        ] do
      assert {:error, _} = InboxMembership.snapshot(@catalog, fn _ -> response end)
    end

    good = reader(%{"member" => [fact("ada")]})

    assert {:error, :unavailable} =
             InboxMembership.snapshot(@catalog, fn reads ->
               if reads == [{"member", %{}}], do: good.(reads), else: {:error, :unavailable}
             end)
  end

  test "an assignment-only profile cannot infer which target kind is human" do
    catalog = InboxMembership.catalog(Shop.Assigning)
    assert {:error, :missing_person_kind} = InboxMembership.snapshot(catalog, reader(%{}))
  end
end
