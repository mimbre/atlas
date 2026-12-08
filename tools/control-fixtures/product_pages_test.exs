# From products/software_factory: MIX_ENV=test mix run --no-start ../../tools/control-fixtures/product_pages_test.exs
Code.require_file("product_pages.exs", __DIR__)
ExUnit.start()

defmodule ControlFixtures.ProductPagesTest do
  use ExUnit.Case, async: false

  test "product BFF renders synthetic decisions, scenes, instructions and lists for both surfaces" do
    pages = ControlFixtures.ProductPages.build!()
    offer =
      __DIR__
      |> Path.join("../../products/software_factory/e2e/fixtures/decision-options.json")
      |> File.read!()
      |> JSON.decode!()
    tabs = [
      %{"id" => "decision", "label" => "Decisions", "to" => "/k/decision", "section" => "work"},
      %{"id" => "scene", "label" => "Scenes", "to" => "/k/scene", "section" => "work"},
      %{"id" => "instruction", "label" => "Instructions", "to" => "/k/instruction", "section" => "work"}
    ]

    for {path, title} <- [
          {"/k/decision/D-7", offer["question"]},
          {"/k/scene/SC-1", "Make examples easy to inspect"},
          {"/k/instruction/IN-12", "Prepare the local examples"}
        ] do
      page = Map.fetch!(pages, path)
      assert Enum.any?(page["blocks"], &(get_in(&1, ["props", "title"]) == title))
      assert :ok = AtlasControl.Backend.Markup.check(Enum.map(page["blocks"], & &1["id"]), page["markup"])
      assert {:ok, projected} = AtlasControl.Console.project(page, tabs)
      assert {:ok, _} = AtlasBFFContract.Console.compile(projected)
    end

    for path <- ["/k/decision", "/k/scene", "/k/instruction", "/k/issue"] do
      assert Enum.any?(pages[path]["blocks"], &(&1["type"] == "list"))
    end

    rows = for %{"type" => "list", "props" => %{"rows" => rows}} <- pages["/"]["blocks"],
               row <- rows, do: row
    assert Enum.any?(rows, &(&1["unread"] == true))
    assert Enum.any?(rows, &(&1["unread"] == false))
    for path <- ["/k/decision", "/k/scene", "/k/instruction"],
        %{"type" => "list", "props" => %{"rows" => rows}} <- pages[path]["blocks"],
        row <- rows do
      refute Map.has_key?(row, "unread")
    end

    assert Enum.any?(pages["/k/instruction/IN-12"]["blocks"], &(&1["type"] == "instruction"))
    options = for %{"type" => "option", "props" => props} <- pages["/k/decision/D-7"]["blocks"], do: props["text"]
    assert Enum.sort(options) == Enum.sort(Enum.map(offer["options"], & &1["text"]))
  end
end
