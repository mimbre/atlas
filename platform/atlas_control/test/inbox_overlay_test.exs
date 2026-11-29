defmodule AtlasControl.InboxOverlayTest do
  use ExUnit.Case, async: true

  alias AtlasControl.InboxOverlay

  defp row(key), do: %{"label" => key, "to" => "/k/widget/" <> key}

  defp entry(key, occurrence, at, read, scope \\ "assigned") do
    %{
      "scope" => scope,
      "subject_kind" => "widget",
      "subject_key" => key,
      "key" => occurrence,
      "started_at" => at,
      "read" => read
    }
  end

  test "only current rows receive read state and known rows sort newest first" do
    page = %{
      "blocks" => [%{"type" => "list", "props" => %{"rows" => Enum.map(~w(W-1 W-X W-2), &row/1)}}]
    }

    entries = [
      entry("W-1", "O-1", "2026-11-01T00:00:00Z", false),
      entry("W-2", "O-2", "2026-11-02T00:00:00Z", true),
      entry("W-3", "O-3", "2026-11-03T00:00:00Z", false),
      entry("W-1", "O-4", "2026-11-04T00:00:00Z", false, "open")
    ]

    result = InboxOverlay.apply(page, "assigned", %{"entries" => entries})
    assert [newer, unknown, older] = get_in(result, ["blocks", Access.at(0), "props", "rows"])
    assert newer["label"] == "W-2" and newer["unread"] == false
    assert unknown == row("W-X")
    assert older["label"] == "W-1" and older["unread"] == true
  end

  test "error or malformed evidence never fabricates read state" do
    page = %{"blocks" => [%{"type" => "list", "props" => %{"rows" => [row("W-1")]}}]}
    assert InboxOverlay.apply(page, "open", %{"error" => "unavailable"}) == page
    bad = entry("W-1", "O-1", 42, false, "open")
    assert InboxOverlay.apply(page, "open", %{"entries" => [bad]}) == page
  end
end
