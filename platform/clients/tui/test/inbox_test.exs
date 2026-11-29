defmodule AtlasTui.InboxTest do
  use ExUnit.Case, async: true
  alias AtlasTui.Inbox

  defp entry(id, kind \\ "thing", key \\ "T-1", read \\ false) do
    %{"key" => id, "subject_kind" => kind, "subject_key" => key, "read" => read}
  end

  test "only the accepted snapshot's unread occurrences are marked after its interval" do
    {state, [{:request, id}]} = Inbox.visible(Inbox.new(), {"thing", "T-1"})

    entries = [
      entry("a"),
      entry("b"),
      entry("read", "thing", "T-1", true),
      entry("other", "thing", "T-2")
    ]

    {state, [{:timer, token}]} = Inbox.entries(state, %{"id" => id, "entries" => entries}, 10_000)
    assert {^state, []} = Inbox.visible(state, {"thing", "T-1"})
    assert {^state, []} = Inbox.elapsed(state, make_ref())
    assert {^state, []} = Inbox.elapsed(state, token, 11_999)
    {state, [{:viewed, "thing", "T-1", ["a", "b"]}]} = Inbox.elapsed(state, token, 12_000)
    assert {^state, []} = Inbox.elapsed(state, token)
  end

  test "hiding, switching and returning reject old snapshots and timers" do
    {first, [{:request, first_id}]} = Inbox.visible(Inbox.new(), {"thing", "T-1"})

    {first, [{:timer, token}]} =
      Inbox.entries(first, %{"id" => first_id, "entries" => [entry("a")]})

    {hidden, []} = Inbox.visible(first, nil)
    assert {^hidden, []} = Inbox.elapsed(hidden, token)
    {second, [{:request, second_id}]} = Inbox.visible(hidden, {"thing", "T-1"})
    assert first_id != second_id
    assert {^second, []} = Inbox.entries(second, %{"id" => first_id, "entries" => [entry("a")]})
    {other, [{:request, other_id}]} = Inbox.visible(second, {"thing", "T-2"})
    assert {^other, []} = Inbox.entries(other, %{"id" => second_id, "entries" => [entry("a")]})
    {other, []} = Inbox.entries(other, %{"id" => other_id, "entries" => [entry("a")]})
    assert {^other, []} = Inbox.elapsed(other, token)
  end

  test "unavailable snapshots do not mark anything" do
    {state, [{:request, id}]} = Inbox.visible(Inbox.new(), {"thing", "T-1"})
    {state, []} = Inbox.entries(state, %{"id" => id, "error" => "unavailable"})
    assert {^state, []} = Inbox.elapsed(state, make_ref())
  end
end
