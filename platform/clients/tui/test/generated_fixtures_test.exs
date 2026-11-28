defmodule AtlasTui.GeneratedFixturesTest do
  use ExUnit.Case, async: true

  alias AtlasBFF.Targets.FixtureCoverage
  alias AtlasTui.Blocks

  test "every path-local generated block variant survives the TUI decoder" do
    schema = AtlasBFFContract.Contract.__schema__()

    for block <- schema.blocks do
      count =
        schema
        |> FixtureCoverage.stream(:block, block.name)
        |> Enum.reduce(0, fn sample, count ->
          sample = sample |> JSON.encode!() |> JSON.decode!()
          decoded = Blocks.decode(sample)
          refute match?(%Blocks.Fallback{}, decoded), inspect({block.name, sample})
          assert plain(decoded) == sample["props"], inspect({block.name, sample})
          count + 1
        end)

      assert count > 0, "no fixtures for #{block.name}"
    end
  end

  test "every generated markup variant survives the TUI page decoder" do
    schema = AtlasBFFContract.Contract.__schema__()

    for markup <- schema.markup do
      count =
        schema
        |> FixtureCoverage.stream(:markup, markup.name)
        |> Enum.reduce(0, fn sample, count ->
          sample = sample |> JSON.encode!() |> JSON.decode!()

          page = %{
            "blocks" => [%{"id" => "b1", "type" => "unknown", "props" => %{}}],
            "markup" => [sample]
          }

          {_, _, [decoded]} = Blocks.view_model(page)
          assert plain(decoded["value"]) == sample["props"], inspect({markup.name, sample})
          count + 1
        end)

      assert count > 0, "no fixtures for #{markup.name}"
    end
  end

  test "the actual TUI view renders generated Markdown and plain text specimens" do
    [{"fixtures.json", body}, {"coverage.json", _}] =
      AtlasBFF.Targets.Fixtures.files(AtlasBFFContract.Contract.__schema__())

    text = Enum.find(JSON.decode!(body)["fixtures"]["blocks"], &(&1["name"] == "text"))

    for syntax <- ["plain", "markdown"] do
      sample =
        AtlasBFF.Targets.FixtureVariants.combine(text, ["syntax"], %{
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
