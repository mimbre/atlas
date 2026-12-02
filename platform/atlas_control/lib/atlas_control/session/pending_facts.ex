defmodule AtlasControl.Session.PendingFacts do
  @moduledoc false

  require Logger

  alias AtlasBus.Envelope
  alias AtlasControl.Freshness.Batch
  alias AtlasControl.Freshness.Marks
  alias AtlasControl.Freshness.Recent
  alias AtlasControl.Pages
  alias AtlasControl.Session.Client
  alias AtlasControl.Session.Delivery
  alias AtlasControl.Session.Routing
  alias AtlasControl.Session.Settling

  @first_resend 5_000

  @doc false
  def first_resend, do: @first_resend

  @last_resend 60_000

  # A fact Facts refused as not ready yet (`not_ready`: it is starting, during a restart)
  # is sent again after this, with the same id, until Facts takes it or the restart wait
  # runs out; then the client is told Atlas is restarting.
  @not_ready_resend 1_000

  @restart_wait 30_000

  @restarting "Atlas is restarting, try again in a moment"

  # How often a create tries the next number when its key turns out to be taken.
  @key_tries 10

  # A refusal's reasons; without any, what it says instead (its code), never nothing.
  @doc false
  def refusal_reasons(%{"reasons" => [_ | _] = reasons}, _what), do: reasons

  def refusal_reasons(%{"code" => code}, what) when is_binary(code), do: ["#{what} (#{code})."]

  def refusal_reasons(_answer, what), do: ["#{what}."]

  # Why nothing was sent: in the form's errors, or, on a page without a form (a confirm),
  # as the page's `refused`, so a client without a screen gets the reasons too.
  @doc false
  def not_sent(state, route, reasons) do
    if form_shown?(state, route) do
      state = Client.notice(state, "error", "Not sent: the form says why.")
      Delivery.show(put_in(state.form[:errors], reasons), route, "refused", nil, reasons)
    else
      state = Client.notice(state, "error", "Not sent: " <> Enum.join(reasons, "; "))
      Delivery.show(state, route, "refused", nil, reasons)
    end
  end

  # Whether the page of `route` has a form to say why, as it was last sent: an answer
  # without a note is a confirm page, though its route is a form's (`Pages.form?/1`).
  defp form_shown?(state, route) do
    Pages.form?(route) and
      case Recent.get(state.recent, Routing.current_path(route)) do
        %{view: %{"blocks" => blocks}} -> Enum.any?(blocks, &(&1["type"] == "form"))
        _ -> true
      end
  end

  defp retry_create(state, pending) do
    kind = pending.envelope.kind

    {key, number} =
      Pages.Forms.next_key(Pages.Kinds.kind_view(state.model, kind), [], pending.retry.number)

    content = %{pending.content | "key" => key}
    skipped = pending.retry.skipped ++ [pending.content["key"]]
    retry = %{number: number, tries: pending.retry.tries + 1, skipped: skipped}
    note = "#{pending.content["key"]} is taken; trying #{key}…"
    put_fact(state, kind, content, {:item, kind, key}, retry, note)
  end

  defp wait_for_facts(state, id, pending) do
    first? = pending.restart == nil

    restart =
      pending.restart || AtlasControl.Clock.after_ms({:restart_wait, id}, @restart_wait)

    timer = AtlasControl.Clock.after_ms({:resend, id}, @not_ready_resend)
    pending = %{pending | restart: restart, timer: timer, wait: @not_ready_resend}
    state = put_in(state.pending[id], pending)

    if first?,
      do: Client.notice(state, "pending", "Atlas is restarting; waiting until Facts is ready…"),
      else: state
  end

  defp restarting(state) do
    if form_shown?(state, state.route) do
      form = Map.put(state.form, :errors, [@restarting <> "."])
      state = Client.notice(state, "error", @restarting)
      Delivery.show(%{state | form: form}, state.route, "refused", nil, [@restarting <> "."])
    else
      state = Client.notice(state, "error", @restarting)
      Delivery.show(state, state.route, "refused", nil, [@restarting <> "."])
    end
  end

  @doc false
  def put_fact(state, kind, content, after_route, retry \\ nil, note \\ nil) do
    content = Map.put(content, "by", state.by)
    content = if state.cause, do: Map.put(content, "cause", state.cause), else: content
    envelope = Envelope.new("fact", kind)
    :ok = AtlasBus.send(envelope, content)
    timer = AtlasControl.Clock.after_ms({:resend, envelope.id}, @first_resend)

    pending = %{
      envelope: envelope,
      content: content,
      after: after_route,
      retry: retry,
      wait: @first_resend,
      timer: timer,
      # The restart wait, while Facts is not ready to take it (`wait_for_facts/3`).
      restart: nil
    }

    state = put_in(state.pending[envelope.id], pending)
    Client.notice(state, "pending", note || "Sent to Facts; waiting until it is stored…")
  end

  # Reads

  @doc false
  def answered(%Envelope{class: class, id: id} = envelope, content, state) do
    {pending, rest} = Map.pop(state.pending, id)
    Process.cancel_timer(pending.timer)
    state = %{state | pending: rest}
    not_ready? = class == "refused" and content["code"] == "not_ready"
    if pending.restart && not not_ready?, do: Process.cancel_timer(pending.restart)

    # A key this client made up was taken by someone else: try the next one.
    retry? =
      content["code"] in ["exists", "reserved"] and pending.retry != nil and
        pending.retry.tries < @key_tries

    case class do
      "stored" ->
        state = %{state | form: %{}}
        changes = content["changes"] || []

        text =
          case pending do
            %{content: %{"op" => "create", "key" => key}, retry: %{skipped: [_ | _] = skipped}} ->
              "Stored as #{key} (position #{envelope.position}); " <>
                "#{Enum.join(skipped, ", ")} #{if length(skipped) == 1, do: "was", else: "were"} taken."

            %{content: %{"op" => "create", "key" => key}} ->
              "Stored as #{key} (position #{envelope.position})."

            _ ->
              "Stored by Facts (position #{envelope.position})."
          end

        # Its own write is a hint too: the recent pages it changed are pushed once settled.
        hint = %{position: envelope.position, changes: changes}

        state =
          Delivery.seen(
            %{state | batch: Batch.add(state.batch, hint, Client.now_ms())},
            envelope.position
          )

        # What it changed is being processed until Flow settles past it: the recent pages
        # that show it say so now, as they were sent.
        state =
          Delivery.sync_marks(%{
            state
            | marks: Marks.mark(state.marks, envelope.position, changes)
          })

        keys = changes |> Enum.map(& &1["key"]) |> Enum.uniq() |> length()
        stored = %{after: pending.after, text: text, opened: false, keys: keys}
        {:noreply, Settling.settle(state, envelope.position, Settling.settle_ms(), stored)}

      "refused" when retry? ->
        {:noreply, retry_create(state, pending)}

      # Not a refusal on the merits: Facts is not ready yet. The fact waits, and is sent
      # again, as it was, until Facts is ready or the restart wait runs out.
      "refused" when not_ready? ->
        {:noreply, wait_for_facts(state, id, pending)}

      "refused" ->
        reasons = refusal_reasons(content, "Facts refused it")

        if form_shown?(state, state.route) do
          form = Map.put(state.form, :errors, reasons)
          state = Client.notice(state, "error", "Facts refused it; the form says why.")
          {:noreply, Delivery.show(%{state | form: form}, state.route, "refused", nil, reasons)}
        else
          # No form to say why (a confirm page, such as an answer without a note): the
          # notice and the page (`refused`) say it.
          state = Client.notice(state, "error", "Facts refused: " <> Enum.join(reasons, "; "))
          {:noreply, Delivery.show(state, state.route, "refused", nil, reasons)}
        end
    end
  end

  @doc false
  def resend(id, state) do
    case state.pending[id] do
      nil ->
        {:noreply, state}

      # Waiting for Facts to be ready: sent again quietly; a lost answer is sent again
      # after the usual wait.
      %{restart: restart} = pending when restart != nil ->
        :ok = AtlasBus.send(pending.envelope, pending.content)
        timer = AtlasControl.Clock.after_ms({:resend, id}, @first_resend)
        {:noreply, put_in(state.pending[id], %{pending | wait: @first_resend, timer: timer})}

      pending ->
        :ok = AtlasBus.send(pending.envelope, pending.content)
        wait = min(pending.wait * 2, @last_resend)
        timer = AtlasControl.Clock.after_ms({:resend, id}, wait)
        state = put_in(state.pending[id], %{pending | wait: wait, timer: timer})
        {:noreply, Client.notice(state, "pending", "No answer from Facts yet; sent again.")}
    end
  end

  @doc false
  def restart_wait(id, state) do
    case Map.pop(state.pending, id) do
      {%{restart: restart} = pending, rest} when restart != nil ->
        Process.cancel_timer(pending.timer)

        Logger.warning(
          "control: Facts not ready within #{@restart_wait} ms; #{id} not sent again"
        )

        {:noreply, restarting(%{state | pending: rest})}

      _ ->
        {:noreply, state}
    end
  end
end
