defmodule AtlasBFFContract.InboxEndpointsTest do
  use ExUnit.Case, async: true

  alias AtlasBFFContract.Wire.Control.Session.Protocol, as: Wire

  @schema AtlasBFFContract.Contract.__schema__()
  @entry %{
    "key" => "O-1",
    "scope" => "open",
    "subject_kind" => "widget",
    "subject_key" => "W-1",
    "started_at" => "2026-11-29T10:00:00Z",
    "origin" => "transition",
    "read" => false,
    "environment" => "test",
    "active" => true
  }

  test "inbox operations have typed endpoints and matching payloads" do
    for name <- [:inbox_entries, :inbox_viewed] do
      assert %{wire: ^name, call: ^name} = Enum.find(@schema.endpoints, &(&1.name == name))
      assert %{name: ^name} = Enum.find(@schema.protocol, &(&1.name == name))
    end

    request = Wire.request(:inbox_entries, %{id: "read-1"})
    assert {:ok, :inbox_entries, %{"id" => "read-1"}} = Wire.decode_request(request)
    assert {:invalid, _} = Wire.decode_request(Map.delete(request, "id"))

    result = Wire.reply(:inbox_entries, :result, %{id: "read-1", entries: [@entry]})

    assert {:ok, :result, %{"id" => "read-1", "entries" => [@entry]}} =
             Wire.decode_reply(:inbox_entries, result)

    error = Wire.reply(:inbox_entries, :error, %{id: "read-1", error: "unavailable"})

    assert {:ok, :error, %{"id" => "read-1", "error" => "unavailable"}} =
             Wire.decode_reply(:inbox_entries, error)

    viewed = Wire.request(:inbox_viewed, %{kind: "widget", key: "W-1", occurrences: ["O-1"]})
    assert {:ok, :inbox_viewed, %{"occurrences" => ["O-1"]}} = Wire.decode_request(viewed)

    assert {:ok, :result, %{"result" => "stored"}} =
             Wire.decode_reply(
               :inbox_viewed,
               Wire.reply(:inbox_viewed, :result, %{result: "stored"})
             )
  end
end
