defmodule AtlasControl.Backend.FixtureCoverageTest do
  use ExUnit.Case, async: true

  alias AtlasControl.Backend.Targets.Fixtures.Coverage, as: FixtureCoverage

  test "nested presence and representatives reach collection members" do
    field = fn name, type, required, options ->
      Map.merge(%{name: name, type: type, required: required}, options)
    end

    origin = %{
      name: :origin,
      fields: [
        field.(:since, :string, false, %{}),
        field.(:by, :string, false, %{})
      ]
    }

    leaf = %{
      name: :leaf,
      fields: [
        field.(:body, :string, true, %{intent: :body}),
        field.(:syntax, :string, false, %{}),
        field.(:flag, :boolean, false, %{}),
        field.(:number, :integer, false, %{}),
        field.(:origin, :origin, false, %{})
      ]
    }

    block = %{
      name: :sample,
      fields: [
        field.(:items, {:list, :leaf}, true, %{}),
        field.(:other, :string, false, %{})
      ]
    }

    schema = %{blocks: [block], markup: [], models: [leaf, origin]}
    samples = schema |> FixtureCoverage.stream(:block, :sample) |> Enum.map(& &1["props"])

    assert MapSet.new(Enum.map(samples, &Map.has_key?(&1, "other"))) == MapSet.new([true, false])
    assert MapSet.new(Enum.map(samples, &length(&1["items"]))) == MapSet.new([0, 1, 3])

    members = for %{"items" => [member]} <- samples, do: member
    assert Enum.any?(members, &(not Map.has_key?(&1, "syntax")))
    assert Enum.any?(members, &Map.has_key?(&1, "origin"))

    assert MapSet.new(for %{"syntax" => syntax} <- members, do: syntax) ==
             MapSet.new(~w(plain markdown))

    assert members |> Enum.map(& &1["body"]) |> Enum.uniq() |> length() == 3
  end

  test "primitive representatives and nested empty collections reach every position" do
    fields = [
      %{name: :words, type: {:list, :string}, required: true, intent: :body},
      %{name: :flags, type: {:map, :boolean}, required: true},
      %{name: :matrix, type: {:list, {:list, :integer}}, required: true}
    ]

    schema = %{blocks: [%{name: :sample, fields: fields}], markup: [], models: []}
    samples = schema |> FixtureCoverage.stream(:block, :sample) |> Enum.map(& &1["props"])
    words = Enum.filter(samples, &(length(&1["words"]) == 3))
    flags = Enum.filter(samples, &(map_size(&1["flags"]) == 3))
    assert Enum.any?(samples, &(&1["matrix"] == [[]]))

    for index <- 0..2 do
      assert words |> Enum.map(&Enum.at(&1["words"], index)) |> Enum.uniq() |> length() == 3

      assert MapSet.new(flags, &Map.fetch!(&1["flags"], "key#{index + 1}")) ==
               MapSet.new([true, false])
    end
  end
end
