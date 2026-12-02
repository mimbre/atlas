defmodule AtlasControl.Session.Hints do
  @moduledoc false

  alias AtlasControl.Freshness.Affected
  alias AtlasControl.Freshness.Batch
  alias AtlasControl.Freshness.ReadSet
  alias AtlasControl.Freshness.Recent
  alias AtlasControl.Pages
  alias AtlasControl.Session.Client
  alias AtlasControl.Session.Delivery
  alias AtlasControl.Session.Identity
  alias AtlasControl.Session.Reads
  alias AtlasControl.Session.Routing

  # What Facts answers with how far it is: its position alone.
  @position "_position"

  # A page off screen that can be read again as it is: none that holds what is typed or
  # what the session only has while on it.
  defp pushable?(%{route: route}) do
    not Pages.form?(route) and
      not match?({tag, _, _} when tag in [:worker_page, :machine_page, :fault], route) and
      not match?({tag, _} when tag in [:faults], route) and
      not match?({:unavailable, _, _}, route) and route != :unknown
  end

  # Whether the page on screen, `route`, is to be read again at a reconcile: `:current`
  # (it is as Facts has it: Facts is not past what the session has seen, and no value on
  # it changed by time since), `:timed` (a value changed by time alone) or `:missed`
  # (Facts is past it, the page was read at no position, or it says nothing of what it
  # depended on). Only the first asks Facts anything: its position.
  @doc false
  def reconcile(state, route) do
    entry = route == state.route && Recent.get(state.recent, Routing.current_path(route))

    cond do
      not (is_map(entry) and entry.route == route and pushable?(entry)) -> :missed
      not is_integer(entry.as_of) -> :missed
      due?(entry.until) -> :timed
      past?(Reads.ask(@position, %{}), state.seen) -> :missed
      true -> :current
    end
  end

  defp past?(%{"position" => position}, seen) when is_integer(position), do: position > seen

  defp past?(_answer, _seen), do: true

  defp due?(nil), do: false

  defp due?(until) do
    case DateTime.from_iso8601(until) do
      {:ok, at, _} -> DateTime.compare(DateTime.utc_now(), at) != :lt
      _ -> true
    end
  end

  # Facts is past what the session saw: a hint may have been lost, so what it would have
  # said is found again, the kind of fact the client is and the header's count too.
  @doc false
  def missed(state) do
    state = put_in(state.count.set, nil)
    %{state | by_kind: Identity.known_kind(state, Identity.actor_kind(state)), tab_counts: %{}}
  end

  # The hints collected so far, handled at once: each page they made stale is read once.
  # The page on screen is sent again (a form gets a notice); up to `@pushes` other recent
  # pages are pushed, the most recently viewed first; the other stale ones are forgotten,
  # and read when they are opened again.
  @doc false
  def flush(state) do
    state = cancel_flush(state)
    {hints, batch} = Batch.take(state.batch)
    state = %{state | batch: batch}

    if hints == [] do
      state
    else
      changes = Batch.changes(hints)
      position = Batch.position(hints)
      {state, count?} = stale_count(state, changes)
      state = stale_tab_counts(state, changes)
      {state, kind?} = Identity.client_kind(state, changes)
      screen = Routing.current_path(state.route)
      stale = Affected.affected(state.recent, changes)
      state = screen(state, screen, kind? or screen in stale, count? or kind?, changes, position)

      {pushed, dropped} =
        stale
        |> List.delete(screen)
        |> Enum.split_with(&pushable?(Recent.get(state.recent, &1)))
        |> then(fn {pushable, unpushable} ->
          {first, rest} = Enum.split(pushable, Delivery.pushes())
          {first, rest ++ unpushable}
        end)

      state = Enum.reduce(pushed, state, &Delivery.push(&2, &1, position))
      %{state | recent: Recent.drop(state.recent, dropped)}
    end
  end

  # The page on screen after hints: sent again when what it, or its header's count,
  # depended on changed; a form only says so.
  defp screen(state, _path, false, false, _changes, _position), do: state

  defp screen(state, path, stale?, _count?, changes, position) do
    if Pages.form?(state.route) do
      entry = Recent.get(state.recent, path)

      case stale? && entry && Affected.first(entry.deps, entry.as_of, changes) do
        {at, change} ->
          Client.notice(state, "info", "#{change["key"]} was changed elsewhere (position #{at}).")

        _ ->
          state
      end
    else
      Delivery.show(state, state.route, "hint", position)
    end
  end

  # The header's count, made due when what it was read from changed: `{state, changed?}`.
  @doc false
  def stale_count(%{count: %{set: %ReadSet{} = set}} = state, changes) do
    if Affected.stale?(set.deps, set.as_of, changes),
      do: {put_in(state.count.set, nil), true},
      else: {state, false}
  end

  def stale_count(state, _changes), do: {state, false}

  defp stale_tab_counts(state, changes) do
    fresh =
      for {_to, %{set: set}} = entry <- state.tab_counts,
          not Affected.stale?(set.deps, set.as_of, changes),
          into: %{},
          do: entry

    %{state | tab_counts: fresh}
  end

  @doc false
  def cancel_flush(%{flush_timer: nil} = state), do: state

  def cancel_flush(state) do
    Process.cancel_timer(state.flush_timer)
    %{state | flush_timer: nil}
  end

  @doc false
  def batch_timing,
    do: [
      quiet: Application.get_env(:atlas_control, :batch_quiet_ms, 20),
      most: Application.get_env(:atlas_control, :batch_most_ms, 100)
    ]
end
