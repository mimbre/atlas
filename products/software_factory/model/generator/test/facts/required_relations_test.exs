defmodule RelaDSL.Facts.RequiredRelationsTest do
  use ExUnit.Case, async: true

  alias RelaDSL.Facts.Writes

  @description %{
    "entities" => %{"project" => %{"create" => %{"required_relations" => ["product", "program"]}}},
    "relations" => %{}
  }

  defp check(op, links) do
    lookup = %{"current" => fn -> %{"values" => %{}, "links" => %{}} end}

    Writes.check(
      @description,
      "project",
      %{"op" => op, "key" => "P-1", "links" => links},
      %{},
      lookup
    )
  end

  test "create requires every relation, but legacy records can still be changed" do
    assert {:refuse, ["a project requires product", "a project requires program"]} =
             check("create", %{})

    assert :ok = check("create", %{"product" => ["PD-1"], "program" => ["PG-1"]})
    assert :ok = check("change", %{})
    assert {:refuse, ["a project requires product"]} = check("change", %{"product" => []})
    assert :ok = check("change", %{"product" => ["PD-1"]})
  end
end
