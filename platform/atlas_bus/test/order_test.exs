defmodule AtlasBus.OrderTest do
  use ExUnit.Case, async: true

  alias AtlasBus.Order

  defp fact(key, order, finished \\ false),
    do: %{"key" => key, "order" => order, "finished" => finished}

  test "facts at the same step wait for none of each other" do
    siblings = [fact("X-1", 1), fact("X-2", 1), fact("X-3", 1)]
    assert for(%{"key" => k} <- siblings, do: Order.waiting_for(k, siblings)) == [nil, nil, nil]
  end

  test "a higher step waits until every lower one is finished, the lowest named first" do
    siblings = [fact("X-10", 1), fact("X-9", 1), fact("X-3", 2), fact("X-4", 2)]
    assert Order.waiting_for("X-3", siblings) == "X-9"
    assert Order.waiting_for("X-4", siblings) == "X-9"

    one_done = [fact("X-10", 1), fact("X-9", 1, true), fact("X-3", 2)]
    assert Order.waiting_for("X-3", one_done) == "X-10"

    both_done = [fact("X-10", 1, true), fact("X-9", 1, true), fact("X-3", 2)]
    assert Order.waiting_for("X-3", both_done) == nil
  end

  test "distinct numbers are taken one at a time, lowest first" do
    siblings = [fact("X-1", 1), fact("X-2", 2), fact("X-3", 3)]
    assert Enum.map(~w(X-1 X-2 X-3), &Order.waiting_for(&1, siblings)) == [nil, "X-1", "X-1"]

    first_done = [fact("X-1", 1, true), fact("X-2", 2), fact("X-3", 3)]
    assert Enum.map(~w(X-1 X-2 X-3), &Order.waiting_for(&1, first_done)) == [nil, nil, "X-2"]
  end

  test "a fact without a number never waits and is never waited for" do
    siblings = [fact("X-1", nil), fact("X-2", 1), fact("X-3", 2)]
    assert Order.waiting_for("X-1", siblings) == nil
    assert Order.waiting_for("X-2", siblings) == nil
    assert Order.waiting_for("X-3", siblings) == "X-2"
    assert Order.waiting_for("X-4", siblings) == nil
  end
end
