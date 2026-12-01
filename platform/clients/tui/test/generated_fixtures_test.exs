defmodule AtlasTui.GeneratedFixturesTest do
  use ExUnit.Case, async: true

  alias AtlasControl.Backend.Targets.Fixtures
  alias AtlasControl.Backend.Targets.Fixtures.Variants, as: FixtureVariants
  alias AtlasTui.Blocks

  test "every generated block variant survives the TUI decoder" do
    schema = AtlasBFFContract.Contract.__schema__()
    fixtures = fixtures(schema)

    assert Enum.map(fixtures["blocks"], & &1["name"]) ==
             Enum.map(schema.blocks, &to_string(&1.name))

    for block <- fixtures["blocks"], variant <- block["variants"] do
      sample = variant["sample"]
      decoded = Blocks.decode(sample)
      refute match?(%Blocks.Fallback{}, decoded), inspect({block["name"], variant["case"]})
      assert plain(decoded) == sample["props"], inspect({block["name"], variant["case"]})
    end
  end

  test "every generated markup variant survives the TUI page decoder" do
    schema = AtlasBFFContract.Contract.__schema__()
    fixtures = fixtures(schema)

    assert Enum.map(fixtures["markup"], & &1["name"]) ==
             Enum.map(schema.markup, &to_string(&1.name))

    for markup <- fixtures["markup"], variant <- markup["variants"] do
      sample = variant["sample"]

      page = %{
        "blocks" => [%{"id" => "b1", "type" => "unknown", "props" => %{}}],
        "markup" => [sample]
      }

      {_, _, [decoded]} = Blocks.view_model(page)

      assert plain(decoded["value"]) == sample["props"],
             inspect({markup["name"], variant["case"]})
    end
  end

  test "the actual TUI view renders generated Markdown and plain text specimens" do
    text =
      Enum.find(
        fixtures(AtlasBFFContract.Contract.__schema__())["blocks"],
        &(&1["name"] == "text")
      )

    for syntax <- ["plain", "markdown"] do
      sample =
        FixtureVariants.combine(text, ["syntax"], %{
          "syntax" => syntax,
          "text" => "long"
        })["sample"]

      page = %{
        "op" => "page",
        "path" => "/k/example",
        "reason" => "open",
        "title" => "Example",
        "blocks" => [sample],
        "markup" => []
      }

      screen =
        page
        |> AtlasTui.ConsoleProjectionFixture.model()
        |> AtlasTui.View.render(100, 40, 5)
        |> AtlasTui.View.plain()

      assert screen =~ "An example heading"
      assert screen =~ "First item"
    end
  end

  defp fixtures(schema) do
    [{"fixtures.json", body}] = Fixtures.files(schema)
    JSON.decode!(body)["fixtures"]
  end

  defp plain(%_{} = struct) do
    struct
    |> Map.from_struct()
    |> Enum.reject(fn {_, value} -> is_nil(value) end)
    |> Map.new(fn {key, value} -> {Atom.to_string(key), plain(value)} end)
  end

  defp plain(map) when is_map(map), do: Map.new(map, fn {key, value} -> {key, plain(value)} end)
  defp plain(list) when is_list(list), do: Enum.map(list, &plain/1)
  defp plain(value), do: value
end
