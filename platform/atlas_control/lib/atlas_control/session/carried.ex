defmodule AtlasControl.Session.Carried do
  @moduledoc """
  A fact that carries a step of another fact's work, as a To-Do Flow opens for a step of
  a decision's decide run does (`AtlasControl.Pages.carrier/3`, `carries?/3`): its page
  shows the step, read with it; and while it carries the step, it is Flow's: nothing of
  its own is changed, deleted, handed over or answered by a client. The step itself is
  answered on the fact it is a step of.
  """

  alias AtlasControl.Freshness.ReadSet
  alias AtlasControl.PageReads
  alias AtlasControl.Pages
  alias AtlasControl.Session.Reads

  @doc """
  The page of the fact whose step the fact of `route` may carry, read, as `answers` (the
  route's) name it: `{{route, answers}, read set}`; `{nil, nil}` when there is none.
  """
  def read(route, m, answers) do
    case Pages.carrier(route, m, answers) do
      nil ->
        {nil, nil}

      carrier ->
        carried = Reads.page_answers(carrier, m)
        {{carrier, carried}, ReadSet.of(PageReads.roles(carrier, m), carried, [])}
    end
  end

  @doc """
  The first read of a carried page (`read/3`'s) Facts did not answer, or nil: then whether
  the fact carries the step is unknown.
  """
  def failed({_carrier, answers}), do: Enum.find(answers, &match?(%{"error" => _}, &1))
  def failed(nil), do: nil

  # The submits on a fact that change it, its links (on it, or on a part of it: who it is
  # assigned to), or its run, or answer its own work.
  @guarded [
    :edit,
    :delete,
    :links,
    :set,
    :remove,
    :answer,
    :pick_up,
    :hand_over,
    :retry,
    :remove_item
  ]

  @doc """
  Why a submit on `route` is refused: the fact it acts on (or the fact whose part it
  acts on) carries a step of another fact's work, or whether it does could not be read;
  nil when it carries none.
  """
  def refusal(route, m) when is_tuple(route) and elem(route, 0) in @guarded do
    with {kind, key} <- subject(m, elem(route, 1), elem(route, 2)),
         true <- Pages.may_carry?(m, kind),
         item = {:item, kind, key},
         {{{:item, _, step}, _} = carried, _set} <- read(item, m, Reads.page_answers(item, m)) do
      cond do
        failed(carried) ->
          "Whether #{key} carries a step of #{step} could not be read: try again."

        Pages.carries?(m, key, carried) ->
          "#{key} carries a step of #{step}: Flow keeps #{key} and closes it when the step " <>
            "ends. Answer the step on #{key}'s page."

        true ->
          nil
      end
    else
      _ -> nil
    end
  end

  def refusal(_route, _m), do: nil

  # The fact a submit on `kind`/`key` acts on: the fact a part (a component, such as an
  # Assignment) belongs to, else itself; nil when that is unknown.
  defp subject(m, kind, key) when is_binary(kind) and is_binary(key) do
    if component?(m, kind) do
      with {:item, "_", owner} <- Pages.owner(m, kind, Reads.ask(kind, %{"key" => key})),
           {:item, owner_kind, ^owner} <- Pages.resolve({:item, "_", owner}, m) do
        {owner_kind, owner}
      else
        _ -> {kind, key}
      end
    else
      {kind, key}
    end
  end

  defp subject(_m, _kind, _key), do: nil

  defp component?(m, kind),
    do: Enum.any?(Pages.Kinds.relations(m), &(is_map(&1.component) and kind in &1.to))
end
