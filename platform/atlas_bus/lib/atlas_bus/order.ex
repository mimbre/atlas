defmodule AtlasBus.Order do
  @moduledoc """
  Work taken in steps (a selection's `order`, `%{"within", "by", "done"}`): the numbered
  facts under one parent, through the relation `within`, are picked up by the number
  field `by` of theirs, their step. A numbered fact waits while one with a lower number
  is not finished; facts with the same number are taken together, so distinct numbers
  are taken one at a time, lowest first. A fact without a number never waits and is
  never waited for, nor is one under no parent.

  A fact is finished once it is completed (the model's completion) or its latest run of
  the subflow completed in one of the `done` states (any final state when `done` is
  empty), as a count of the composition says: a fact without a run is not finished.

  Flow refuses a pickup of a waiting fact; Facts presents what it waits for; Control
  offers no Pick up for it.
  """

  @doc """
  The key of the fact `key` waits for, or nil: of the unfinished facts with a lower
  number than its own, the lowest (equal numbers by key, its number last: `X-9` before
  `X-10`). `siblings` are the facts under its parent (itself among them), each
  `%{"key", "order", "finished"}`.
  """
  def waiting_for(key, siblings) do
    case Enum.find(siblings, &(&1["key"] == key)) do
      %{"order" => own} when is_integer(own) ->
        siblings
        |> Enum.filter(&(is_integer(&1["order"]) and &1["order"] < own and not &1["finished"]))
        |> Enum.min_by(&rank/1, fn -> nil end)
        |> case do
          %{"key" => other} -> other
          nil -> nil
        end

      _ ->
        nil
    end
  end

  @doc """
  Whether a fact is finished for `order` in `flow`: `completed` (the model's completion of
  the fact), or its latest `run` (`flow`, `status`, `state`; or nil) completed in a `done`
  state.
  """
  def finished?(order, flow, run, completed) do
    done = order["done"] || []

    completed or
      (run != nil and run["flow"] == flow and run["status"] == "completed" and
         (done == [] or run["state"] in done))
  end

  defp rank(%{"key" => key, "order" => order}) do
    case Regex.run(~r/^(.*?)(\d+)$/, key) do
      [_, prefix, number] -> {order, prefix, String.to_integer(number), key}
      nil -> {order, key, -1, key}
    end
  end
end
