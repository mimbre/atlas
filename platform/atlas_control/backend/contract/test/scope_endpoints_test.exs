defmodule AtlasBFFContract.ScopeEndpointsTest do
  use ExUnit.Case, async: true

  alias AtlasBFFContract.Console
  alias AtlasBFFContract.Wire.Control.Session.Protocol, as: Wire

  test "scope request and page reply carry the selected context" do
    request = Wire.request(:scope, %{to: "/work", product: "P", project: "J", program: "N"})

    assert {:ok, :scope, %{"to" => "/work", "product" => "P", "project" => "J", "program" => "N"}} =
             Wire.decode_request(request)

    assert {:ok, :scope, _} =
             Wire.decode_request(%{"op" => "scope", "to" => "/work", "product" => nil})

    assert {:invalid, _} = Wire.decode_request(%{"op" => "scope"})

    page =
      Wire.reply(:scope, :page, %{
        path: "/work",
        title: "Work",
        blocks: [],
        markup: [],
        scope: "Product"
      })

    assert {:ok, :page, %{"scope" => "Product"}} = Wire.decode_reply(:scope, page)

    notice = %{"op" => "notice", "tone" => "error", "text" => "Invalid or unavailable scope"}
    assert {:reply, %{name: :notice, effect: :progress}} = Wire.classify(:scope, notice)

    refused =
      Wire.reply(:scope, :refused, %{
        path: "/work",
        title: "Work",
        blocks: [],
        markup: [],
        scope: "Product",
        refused: ["Invalid or unavailable scope"]
      })

    assert {:ok, :refused, %{"scope" => "Product"}} = Wire.decode_reply(:scope, refused)
    assert {:reply, %{name: :refused, effect: :complete}} = Wire.classify(:scope, refused)
  end

  test "boot options and console vocabulary describe the picker" do
    options = [
      %{"key" => "P", "label" => "Product", "projects" => [%{"key" => "J", "label" => "Project"}]}
    ]

    shell =
      Wire.reply(:boot, :shell, %{
        title: "Atlas",
        env: "test",
        spec: "0.54.0",
        revision: "1",
        tabs: [],
        initial_to: "/work",
        scopes: options
      })

    assert {:ok, :shell, %{"scopes" => ^options}} = Wire.decode_reply(:boot, shell)
    assert "scope" in Console.contexts()
    assert Console.key?("Ctrl+P")

    for name <- ~w(scope_open scope_previous scope_next scope_choose scope_back) do
      assert Console.operation?(%{"name" => name})
    end
  end
end
