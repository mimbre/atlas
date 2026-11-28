defmodule AtlasBFF.FixtureCoverageTest do
  use ExUnit.Case, async: true

  alias AtlasBFF.Targets.FixtureCoverage

  test "all nested masks and representatives reach every collection slot" do
    field = fn name, type, required, options ->
      Map.merge(%{name: name, type: type, required: required}, options)
    end

    leaf = %{
      name: :leaf,
      fields: [
        field.(:body, :string, true, %{intent: :body}),
        field.(:syntax, :string, false, %{}),
        field.(:flag, :boolean, false, %{}),
        field.(:number, :integer, false, %{})
      ]
    }

    block = %{
      name: :sample,
      fields: [
        field.(:items, {:list, :leaf}, true, %{}),
        field.(:other, :string, false, %{})
      ]
    }

    schema = %{blocks: [block], markup: [], models: [leaf]}
    samples = schema |> FixtureCoverage.stream(:block, :sample) |> Enum.map(& &1["props"])

    assert MapSet.new(Enum.map(samples, &Map.has_key?(&1, "other"))) == MapSet.new([true, false])
    assert MapSet.new(Enum.map(samples, &length(&1["items"]))) == MapSet.new([0, 1, 3])

    for {size, index} <- [{1, 0}, {3, 0}, {3, 1}, {3, 2}] do
      members = for %{"items" => items} <- samples, length(items) == size, do: Enum.at(items, index)
      masks = MapSet.new(members, &Map.take(&1, ~w(syntax flag number)) |> Map.keys() |> Enum.sort())
      assert MapSet.size(masks) == 8
      assert MapSet.new(for %{"syntax" => syntax} <- members, do: syntax) == MapSet.new(~w(plain markdown))
      assert MapSet.new(for %{"flag" => flag} <- members, do: flag) == MapSet.new([false, true])
      assert MapSet.new(for %{"number" => number} <- members, do: number) == MapSet.new([0, 1])
      assert members |> Enum.map(& &1["body"]) |> Enum.uniq() |> length() == 3
    end
  end

  test "recursive paths fail rather than silently truncating" do
    field = %{name: :next, type: :node, required: false}
    schema = %{blocks: [], markup: [], models: [%{name: :node, fields: [field]}]}
    assert_raise ArgumentError, ~r/recursive/, fn ->
      schema |> FixtureCoverage.stream(:model, :node) |> Enum.to_list()
    end
  end
end
