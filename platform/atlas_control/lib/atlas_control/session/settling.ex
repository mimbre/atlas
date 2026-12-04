defmodule AtlasControl.Session.Settling do
  @moduledoc false

  alias AtlasBus.Envelope
  alias AtlasControl.Freshness.Batch
  alias AtlasControl.Freshness.Marks
  alias AtlasControl.Session.Client
  alias AtlasControl.Session.Delivery
  alias AtlasControl.Session.Hints

  # Who answers how far Flow has settled (`_settled`).
  @flow "flow"

  # Wait for Flow to have settled past `position`, at most `budget` ms; then show the
  # stored page (`stored`), if any, and handle the hints collected meanwhile. A wait still
  # running gives way: a stored page it held is not shown, its notice is.
  @doc false
  def settle(state, position, budget, stored) do
    state =
      case state.settling do
        nil ->
          state

        old ->
          Process.cancel_timer(old.timer)
          state = %{state | settling: nil}
          if old.stored, do: Client.notice(state, "ok", old.stored.text), else: state
      end

    envelope = %{Envelope.new("request", "_settled") | address: @flow}
    _ = AtlasBus.send(envelope, %{"position" => position})
    ref = make_ref()
    timer = AtlasControl.Clock.after_ms({:settle_timeout, ref}, budget)

    settling = %{
      id: envelope.id,
      ref: ref,
      timer: timer,
      position: position,
      budget: budget,
      stored: stored
    }

    %{state | settling: settling}
  end

  # Flow settled, or the wait ran out: the stored page, then the hints.
  @doc false
  def settled(%{settling: settling} = state) do
    Process.cancel_timer(settling.timer)
    state = %{state | settling: nil}

    state =
      case settling.stored do
        nil ->
          state

        stored ->
          state = Client.notice(state, "ok", stored.text)
          # The count it heads is read with it when the write, or one meanwhile, changed it.
          {state, _} = Hints.stale_count(state, Batch.changes(state.batch.hints))

          if stored.opened,
            do: state,
            else: Delivery.show(state, stored.after, "stored", settling.position)
      end

    Hints.flush(state)
  end

  # While marks are held and nothing is waited for, Flow is asked again, briefly
  # (`hint_settle_ms`), whether it settled past them; its answer clears them. Hints are not
  # held back by it.
  @doc false
  def ask_settled(%{settling: nil} = state) do
    if Marks.held?(state.marks),
      do: settle(state, Marks.lowest(state.marks), hint_settle_ms(), nil),
      else: state
  end

  def ask_settled(state), do: state

  @doc false
  def settle_ms, do: Application.get_env(:atlas_control, :settle_ms, 1_000)

  defp hint_settle_ms, do: Application.get_env(:atlas_control, :hint_settle_ms, 250)
end
