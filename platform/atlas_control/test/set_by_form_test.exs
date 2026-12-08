defmodule AtlasControl.SetByFormTest.Tally do
  @moduledoc "A tally: a field Flow or a migration writes, one Flow alone writes, one a change sets."
  use RelaDSL

  entity :tally, label: "Tally", plural: "tallies", id_type: :manual, id_prefix: "T-" do
    icon(:widget)
    field(:title, :string, required: true)
    field(:mark, :string, set_by: [:flow, :migration])
    field(:tick, :string, set_by: [:flow])
    field(:closed, :boolean, default: false)
    primary(:title)
    create(ask: [:title], id: [prefix: "T-", digits: 2])
  end
end

defmodule AtlasControl.SetByFormTest.Shop do
  @moduledoc false
  use AtlasControl.Shop.Composition,
    name: "shop-set-by",
    concepts: [AtlasControl.SetByFormTest.Tally]
end

defmodule AtlasControl.SetByFormTest do
  use ExUnit.Case, async: true

  alias AtlasControl.Pages

  @m AtlasControl.Model.catalog(AtlasControl.SetByFormTest.Shop)

  defp inputs(route, answers, by) do
    form = if by, do: %{by: by}, else: %{}
    %{blocks: [%{"props" => props}]} = Pages.render(route, @m, answers, form)
    for input <- props["inputs"], input["kind"] != "readonly", do: input["name"]
  end

  defp changeable(by) do
    fact = %{"key" => "T-01", "values" => %{"title" => "One", "mark" => "x"}, "version" => "v1"}
    inputs({:edit, "tally", "T-01"}, [%{"fact" => fact}], by)
  end

  test "a migration's change form offers a field the model leaves to a migration" do
    assert "mark" in changeable("migration")
    refute "tick" in changeable("migration")
  end

  test "anyone else's change form offers no field the model leaves to a writer" do
    for by <- ["ada", "agent", nil] do
      refute "mark" in changeable(by)
      refute "tick" in changeable(by)
    end
  end

  test "a migration's create carries every field a change sets and those left to it" do
    raw = %{"title" => "One", "closed" => "true", "mark" => "x", "tick" => "y"}

    assert Pages.Forms.create_values(@m, "tally", raw, "migration") ==
             %{"title" => "One", "closed" => true, "mark" => "x"}

    assert Enum.sort(inputs({:new, "tally"}, [], "migration")) == ["closed", "mark", "title"]
  end

  test "anyone else's create carries only what the create rule asks" do
    raw = %{"title" => "One", "closed" => "true", "mark" => "x"}

    for by <- ["ada", "agent", nil] do
      assert Pages.Forms.create_values(@m, "tally", raw, by) == %{"title" => "One"}
      assert inputs({:new, "tally"}, [], by) == ["title"]
    end
  end
end
