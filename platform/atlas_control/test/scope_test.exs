defmodule AtlasControl.ScopeTest do
  use ExUnit.Case, async: true

  alias AtlasControl.Scope

  defp relation(name, from, to), do: %{name: name, from: [from], to: [to]}

  defp fact(key, name, links \\ %{}),
    do: %{"key" => key, "values" => %{"name" => name}, "links" => links}

  defp model do
    relations = [
      relation("project_of", "project", "product"),
      relation("initiated_by", "project", "program"),
      relation("in_project", "shop", "project"),
      relation("in_shop", "order", "shop"),
      relation("decision_for_project", "decision", "project"),
      relation("decision_for_product", "decision", "product"),
      relation("repository_of", "repository", "product"),
      relation("release_of", "release", "repository")
    ]

    %{
      scope: %{
        "product" => "product",
        "project" => "project",
        "program" => "program",
        "through" => Enum.map(relations, & &1.name)
      },
      relations: Map.new(relations, &{&1.name, &1})
    }
  end

  defp answers(model) do
    data = %{
      "product" => [fact("p1", "Alpha"), fact("p2", "Beta")],
      "program" => [fact("g1", "Program")],
      "project" => [fact("j1", "Project", %{"project_of" => ["p1"], "initiated_by" => ["g1"]})],
      "shop" => [fact("s1", "Shop", %{"in_project" => ["j1"]})],
      "repository" => [fact("r1", "Repository", %{"repository_of" => ["p1"]})]
    }

    for {kind, _} <- Scope.reads(model),
        do: %{"facts" => Map.get(data, kind, []), "position" => 1}
  end

  test "options use actual project ownership and reject mismatched or unknown selections" do
    model = model()
    answers = answers(model)

    by_kind = Map.new(Enum.zip(Enum.map(Scope.reads(model), &elem(&1, 0)), answers))

    assert {:ok, option_answers} =
             Scope.fetch_options(model, fn "_page", %{"reads" => reads} ->
               assert Enum.map(reads, &hd/1) == ["product", "project"]
               %{"answers" => Enum.map(reads, fn [kind, _] -> by_kind[kind] end)}
             end)

    assert Scope.options(model, option_answers) == [
             %{
               "key" => "p1",
               "label" => "Alpha",
               "projects" => [%{"key" => "j1", "label" => "Project"}]
             },
             %{"key" => "p2", "label" => "Beta", "projects" => []}
           ]

    assert {:error, _} = Scope.resolve(model, answers, %{"product" => "p2", "project" => "j1"})
    assert {:error, _} = Scope.resolve(model, answers, %{"project" => "j1"})
    assert {:error, _} = Scope.resolve(model, answers, %{"program" => "missing"})

    assert {:ok, %{label: "Alpha › Project › Program"}} =
             Scope.resolve(model, answers, %{
               "product" => "p1",
               "project" => "j1",
               "program" => "g1"
             })
  end

  test "filters follow project and program ancestry, decision relations, and release repositories" do
    model = model()
    answers = answers(model)
    {:ok, scoped} = Scope.resolve(model, answers, %{"product" => "p1"})
    keep = Scope.predicate(model, scoped, answers)
    assert keep.("order", fact("o1", "Order", %{"in_shop" => ["s1"]}))
    assert keep.("decision", fact("d1", "Decision", %{"decision_for_project" => ["j1"]}))
    assert keep.("decision", fact("d2", "Decision", %{"decision_for_product" => ["p1"]}))
    assert keep.("release", fact("v1", "Release", %{"release_of" => ["r1"]}))
    refute keep.("order", fact("o2", "Unscoped"))
    refute keep.("order", fact("o3", "Broken", %{"in_shop" => ["missing"]}))
    {:ok, program} = Scope.resolve(model, answers, %{"program" => "g1"})
    program_keep = Scope.predicate(model, program, answers)
    assert program_keep.("order", fact("o1", "Order", %{"in_shop" => ["s1"]}))
    refute program_keep.("release", fact("v1", "Release", %{"release_of" => ["r1"]}))
  end

  test "option reads include intermediate ancestry kinds but not unrelated kinds" do
    model = model()
    bridge = relation("via_group", "project", "group")
    owner = relation("group_product", "group", "product")
    model = put_in(model.relations["via_group"], bridge)
    model = put_in(model.relations["group_product"], owner)
    model = update_in(model.scope["through"], &(&1 ++ ["via_group", "group_product"]))

    assert {:ok, answers} =
             Scope.fetch_options(model, fn "_page", %{"reads" => reads} ->
               assert Enum.map(reads, &hd/1) == ["group", "product", "project"]

               data = %{
                 "group" => [fact("g1", "Group", %{"group_product" => ["p1"]})],
                 "product" => [fact("p1", "Product")],
                 "project" => [fact("j1", "Project", %{"via_group" => ["g1"]})]
               }

               %{"answers" => Enum.map(reads, fn [kind, _] -> %{"facts" => data[kind]} end)}
             end)

    assert [%{"projects" => [%{"key" => "j1"}]}] = Scope.options(model, answers)
  end

  test "failed scope reads refuse rather than inventing empty options" do
    assert {:error, _} = Scope.fetch(model(), fn _, _ -> %{"error" => "offline"} end)
    assert {:error, _} = Scope.fetch_options(model(), fn _, _ -> %{"error" => "offline"} end)
    assert {:error, _} = Scope.fetch_options(model(), fn _, _ -> %{"answers" => []} end)
  end
end
