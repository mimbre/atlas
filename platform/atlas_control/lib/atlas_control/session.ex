defmodule AtlasControl.Session do
  @moduledoc """
  One connected client. Speaks Control's protocol (`platform/atlas_control/backend/README.md`) as JSON
  lines over TCP, and reaches Facts only over the Bus, as its own endpoint.

  - Opening a path reads what the page needs from Facts and sends the page.
  - A submit becomes a fact. The client is told it waits; the change shows only once
    Facts has stored it, and Flow has done what the write made it do (read-your-writes,
    docs/design/page-freshness.md §2.2): the page goes out once Flow says it has settled
    past the write (`_settled`), or once `settle_ms` (1 s) ran out, which is logged. A
    fact without an answer is sent again with the same id, after 5 seconds, then twice
    as long each time, up to a minute. A fact Facts refused as not ready yet (`not_ready`:
    it has not read its facts, as during a restart) is no refusal on its merits: it is
    held and sent again with the same id every second until Facts takes it, for up to
    30 s; then the client is told "Atlas is restarting, try again in a moment".
  - Every page is read in one `_page` read, and the session keeps what it depended on
    (`AtlasControl.Freshness`): for the path on screen and the paths viewed before it.
    Hints (`stored`, by anyone) are collected for a moment and handled at once: a page
    is read again only when what the hints say changed is something it depended on. The
    page on screen is sent again; up to 3 other recent pages are pushed, the most
    recently viewed first. A form is never redrawn under the user's hands; they get a
    notice instead. Hints are handled as soon as they are collected, whoever wrote them:
    what Flow writes after a change comes as hints of its own. Only a stored write of this
    client waits for Flow (above); hints that come meanwhile are handled with its page.
  - Once a write of this client is stored, the facts it changed are marked
    (`AtlasControl.Freshness.Marks`) until Flow says it has settled past it: every page
    sent meanwhile flags their rows `pending`, and a recent page that shows one is sent
    again as it was, flagged (`reason: "pending"`, no read). A mark never says how the
    write turns out. Once Flow has settled past it, the mark goes, and a recent page that
    still shows it flagged is sent again without. While marks are held, each flush and
    each refresh asks Flow again how far it has settled.
  - The client asks for a refresh on an interval (it reconciles); a lost hint only delays.
    A reconcile asks Facts only how far it is (`_position`): the page on screen is read
    again when Facts is past every position the session has seen (a hint it got, a page
    it read), or once a value on it changes by time alone (`until`). The model is
    compiled in, so a reconcile never works it out again.
  - Each fact says who sent it (`by`): the user at a TUI (`tui_user` in the environment's
    settings; one for now), `migration` for a migration (which may set what the
    model marks `set_by: migration`), or `agent` for any other client, as its hello
    says.
  - Every page is worked out from the model Control is wired to (`AtlasControl.Model`,
    as the Gateway hands it over); only facts are read from Facts.
    A submit may carry a `cause`; it goes with the fact, as does a links form's note.
  """
  use GenServer, restart: :temporary

  require Logger

  alias AtlasBus.Envelope
  alias AtlasControl.Freshness.{Batch, Marks, Recent}
  alias AtlasControl.Pages
  alias AtlasControl.Session.Client
  alias AtlasControl.Session.Delivery
  alias AtlasControl.Session.Hints
  alias AtlasControl.Session.Identity
  alias AtlasControl.Session.Inbox
  alias AtlasControl.Session.Page
  alias AtlasControl.Session.PendingFacts
  alias AtlasControl.Session.Reads
  alias AtlasControl.Session.Routing
  alias AtlasControl.Session.Settling
  alias AtlasControl.Session.Submit

  def start_link({socket, model}), do: GenServer.start_link(__MODULE__, {socket, model})

  @impl true
  def init({socket, model}) do
    endpoint = "control/session-#{System.unique_integer([:positive])}"
    :ok = AtlasBus.attach(endpoint)

    {:ok,
     %{
       socket: socket,
       endpoint: endpoint,
       hello: false,
       surface: nil,
       # The model as Control serves it (`AtlasControl.Model.catalog/2`).
       model: model,
       listening: MapSet.new(),
       route: :home,
       form: %{},
       pending: %{},
       output: nil,
       output_connection: false,
       output_idle: nil,
       # Inbox reads are asynchronous: unavailable evidence never holds up page content.
       inbox_page: nil,
       inbox_read: nil,
       inbox_entries_reads: %{},
       inbox_writes: MapSet.new(),
       by: "agent",
       by_kind: nil,
       # The client's name, as its fact named it at the last boot (its label), which the
       # shell's greeting fills in; kept while Facts does not answer.
       by_name: nil,
       # Which client this is, as its hello says (`tui`, `agent`, …): only someone at the
       # TUI picks a flow up or hands it over, or an agent picks it up on behalf of whom it
       # assists (M3b plan §1, IS-Atlas-47; no sign-in yet).
       client: nil,
       # The contracts the client implements (as its hello said; nil for none) and Control
       # speaks (`%{client, control}`), once it said hello (D-0105).
       specs: nil,
       # What is assigned to the client, for the header of every page (`start.assigned`):
       # its words and what they were read from (`set`; nil: to be read again with the
       # next page, the words meanwhile those read last).
       count: %{text: nil, set: nil},
       # The All counts of grouped pages, by tab path and their read dependencies.
       # Dropped when a hint makes them stale; `counting` tracks an outstanding read.
       tab_counts: %{},
       counting: false,
       cause: nil,
       # The pages sent lately, by path, with what each depended on.
       recent: Recent.new(),
       # The hints not handled yet, and the wait that handles them.
       batch: Batch.new(),
       flush_timer: nil,
       # A wait for Flow to settle (`%{id, ref, timer, position, budget, stored}`): after
       # a stored write of this client (`stored`: the page to show then), or before
       # handling hints of others' writes. The highest settled position Flow reported.
       settling: nil,
       settled: nil,
       # The highest position the session has seen: of a hint it got, or a page it read.
       seen: 0,
       # The facts this client's stored writes changed that Flow has not settled yet:
       # `key => position` (`AtlasControl.Freshness.Marks`).
       marks: Marks.new()
     }}
  end

  @impl true
  def handle_info(:go, state) do
    :ok = :inet.setopts(state.socket, active: :once)
    {:noreply, state}
  end

  def handle_info({:tcp, _socket, line}, state) do
    result =
      case JSON.decode(line) do
        {:ok, %{"op" => op} = message} ->
          handle_op(op, message, state)

        _ ->
          {:noreply,
           Client.notice(state, "error", "Control could not read: #{String.slice(line, 0, 80)}")}
      end

    case result do
      {:noreply, next} ->
        case :inet.setopts(next.socket, active: :once) do
          :ok -> {:noreply, next}
          {:error, _} -> {:stop, :normal, next}
        end

      stopped ->
        stopped
    end
  end

  def handle_info(:presentation_failed, state), do: {:stop, :normal, state}

  def handle_info({:tcp_closed, _}, state), do: {:stop, :normal, state}
  def handle_info({:tcp_error, _, _}, state), do: {:stop, :normal, state}

  def handle_info({:output_idle, marker}, %{output_idle: {_, marker}} = state),
    do: {:stop, :normal, state}

  def handle_info({:output_idle, _}, state), do: {:noreply, state}

  def handle_info(
        {:atlas_bus, %Envelope{class: "stored"}, _},
        %{output_connection: true} = state
      ),
      do: {:noreply, state}

  def handle_info(
        {:atlas_bus, %Envelope{class: "answer", kind: "_inbox", id: id}, answer},
        %{
          inbox_read: {id, generation},
          inbox_page: %{
            generation: generation,
            message: _message,
            scope: _scope,
            row_keys: _row_keys
          }
        } =
          state
      ),
      do: Inbox.page_answer(answer, state)

  def handle_info(
        {:atlas_bus, %Envelope{class: "answer", kind: "_inbox", id: id}, answer},
        state
      ),
      do: Inbox.entries_answer(id, answer, state)

  def handle_info({:atlas_bus, %Envelope{kind: "_inbox", class: class, id: id}, _content}, state)
      when class in ["stored", "refused"],
      do: Inbox.written(class, id, state)

  def handle_info({:atlas_bus, %Envelope{class: class, id: id} = envelope, content}, state)
      when is_map_key(state.pending, id) and class in ["stored", "refused"],
      do: PendingFacts.answered(envelope, content, state)

  # A hint: facts were stored, by anyone. Collected, and handled with the hints that come
  # with it (`:flush`).
  def handle_info({:atlas_bus, %Envelope{class: "stored"} = envelope, content}, state) do
    hint = %{position: envelope.position, changes: content["changes"] || []}
    now = Client.now_ms()
    batch = Batch.add(state.batch, hint, now)
    state = Hints.cancel_flush(Delivery.seen(%{state | batch: batch}, envelope.position))
    wait = max(Batch.due(batch, Hints.batch_timing()) - now, 0)
    {:noreply, %{state | flush_timer: AtlasControl.Clock.after_ms(:flush, wait)}}
  end

  # How far Flow has settled. The wait it answers ends once Flow is past its position.
  def handle_info(
        {:atlas_bus, %Envelope{class: "answer", kind: "_settled", id: id}, content},
        state
      ) do
    settled = content["settled"]

    state =
      if is_integer(settled),
        do: %{
          state
          | settled: max(state.settled || settled, settled),
            marks: Marks.settled(state.marks, settled)
        },
        else: state

    # Any answer that covers a mark clears it, a late one too; the pages the stored page
    # and the hints did not send again lose their flags as they were sent.
    state =
      case state.settling do
        %{id: ^id, position: position} when is_integer(settled) and settled >= position ->
          Settling.settled(state)

        _ ->
          state
      end

    {:noreply, Delivery.sync_marks(state)}
  end

  def handle_info({:atlas_bus, _envelope, _content}, state), do: {:noreply, state}

  # While a stored write of this client waits for Flow, hints wait too: they are handled
  # with its stored page (read-your-writes).
  def handle_info(:flush, %{settling: %{stored: %{}}} = state),
    do: {:noreply, %{state | flush_timer: nil}}

  # Hints are handled at once, whoever wrote them: a stored change is shown as Facts has it,
  # and what Flow writes after it comes as hints of its own. While marks are held, Flow is
  # asked again, after, whether it settled past them.
  def handle_info(:flush, state) do
    state = %{state | flush_timer: nil}

    if Batch.empty?(state.batch),
      do: {:noreply, state},
      else: {:noreply, state |> Hints.flush() |> Settling.ask_settled()}
  end

  # Flow did not say it settled in time: the page goes out as Facts has it now. Flow's
  # later writes come as hints and refresh it.
  def handle_info({:settle_timeout, ref}, %{settling: %{ref: ref} = settling} = state) do
    if settling.stored do
      Logger.warning(
        "control: settle timeout position=#{settling.position} budget_ms=#{settling.budget} " <>
          "settled=#{state.settled || "none"} marked_keys=#{settling.stored.keys}"
      )
    end

    {:noreply, Settling.settled(state)}
  end

  def handle_info({:settle_timeout, _ref}, state), do: {:noreply, state}

  def handle_info({:count_tabs, tos}, state),
    do: {:noreply, Enum.reduce(tos, %{state | counting: false}, &count_tabs(&2, &1))}

  def handle_info({:resend, id}, state),
    do: PendingFacts.resend(id, state)

  # Facts was not ready within the restart wait: the fact is no longer sent, and the client
  # is told why, without "Facts refused it": nothing was refused on its merits.
  def handle_info({:restart_wait, id}, state),
    do: PendingFacts.restart_wait(id, state)

  # Protocol

  # A client says which contract version it implements. Whatever it is (older, newer, none),
  # the client is welcomed and told Control's (D-0105): clients are tolerant readers, which
  # show what they know and the rest plainly; a difference is their status warning. Both
  # versions are kept and logged. What a client sends stays checked as for any client.
  defp handle_op(op, _message, %{output_connection: true} = state)
       when op not in ~w(worker_output_subscribe worker_output_next worker_output_unsubscribe),
       do: Client.bye(state, "This connection is reserved for worker output.")

  defp handle_op("hello", message, state) do
    environment = AtlasBus.environment()
    version = AtlasControl.Blocks.version()

    cond do
      message["env"] != environment ->
        Client.bye(
          state,
          "This is Control #{environment}; it does not serve #{inspect(message["env"])}."
        )

      message["surface"] not in [nil, "console"] ->
        Client.bye(state, "Unsupported Control presentation surface")

      true ->
        welcomed(versions(state, message, version), message, environment, version)
    end
  end

  defp handle_op("machine_discover", message, state) do
    reply = AtlasControl.RuntimeDiscovery.read(message, state.hello)
    Client.send_client(state, reply)
    {:noreply, state}
  end

  defp handle_op(_op, _message, %{hello: false} = state),
    do: {:noreply, Client.notice(state, "error", "Say hello first.")}

  defp handle_op("inbox_entries", %{"id" => id}, state) when is_binary(id),
    do: Inbox.entries(id, state)

  defp handle_op("inbox_entries", _message, state),
    do: {:noreply, Client.notice(state, "error", "Inbox read needs an id.")}

  # The configured TUI identity is not sign-in; never accept a viewer from the message.
  defp handle_op("inbox_viewed", %{"kind" => kind, "key" => key, "occurrences" => ids}, state)
       when is_binary(kind) and is_binary(key) and is_list(ids),
       do: Inbox.viewed(kind, key, ids, state)

  defp handle_op("inbox_viewed", _message, state),
    do: Inbox.inbox_viewed_refused(state)

  defp handle_op("facts_read", message, state),
    do: Reads.facts_read(message, state)

  defp handle_op(op, message, state)
       when op in ~w(worker_output_subscribe worker_output_next worker_output_unsubscribe) do
    alias AtlasBFFContract.Wire.Control.Workers.Protocol, as: Wire

    case Wire.decode_request(message) do
      {:ok, name, request} ->
        # Output reconciliation reads authority explicitly; Facts hints must not queue behind a slow viewer.
        Enum.each(state.listening, &Registry.unregister(AtlasBus.Listeners, &1))

        :ok =
          :inet.setopts(state.socket,
            send_timeout: 1_000,
            send_timeout_close: true,
            packet_size: 262_144
          )

        inspect = fn execution ->
          worker_call(state, "worker_inspect", %{"execution" => execution})
        end

        {reply, output} =
          case AtlasControl.Output.handle(op, request, state.output, inspect) do
            {:ok, result, output} ->
              props = result |> Map.put("id", request["id"]) |> compact_worker_reply()
              {Wire.reply(name, :result, props), output}

            {:error, reason, extra, output} ->
              props =
                Map.merge(extra, %{
                  "id" => request["id"],
                  "error" => %{
                    "code" => reason,
                    "message" => reason,
                    "retryable" => reason in ~w(output_unavailable facts_unavailable viewer_limit)
                  }
                })

              {Wire.reply(name, :error, compact_worker_reply(props)), output}
          end

        if state.output_idle, do: Process.cancel_timer(elem(state.output_idle, 0))
        marker = make_ref()

        timer =
          Process.send_after(self(), {:output_idle, marker}, AtlasControl.Output.idle_timeout())

        Client.send_client(state, reply)

        {:noreply,
         %{
           state
           | output: output,
             output_connection: true,
             output_idle: {timer, marker},
             listening: MapSet.new()
         }}

      _ ->
        Client.send_client(state, %{
          "op" => op <> "_error",
          "channel" => "control",
          "version" => "0.1.0",
          "id" => if(is_binary(message["id"]), do: message["id"], else: ""),
          "error" => %{
            "code" => "invalid_request",
            "message" => "Invalid output request",
            "retryable" => false
          }
        })

        {:noreply, state}
    end
  end

  defp handle_op(op, message, state)
       when op in ~w(worker_overview worker_inspect worker_submit worker_query worker_history worker_receipts) do
    alias AtlasBFFContract.Wire.Control.Workers.Protocol, as: Wire

    reply =
      case Wire.decode_request(message) do
        {:ok, name, request} ->
          case worker_call(state, op, request) do
            {:ok, result} ->
              result =
                if op == "worker_inspect" do
                  update_in(result, ["view"], fn view ->
                    Map.put(view, "output", AtlasControl.Output.capability(view["execution"]))
                  end)
                else
                  result
                end

              props = result |> Map.put("id", request["id"]) |> compact_worker_reply()

              try do
                Wire.reply(name, :result, props)
              rescue
                ArgumentError -> worker_error(name, request["id"], "invalid_facts_reply")
              end

            {:error, reason} ->
              worker_error(name, request["id"], reason)
          end

        _ ->
          %{
            "op" => op <> "_error",
            "channel" => "control",
            "version" => "0.1.0",
            "id" => if(is_binary(message["id"]), do: message["id"], else: ""),
            "error" => %{
              "code" => "invalid_request",
              "message" => "Unsupported or malformed worker request",
              "retryable" => false
            }
          }
      end

    Client.send_client(state, reply)
    {:noreply, state}
  end

  defp handle_op("boot", message, state) do
    # A boot refresh is a read, even while editing: never redraw or reset a draft.
    # Work against a candidate only: an invalid shell or target leaves the listeners,
    # route and form intact.
    # Who the client is, and its name, read from Facts once for this boot (`Identity.booting/1`).
    candidate = Identity.booting(state)

    case AtlasControl.Shell.boot(
           state.model,
           candidate.by_kind,
           message["to"],
           &Routing.route(&1, candidate),
           candidate.by_name
         ) do
      {:ok, shell} ->
        {shell, missing} = counted(shell, state.tab_counts, state.model)
        Client.send_client(state, Map.put(shell, "op", "boot"))
        {:noreply, candidate |> listen() |> count_later(missing)}

      {:error, why} ->
        Client.send_client(state, %{"op" => "boot", "error" => why})
        {:noreply, state}
    end
  end

  # An open while a stored write waits for Flow: the client went elsewhere, so the stored
  # page is not shown; its notice still comes.
  defp handle_op("open", %{"to" => to}, state) do
    state =
      case state.settling do
        %{stored: %{} = stored} = settling ->
          %{state | settling: %{settling | stored: %{stored | opened: true}}}

        _ ->
          state
      end

    {:noreply, Delivery.show(%{state | form: %{}}, Routing.route(to, state), "open", nil)}
  end

  defp handle_op("refresh", _message, state) do
    # A page Facts did not answer for is worked out again.
    route =
      case state.route do
        {:unavailable, path, _failed} -> Routing.route(path, state)
        route -> route
      end

    state =
      if Pages.form?(route) do
        state
      else
        case Hints.reconcile(state, route) do
          :current -> state
          :timed -> Delivery.show(state, route, "reconcile", nil)
          :missed -> Delivery.show(Hints.missed(state), route, "reconcile", nil)
        end
      end

    {:noreply, Settling.ask_settled(state)}
  end

  defp handle_op("turn", _message, state) do
    result =
      case AtlasControl.Turns.current(state.model, state.by, &Reads.ask/2) do
        {:ok, context} -> Map.take(context, ["key", "on", "read_first"])
        {:error, why} -> %{"error" => why}
      end

    Client.send_client(state, Map.put(result, "op", "turn"))
    {:noreply, state}
  end

  defp handle_op("turn_end", message, state) do
    case AtlasControl.Turns.outcome(state.model, state.by, message, &Reads.ask/2) do
      {:ok, kind, content} ->
        {:noreply, PendingFacts.put_fact(state, kind, content, {:item, kind, content["key"]})}

      {:error, why} ->
        Client.send_client(state, %{"op" => "turn", "error" => why})
        {:noreply, state}
    end
  end

  # A submit names one of the contract's submit endpoints and its params, as a form's
  # submit_to does (or its path); anything else is refused before anything is read or
  # written.
  defp handle_op("submit", _message, %{route: route} = state)
       when route == :block_gallery or elem(route, 0) == :block_gallery_sample do
    {:noreply, Client.notice(state, "error", "Gallery examples cannot submit changes.")}
  end

  defp handle_op("submit", message, state) do
    raw = Map.new(message["values"] || %{}, fn {k, v} -> {k, to_string(v)} end)
    cause = if is_binary(message["cause"]) and message["cause"] != "", do: message["cause"]

    case Pages.submit_call(message) do
      {:ok, endpoint, params} ->
        route = endpoint |> Pages.submit_route(params) |> Pages.resolve(state.model)
        state = Submit.submit(route, raw, %{state | cause: cause})
        {:noreply, %{state | cause: nil}}

      :error ->
        named = message["endpoint"] || message["to"]
        {:noreply, Client.notice(state, "error", "Control takes no submit at #{inspect(named)}.")}
    end
  end

  defp handle_op(op, _message, state),
    do: {:noreply, Client.notice(state, "error", "Unknown op #{inspect(op)}")}

  # Boot never waits for counts: read missing All counts after answering, and retain them
  # until a hint makes their dependencies stale. Group destinations stay on their pages.
  defp counted(shell, known, model) do
    {tabs, missing} =
      Enum.map_reduce(shell["tabs"], [], fn %{"to" => to} = tab, missing ->
        screen =
          case Pages.route(to) do
            :home -> :assigned
            {screen, _} when screen in [:open_for_you, :supervised_by_you] -> screen
            _ -> nil
          end

        case known do
          %{^to => %{count: count}} ->
            {Map.put(tab, "count", count), missing}

          _ ->
            {tab,
             if(Pages.WorkScreens.groups(model, screen) == [], do: missing, else: [to | missing])}
        end
      end)

    {%{shell | "tabs" => tabs}, missing}
  end

  # Read the counts boot did not have, once the boot is answered (one read at a time).
  defp count_later(state, []), do: state
  defp count_later(%{counting: true} = state, _tos), do: state

  defp count_later(state, tos) do
    send(self(), {:count_tabs, tos})
    %{state | counting: true}
  end

  defp count_tabs(state, to) do
    {page, _answers, set} =
      Page.page(state, to |> Routing.route(state) |> Routing.start(state), %{})

    case Map.get(page, :group_total) do
      n when is_integer(n) -> put_in(state.tab_counts[to], %{count: n, set: set})
      _ -> state
    end
  end

  defp welcomed(state, message, environment, version) do
    surface = message["surface"]

    state =
      describe(%{
        state
        | hello: true,
          surface: surface,
          client: message["client"],
          by: Identity.actor(message["client"], message["as"]),
          by_kind: nil,
          by_name: nil,
          count: %{text: nil, set: nil},
          tab_counts: %{},
          recent: Recent.new(),
          inbox_page: nil,
          inbox_read: nil,
          inbox_entries_reads: %{},
          inbox_writes: MapSet.new()
      })

    welcome = %{"op" => "welcome", "env" => environment, "spec" => version}

    if surface == "console" do
      {:noreply,
       Delivery.show(state, :home, "open", nil, nil, Map.put(welcome, "surface", "console"))}
    else
      Client.send_client(state, welcome)
      {:noreply, Delivery.show(state, :home, "open", nil)}
    end
  end

  # The contract the client says it implements (any text, or nil) beside Control's; a
  # difference is logged, so a client on another version shows in Control's log.
  defp versions(state, message, version) do
    client = if is_binary(message["spec"]), do: String.slice(message["spec"], 0, 32)

    if client != version do
      Logger.info(
        "control: client #{inspect(message["client"])} implements contract " <>
          "#{client || "(none)"}; Control speaks #{version}; welcomed (D-0105)"
      )
    end

    %{state | specs: %{client: client, control: version}}
  end

  # Listen for hints of every kind of the model, and find out which kind of fact the
  # client is: once, at its hello. The model is compiled in and never changes under a
  # running session; which kind the client is, a hint about it says (`Hints.flush/1`).
  defp describe(state) do
    state = listen(state)
    %{state | by_kind: Identity.known_kind(state, Identity.actor_kind(state))}
  end

  defp listen(state) do
    kinds = ["_inbox" | Map.keys(state.model.kinds)]
    Enum.each(kinds, &AtlasBus.listen/1)
    %{state | listening: MapSet.new(kinds)}
  end

  @doc false
  def worker_call(state, operation, request) do
    actor = %{key: state.by, kind: Identity.actor_kind(state)}
    AtlasControl.Workers.handle(operation, request, state.model, actor, &Reads.ask/2, &fact_now/2)
  end

  # A fact sent and its answer waited for: `{:stored, answer}`, `{:refused, answer}` or
  # `{:error, :outcome_unknown}`.
  @doc false
  def fact_now(kind, content, timeout \\ Reads.read_timeout()) do
    envelope = Envelope.new("fact", kind)
    :ok = AtlasBus.send(envelope, content)
    id = envelope.id

    receive do
      {:atlas_bus, %Envelope{id: ^id, class: "stored"}, answer} -> {:stored, answer}
      {:atlas_bus, %Envelope{id: ^id, class: "refused"}, answer} -> {:refused, answer}
    after
      timeout -> {:error, :outcome_unknown}
    end
  end

  defp worker_error(operation, id, reason) do
    AtlasBFFContract.Wire.Control.Workers.Protocol.reply(operation, :error, %{
      "id" => id,
      "error" => %{
        "code" => reason,
        "message" => reason,
        "retryable" => reason == "facts_unavailable"
      }
    })
  end

  defp compact_worker_reply(value) when is_map(value),
    do: Map.new(for {key, item} <- value, not is_nil(item), do: {key, compact_worker_reply(item)})

  defp compact_worker_reply(value) when is_list(value),
    do: Enum.map(value, &compact_worker_reply/1)

  defp compact_worker_reply(value), do: value
end
