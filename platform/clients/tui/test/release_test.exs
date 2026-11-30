defmodule AtlasTui.ReleaseTest do
  use ExUnit.Case, async: true
  alias AtlasTui.{Console, Model, Protocol, View}

  defp welcome(spec),
    do: %{"op" => "welcome", "env" => "test", "spec" => spec, "surface" => "console"}

  defp page(path),
    do: %{
      "op" => "page",
      "path" => path,
      "title" => "Widgets",
      "reason" => "open",
      "blocks" => [
        %{"id" => "widgets", "type" => "list", "props" => %{"rows" => [%{"label" => "First"}]}}
      ]
    }

  defp boot,
    do: %{
      "op" => "boot",
      "title" => "Atlas Console",
      "env" => "test",
      "spec" => Protocol.version(),
      "revision" => "rev1",
      "initial_to" => "/k/widget",
      "tabs" => [
        %{"id" => "widgets", "label" => "Widgets", "to" => "/k/widget", "section" => "work"}
      ]
    }

  defp screen(model), do: model |> View.render(160, 20, 5) |> View.plain()

  test "newer, older and absent versions leave the session usable" do
    for spec <- ["99.0.0", "0.1.0", nil] do
      assert {connected, []} = Console.receive(Model.new("test"), welcome(spec))
      assert connected.connected
      assert {connected, [{:send, %{"op" => "boot"}}]} = Console.receive(connected, page("/"))

      assert {connected, [{:send, %{"op" => "open", "to" => "/k/widget"}}]} =
               Console.receive(connected, boot())

      {connected, _} = Console.receive(connected, page("/k/widget"))
      assert screen(connected) =~ "First"
      if spec == "99.0.0", do: assert(screen(connected) =~ "some parts may look plain")
    end
  end

  test "a requested start page is opened once" do
    model = put_in(Model.new("test").console.start_to, "/k/widget/W1")
    {model, []} = Console.receive(model, welcome(Protocol.version()))
    {model, [{:send, %{"op" => "boot"}}]} = Console.receive(model, page("/"))
    {model, [{:send, %{"op" => "open", "to" => "/k/widget/W1"}}]} = Console.receive(model, boot())
    assert model.console.start_to == nil
  end

  test "a refusal still closes the session" do
    bye = %{"op" => "bye", "text" => "This is Control prod; it does not serve test."}
    assert {%{notice: %{text: text}, closed: true}, []} = Console.receive(Model.new("test"), bye)
    assert text == bye["text"]
  end
end
