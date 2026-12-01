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
  alias AtlasControl.{Faults, PageReads, Pages}
  alias AtlasControl.Freshness.{Affected, Batch, Marks, ReadSet, Recent, RowKey}

  @read_attempts 3
  @first_resend 5_000
  @last_resend 60_000
  # A fact Facts refused as not ready yet (`not_ready`: it is starting, during a restart)
  # is sent again after this, with the same id, until Facts takes it or the restart wait
  # runs out; then the client is told Atlas is restarting.
  @not_ready_resend 1_000
  @restart_wait 30_000
  @restarting "Atlas is restarting, try again in a moment"
  # How often a create tries the next number when its key turns out to be taken.
  @key_tries 10
  # What Facts answers with how far it is: its position alone.
  @position "_position"
  # Who answers how far Flow has settled (`_settled`).
  @flow "flow"
  # Who answers what Flow says about its health (`_health`, AtlasFlow.Health); a setting
  # (`health_endpoint`) for tests.
  @flow_health "flow/health"
  # How many recent pages, besides the one on screen, one batch of hints pushes.
  @pushes 3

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
           notice(state, "error", "Control could not read: #{String.slice(line, 0, 80)}")}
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
            message: message,
            scope: scope,
            row_keys: row_keys
          }
        } =
          state
      ) do
    state = %{state | inbox_read: nil}
    path = message["path"]

    with %{"entries" => entries} when is_list(entries) <- answer,
         %{inbox_generation: ^generation, view: view} = entry <- Recent.get(state.recent, path),
         updated = AtlasControl.InboxOverlay.apply(message, scope, answer),
         true <- updated["blocks"] != view["blocks"] do
      updated = %{updated | "reason" => "hint", "at" => now()}
      flagged = deliver_marked(state, updated, row_keys, nil)
      recent = Recent.sent(state.recent, path, %{entry | view: updated, marked: flagged})
      {:noreply, %{state | recent: recent}}
    else
      _ -> {:noreply, state}
    end
  end

  def handle_info({:atlas_bus, %Envelope{class: "answer", kind: "_inbox", id: id}, answer}, state) do
    case Map.pop(state.inbox_entries_reads, id) do
      {nil, _} ->
        {:noreply, state}

      {client_id, pending} ->
        reply =
          case answer do
            %{"entries" => entries} when is_list(entries) -> %{"entries" => entries}
            _ -> %{"error" => "Inbox read state is unavailable."}
          end

        send_client(state, reply |> Map.put("op", "inbox_entries") |> Map.put("id", client_id))
        {:noreply, %{state | inbox_entries_reads: pending}}
    end
  end

  def handle_info({:atlas_bus, %Envelope{kind: "_inbox", class: class, id: id}, _content}, state)
      when class in ["stored", "refused"] do
    if MapSet.member?(state.inbox_writes, id) do
      state = %{state | inbox_writes: MapSet.delete(state.inbox_writes, id)}
      result = if class == "stored", do: "stored", else: "refused"
      send_client(state, %{"op" => "inbox_viewed", "result" => result})
      {:noreply, if(class == "stored", do: read_inbox(state), else: state)}
    else
      {:noreply, if(class == "stored", do: read_inbox(state), else: state)}
    end
  end

  def handle_info({:atlas_bus, %Envelope{class: class, id: id} = envelope, content}, state)
      when is_map_key(state.pending, id) and class in ["stored", "refused"] do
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
        state = seen(%{state | batch: Batch.add(state.batch, hint, now_ms())}, envelope.position)
        # What it changed is being processed until Flow settles past it: the recent pages
        # that show it say so now, as they were sent.
        state = sync_marks(%{state | marks: Marks.mark(state.marks, envelope.position, changes)})
        keys = changes |> Enum.map(& &1["key"]) |> Enum.uniq() |> length()
        stored = %{after: pending.after, text: text, opened: false, keys: keys}
        {:noreply, settle(state, envelope.position, settle_ms(), stored)}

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
          state = notice(state, "error", "Facts refused it; the form says why.")
          {:noreply, show(%{state | form: form}, state.route, "refused", nil, reasons)}
        else
          # No form to say why (a confirm page, such as an answer without a note): the
          # notice and the page (`refused`) say it.
          state = notice(state, "error", "Facts refused: " <> Enum.join(reasons, "; "))
          {:noreply, show(state, state.route, "refused", nil, reasons)}
        end
    end
  end

  # A hint: facts were stored, by anyone. Collected, and handled with the hints that come
  # with it (`:flush`).
  def handle_info({:atlas_bus, %Envelope{class: "stored"} = envelope, content}, state) do
    hint = %{position: envelope.position, changes: content["changes"] || []}
    now = now_ms()
    batch = Batch.add(state.batch, hint, now)
    state = cancel_flush(seen(%{state | batch: batch}, envelope.position))
    wait = max(Batch.due(batch, batch_timing()) - now, 0)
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
          settled(state)

        _ ->
          state
      end

    {:noreply, sync_marks(state)}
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
      else: {:noreply, state |> flush() |> ask_settled()}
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

    {:noreply, settled(state)}
  end

  def handle_info({:settle_timeout, _ref}, state), do: {:noreply, state}

  def handle_info({:count_tabs, tos}, state),
    do: {:noreply, Enum.reduce(tos, %{state | counting: false}, &count_tabs(&2, &1))}

  def handle_info({:resend, id}, state) do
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
        {:noreply, notice(state, "pending", "No answer from Facts yet; sent again.")}
    end
  end

  # Facts was not ready within the restart wait: the fact is no longer sent, and the client
  # is told why, without "Facts refused it": nothing was refused on its merits.
  def handle_info({:restart_wait, id}, state) do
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

  # Protocol

  # A client says which contract version it implements. Whatever it is (older, newer, none),
  # the client is welcomed and told Control's (D-0105): clients are tolerant readers, which
  # show what they know and the rest plainly; a difference is their status warning. Both
  # versions are kept and logged. What a client sends stays checked as for any client.
  defp handle_op(op, _message, %{output_connection: true} = state)
       when op not in ~w(worker_output_subscribe worker_output_next worker_output_unsubscribe),
       do: bye(state, "This connection is reserved for worker output.")

  defp handle_op("hello", message, state) do
    environment = AtlasBus.environment()
    version = AtlasControl.Blocks.version()

    cond do
      message["env"] != environment ->
        bye(
          state,
          "This is Control #{environment}; it does not serve #{inspect(message["env"])}."
        )

      message["surface"] not in [nil, "console"] ->
        bye(state, "Unsupported Control presentation surface")

      true ->
        welcomed(versions(state, message, version), message, environment, version)
    end
  end

  defp handle_op("machine_discover", message, state) do
    reply = AtlasControl.RuntimeDiscovery.read(message, state.hello)
    send_client(state, reply)
    {:noreply, state}
  end

  defp handle_op(_op, _message, %{hello: false} = state),
    do: {:noreply, notice(state, "error", "Say hello first.")}

  defp handle_op("inbox_entries", %{"id" => id}, state) when is_binary(id) do
    if inbox_viewer?(state) do
      envelope = Envelope.new("read", "_inbox")

      case AtlasBus.send(envelope, %{"by" => state.by}) do
        :ok ->
          {:noreply, put_in(state.inbox_entries_reads[envelope.id], id)}

        _ ->
          inbox_entries_error(state, id)
      end
    else
      inbox_entries_error(state, id)
    end
  end

  defp handle_op("inbox_entries", _message, state),
    do: {:noreply, notice(state, "error", "Inbox read needs an id.")}

  # The configured TUI identity is not sign-in; never accept a viewer from the message.
  defp handle_op("inbox_viewed", %{"kind" => kind, "key" => key, "occurrences" => ids}, state)
       when is_binary(kind) and is_binary(key) and is_list(ids) do
    if inbox_viewer?(state) and ids != [] and Enum.all?(ids, &is_binary/1) do
      envelope = Envelope.new("fact", "_inbox")

      content = %{
        "op" => "mark",
        "by" => state.by,
        "kind" => kind,
        "key" => key,
        "occurrences" => ids
      }

      case AtlasBus.send(envelope, content) do
        :ok -> {:noreply, %{state | inbox_writes: MapSet.put(state.inbox_writes, envelope.id)}}
        _ -> inbox_viewed_refused(state)
      end
    else
      inbox_viewed_refused(state)
    end
  end

  defp handle_op("inbox_viewed", _message, state),
    do: inbox_viewed_refused(state)

  defp handle_op("facts_read", message, state) do
    alias AtlasBFFContract.Wire.Control.Session.Protocol, as: Wire

    reply =
      case Wire.decode_request(message) do
        {:ok, :facts_read, request} ->
          kind =
            if request["kind"] == "_" and is_binary(request["key"]) do
              case Pages.resolve({:item, "_", request["key"]}, state.model) do
                {:item, kind, _} ->
                  kind

                _ ->
                  case kind_holding(request["key"], state) do
                    {:ok, kind} -> kind
                    _ -> nil
                  end
              end
            else
              request["kind"]
            end

          if is_binary(kind) and Pages.Kinds.kind?(state.model, kind) do
            content =
              if request["key"],
                do: %{"key" => request["key"], "plain" => true},
                else: %{"plain" => true, "linked" => %{}}

            case ask(kind, content) do
              %{"error" => why} -> Wire.reply(:facts_read, :error, %{error: why})
              data -> Wire.reply(:facts_read, :result, %{data: data})
            end
          else
            Wire.reply(:facts_read, :error, %{error: "unknown kind or subject"})
          end

        _ ->
          Wire.reply(:facts_read, :error, %{error: "invalid facts read"})
      end

    send_client(state, reply)
    {:noreply, state}
  end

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

        send_client(state, reply)

        {:noreply,
         %{
           state
           | output: output,
             output_connection: true,
             output_idle: {timer, marker},
             listening: MapSet.new()
         }}

      _ ->
        send_client(state, %{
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

    send_client(state, reply)
    {:noreply, state}
  end

  defp handle_op("boot", message, state) do
    # A boot refresh is a read, even while editing: never redraw or reset a draft.
    # Work against a candidate only: an invalid shell or target leaves the listeners,
    # route and form intact.
    # Who the client is, and its name, read from Facts once for this boot (`booting/1`).
    candidate = booting(state)

    case AtlasControl.Shell.boot(
           state.model,
           candidate.by_kind,
           message["to"],
           &route(&1, candidate),
           candidate.by_name
         ) do
      {:ok, shell} ->
        {shell, missing} = counted(shell, state.tab_counts, state.model)
        send_client(state, Map.put(shell, "op", "boot"))
        {:noreply, candidate |> listen() |> count_later(missing)}

      {:error, why} ->
        send_client(state, %{"op" => "boot", "error" => why})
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

    {:noreply, show(%{state | form: %{}}, route(to, state), "open", nil)}
  end

  defp handle_op("refresh", _message, state) do
    # A page Facts did not answer for is worked out again.
    route =
      case state.route do
        {:unavailable, path, _failed} -> route(path, state)
        route -> route
      end

    state =
      if Pages.form?(route) do
        state
      else
        case reconcile(state, route) do
          :current -> state
          :timed -> show(state, route, "reconcile", nil)
          :missed -> show(missed(state), route, "reconcile", nil)
        end
      end

    {:noreply, ask_settled(state)}
  end

  defp handle_op("turn", _message, state) do
    result =
      case AtlasControl.Turns.current(state.model, state.by, &ask/2) do
        {:ok, context} -> Map.take(context, ["key", "on", "read_first"])
        {:error, why} -> %{"error" => why}
      end

    send_client(state, Map.put(result, "op", "turn"))
    {:noreply, state}
  end

  defp handle_op("turn_end", message, state) do
    case AtlasControl.Turns.outcome(state.model, state.by, message, &ask/2) do
      {:ok, kind, content} ->
        {:noreply, put_fact(state, kind, content, {:item, kind, content["key"]})}

      {:error, why} ->
        send_client(state, %{"op" => "turn", "error" => why})
        {:noreply, state}
    end
  end

  # A submit names one of the contract's submit endpoints and its params, as a form's
  # submit_to does (or its path); anything else is refused before anything is read or
  # written.
  defp handle_op("submit", _message, %{route: route} = state)
       when route == :block_gallery or elem(route, 0) == :block_gallery_sample do
    {:noreply, notice(state, "error", "Gallery examples cannot submit changes.")}
  end

  defp handle_op("submit", message, state) do
    raw = Map.new(message["values"] || %{}, fn {k, v} -> {k, to_string(v)} end)
    cause = if is_binary(message["cause"]) and message["cause"] != "", do: message["cause"]

    case Pages.submit_call(message) do
      {:ok, endpoint, params} ->
        route = endpoint |> Pages.submit_route(params) |> Pages.resolve(state.model)
        state = submit(route, raw, %{state | cause: cause})
        {:noreply, %{state | cause: nil}}

      :error ->
        named = message["endpoint"] || message["to"]
        {:noreply, notice(state, "error", "Control takes no submit at #{inspect(named)}.")}
    end
  end

  defp handle_op(op, _message, state),
    do: {:noreply, notice(state, "error", "Unknown op #{inspect(op)}")}

  defp inbox_entries_error(state, id) do
    send_client(state, %{
      "op" => "inbox_entries",
      "id" => id,
      "error" => "Inbox read state is unavailable."
    })

    {:noreply, state}
  end

  defp inbox_viewed_refused(state) do
    send_client(state, %{"op" => "inbox_viewed", "result" => "refused"})
    {:noreply, state}
  end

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
    {page, _answers, set} = page(state, to |> route(state) |> start(state), %{})

    case Map.get(page, :group_total) do
      n when is_integer(n) -> put_in(state.tab_counts[to], %{count: n, set: set})
      _ -> state
    end
  end

  defp bye(state, text) do
    send_client(state, %{"op" => "bye", "text" => text})
    {:stop, :normal, state}
  end

  defp welcomed(state, message, environment, version) do
    surface = message["surface"]

    state =
      describe(%{
        state
        | hello: true,
          surface: surface,
          client: message["client"],
          by: actor(message["client"], message["as"]),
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
      {:noreply, show(state, :home, "open", nil, nil, Map.put(welcome, "surface", "console"))}
    else
      send_client(state, welcome)
      {:noreply, show(state, :home, "open", nil)}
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

  # "No such page" only for a path the contract has no page for. A page of the contract
  # that cannot be worked out because Facts did not answer (on which kind holds a key) is
  # `{:unavailable, path, failed}`: it says so, and a refresh works it out again.
  defp route(to, state) do
    case Pages.route(to) do
      :unknown ->
        :unknown

      route ->
        case Pages.resolve(route, state.model) do
          :unknown -> by_key(route, to, state)
          resolved -> resolved
        end
    end
  end

  # `_` in place of a kind, for a key no id prefix claims: the kind without a prefix that
  # has it, asked of Facts (ids made from a name have no prefix).
  defp by_key({page, "_", key}, to, state) when page in [:item, :more, :edit, :delete] do
    case kind_holding(key, state) do
      {:ok, kind} -> {page, kind, key}
      %{"error" => _} = failed -> {:unavailable, to, failed}
      nil -> :unknown
    end
  end

  defp by_key({:links, "_", key, relation}, to, state) do
    case kind_holding(key, state) do
      {:ok, kind} -> Pages.resolve({:links, kind, key, relation}, state.model)
      %{"error" => _} = failed -> {:unavailable, to, failed}
      nil -> :unknown
    end
  end

  defp by_key(_route, _to, _state), do: :unknown

  # `{:ok, kind}`; else the first failed read when one failed (it may have been that kind);
  # else nil.
  defp kind_holding(key, state) do
    Enum.reduce_while(Pages.Kinds.unprefixed_kinds(state.model), nil, fn kind, failed ->
      case ask(kind, %{"key" => key}) do
        %{"fact" => %{}} -> {:halt, {:ok, kind}}
        %{"error" => _} = answer -> {:cont, failed || answer}
        _ -> {:cont, failed}
      end
    end)
  end

  # Who is on this session. A TUI is the environment's TUI user for now; anything else is
  # an agent. No sign-in yet: a client is what its hello says.
  # An agent may say which fact it is (`as`, an agent's key), so it is the owner of what
  # is assigned to it and sees what to do (IS-Atlas-54).
  defp actor("tui", _as), do: Application.get_env(:atlas_control, :tui_user) || "agent"
  defp actor("migration", _as), do: "migration"
  defp actor(_client, as) when is_binary(as) and as != "", do: as
  defp actor(_client, _as), do: "agent"

  # Writes

  defp submit({:worker_page, :worker_guidance, params} = route, raw, state) do
    request = %{"execution" => AtlasControl.WorkerPages.target(params), "guidance" => raw}

    case worker_call(state, "worker_submit", request) do
      {:ok, %{"interaction" => interaction}} ->
        state
        |> notice(
          "ok",
          "Guidance stored as #{interaction["key"]}; queued is not delivery or completion."
        )
        |> then(
          &show(
            %{&1 | form: %{}},
            {:worker_page, :worker, params},
            "stored",
            interaction["recorded_position"]
          )
        )

      {:error, reason} ->
        form = Map.merge(state.form, %{values: raw, errors: [reason]})
        show(%{state | form: form}, route, "refused", nil, [reason])
    end
  end

  defp submit({:machine_page, :machine_upgrade, %{machine: machine}} = route, _raw, state) do
    actor = %{key: state.by, kind: actor_kind(state)}

    with :ok <- AtlasControl.Workers.authorize(state.model, actor, "submit", &ask/2),
         {:ok, kind, values, links} <-
           AtlasControl.MachinesPage.upgrade(state.model, machine, &ask/2, ask_health()) do
      create(route, kind, values, links, state)
    else
      {_, why} -> not_sent(%{state | route: route}, route, [why])
    end
  end

  defp submit({:new, kind} = route, raw, state), do: create(route, kind, raw, %{}, state)

  defp submit({:new, kind, {relation, parent}} = route, raw, state),
    do: create(route, kind, raw, %{relation => [parent]}, state)

  defp submit({:edit, kind, key} = route, raw, state) do
    # The field the id was made from is shown, never changed.
    k = Pages.Kinds.kind_view(state.model, kind)
    {parents, fields} = Map.split(raw, Pages.Kinds.parent_relations(state.model, kind))
    values = Pages.Forms.values_for(k, Map.drop(fields, List.wrap(k && k.id.from)))
    state = %{state | route: route, form: Map.put(state.form, :values, raw)}
    was = state.form[:parents] || %{}

    with {:ok, links} <- moves(parents, was) do
      # Only what was edited is sent, with what the form was read with for it: Facts then
      # refuses an old version only when one of these changed meanwhile, never because
      # other fields did, and a save never puts back an old value of a field left alone.
      read = state.form[:was] || %{}

      values =
        for {name, value} <- values,
            loose(value) != loose(read[name]),
            into: %{},
            do: {name, value}

      # The links the form was read with go along as well: a change that decides gets
      # its writer as the one who decides from Facts (the model's rule), in the same
      # change, and Facts compares that link with what the client read too. So do the
      # kind's guards (the model's `guard`), whatever the change sets: Facts stores it
      # only while they are as the form showed them.
      linked = state.form[:links] || %{}

      seen =
        Map.merge(
          Map.new(Map.keys(values) ++ Pages.Kinds.guards(k), &{&1, read[&1]}),
          Map.merge(
            Map.new(linked, fn {relation, keys} -> {relation, List.wrap(keys)} end),
            Map.new(links, fn {relation, _} -> {relation, List.wrap(was[relation])} end)
          )
        )

      content = %{
        "op" => "change",
        "key" => key,
        "values" => values,
        "version" => state.form[:version],
        "was" => seen
      }

      content =
        if links == %{},
          do: content,
          else: Map.merge(content, %{"links" => links, "cause" => moved(links, was)})

      put_fact(state, kind, content, {:item, kind, key})
    else
      {:error, reasons} -> not_sent(state, route, reasons)
    end
  end

  # A failure (test only): caused, said as a notice, and the page it was caused on again.
  defp submit({:fault, fault, on}, _raw, state) do
    {tone, text} =
      case Faults.run(fault, on) do
        {:ok, done} -> {"info", done}
        {:error, why} -> {"error", why}
      end

    state |> show(Faults.after_run(on), "open", nil) |> notice(tone, text)
  end

  # A kind that is never deleted: its page says why; nothing goes to Facts (which refuses
  # a delete of it too).
  defp submit({:delete, kind, key} = route, _raw, state) do
    case Pages.Kinds.kind_view(state.model, kind) do
      %{delete_error: why} when is_binary(why) -> not_sent(%{state | route: route}, route, [why])
      _ -> delete(route, kind, key, state)
    end
  end

  # The links of one association: exactly the keys named, none removes them. Who may set
  # them (`only_target`, `set_by`) Facts checks, by the model's rules.
  defp submit({:links, kind, key, relation} = route, raw, state) do
    state = %{state | route: route, form: Map.put(state.form, :values, raw)}

    keys = Pages.Links.link_keys(raw["to"])
    note = String.trim(raw["note"] || "")
    change = Pages.Links.change_action(state.model, relation)

    state =
      case Pages.Links.change_cause(change || %{}, keys, state.by, note) do
        nil -> state
        cause -> %{state | cause: cause}
      end

    # What the change also asks (`with`) goes in the same change as the link.
    with_fields = if change, do: change.with, else: []

    values =
      Pages.Forms.values_for(Pages.Kinds.kind_view(state.model, kind), Map.take(raw, with_fields))

    content = %{link(key, relation, keys) | "values" => values}
    put_fact(state, kind, content, {:item, kind, key})
  end

  defp submit({:answer, kind, key, "_restart-" <> run} = route, _raw, state) do
    answers = page_answers(route, state.model)

    case Pages.AnswerPage.restart_offer(state.model, kind, answers, %{
           by: state.by,
           by_kind: state.by_kind
         }) do
      %{run: ^run, inputs: inputs} ->
        content = %{
          "op" => "restart",
          "values" => %{"run" => run, "request_id" => Envelope.new("fact", inputs).id}
        }

        put_fact(%{state | cause: nil}, inputs, content, {:item, kind, key})

      _ ->
        not_sent(state, route, ["This run cannot be restarted by you now."])
    end
  end

  defp submit({:answer, kind, key, name} = route, raw, state) do
    answers = page_answers(route, state.model)
    item = Pages.AnswerPage.answer_item(state.model, kind, answers)
    viewer = Pages.AnswerPage.answer_viewer(state.model, viewer(state))
    state = %{state | route: route, form: Map.put(state.form, :values, raw)}

    case Pages.AnswerPage.items_problem(state.model, kind, answers) do
      nil ->
        case Pages.AnswerPage.declared_answer(state.model, kind, name, answers, viewer(state)) do
          %{hand_over: true, choices: %{}} = answer ->
            delegation =
              Pages.AnswerPage.delegation(state.model, kind, answer, answers, viewer(state))

            delegate(delegation, route, kind, key, item, viewer, raw, state)

          _ ->
            answer(route, kind, key, name, item, viewer, raw, state)
        end

      problem ->
        not_sent(state, route, [problem])
    end
  end

  # Link the fact to the client itself (Accept), when the page would let it.
  defp submit({:set, kind, key, relation} = route, _raw, state) do
    answers = page_answers(route, state.model)

    case Pages.Links.set_problem(state.model, route, answers) do
      nil ->
        # In a state whose answer sets it, as that answer does: the run moves as when the
        # owner answers (Accept writes its verdict with the link).
        content =
          case Pages.Links.self_answer(state.model, kind, relation, answers) do
            nil ->
              link(key, relation, [state.by])

            answer ->
              {:ok, content, _cause} =
                AtlasControl.Answers.change(answer, key, state.by, "", DateTime.utc_now())

              content
          end

        put_fact(%{state | route: route}, kind, content, {:item, kind, key})

      problem ->
        state = notice(state, "error", problem)
        show(state, route, "refused", nil)
    end
  end

  # Remove the link (Reopen), with the note as its cause.
  defp submit({:remove, kind, key, relation} = route, raw, state) do
    state = %{state | route: route, form: Map.put(state.form, :values, raw)}
    note = String.trim(raw["note"] || "")

    cond do
      note == "" ->
        not_sent(state, route, ["a note is required: why"])

      true ->
        put_fact(%{state | cause: note}, kind, link(key, relation, []), {:item, kind, key})
    end
  end

  # Pick up (work acquisition decision 2026-11-17, §5.6): read again and checked as the page
  # checks it, then sent as an input of the flow (`pickup`), never a change of the fact.
  # Flow checks it again and sets the supervisor: the client, or whom the agent assists
  # (IS-Atlas-47; the input stays the agent's). Anyone else, or a run that moved on, is
  # refused before anything is sent.
  defp submit({:pick_up, kind, key, run} = route, _raw, state) do
    state = %{state | route: route, cause: nil}
    answers = page_answers(route, state.model)

    case {Pages.Supervision.pick_up_problem(state.model, route, answers, viewer(state)),
          Pages.Supervision.inputs_kind(state.model)} do
      {nil, inputs} when is_binary(inputs) ->
        values = %{"run" => run, "request_id" => Envelope.new("fact", inputs).id}
        put_fact(state, inputs, %{"op" => "pickup", "values" => values}, {:item, kind, key})

      {nil, _} ->
        not_sent(state, route, ["This model declares no supervision."])

      {problem, _} ->
        not_sent(state, route, [problem])
    end
  end

  # Hand over… (decision 4; Q14): only the flow's supervisor at the TUI, to someone else,
  # never to itself; read again and checked as the page checks it, then sent as an input
  # of the flow (`hand_over`, with `hand_to`). No note.
  defp submit({:hand_over, kind, key, run}, raw, state) do
    route = {:hand_over, kind, key, run, state.by}
    state = %{state | route: route, cause: nil, form: Map.put(state.form, :values, raw)}
    answers = page_answers(route, state.model)
    to = raw["hand_to"]

    case {Pages.Supervision.hand_over_problem(state.model, route, answers, viewer(state)),
          Pages.Supervision.inputs_kind(state.model)} do
      {nil, inputs} when is_binary(inputs) ->
        if to in Pages.Supervision.hand_over_targets(state.model, kind, answers, state.by) do
          values = %{
            "run" => run,
            "request_id" => Envelope.new("fact", inputs).id,
            "hand_to" => to
          }

          put_fact(state, inputs, %{"op" => "hand_over", "values" => values}, {:item, kind, key})
        else
          not_sent(state, route, ["Choose someone else to hand it over to."])
        end

      {nil, _} ->
        not_sent(state, route, ["This model declares no supervision."])

      {problem, _} ->
        not_sent(state, route, [problem])
    end
  end

  # Retry (IS-Atlas-09): read again and checked as the page checks it, then sent as an input
  # of the flow (`retry`), as Pick up is: only its supervisor, or an agent that assists
  # them. Flow checks it again and takes the run back to the start of its span.
  defp submit({:retry, kind, key, run} = route, _raw, state) do
    state = %{state | route: route, cause: nil}
    answers = page_answers(route, state.model)

    case {Pages.Supervision.retry_problem(state.model, route, answers, viewer(state)),
          Pages.Supervision.inputs_kind(state.model)} do
      {nil, inputs} when is_binary(inputs) ->
        values = %{"run" => run, "request_id" => Envelope.new("fact", inputs).id}
        put_fact(state, inputs, %{"op" => "retry", "values" => values}, {:item, kind, key})

      {nil, _} ->
        not_sent(state, route, ["This model declares no supervision."])

      {problem, _} ->
        not_sent(state, route, [problem])
    end
  end

  # Remove (IS-Atlas-09, IS-Atlas-30): read again and checked as the page checks it; then
  # the work Flow made for the fact, each with what is under it first, is deleted, one
  # Delete at a time, each waited for; last the fact itself, as Delete deletes it, which
  # ends its run (IS-Atlas-16).
  defp submit({:remove_item, kind, key, _run} = route, _raw, state) do
    state = %{state | route: route, cause: nil}
    answers = page_answers(route, state.model)

    with nil <- Pages.Supervision.remove_problem(state.model, route, answers, viewer(state)),
         :ok <- delete_all(state, Pages.Supervision.work_of(state.model, hd(answers))) do
      delete(route, kind, key, state)
    else
      problem when is_binary(problem) -> not_sent(state, route, [problem])
      reasons -> not_sent(state, route, reasons)
    end
  end

  defp submit(_route, _raw, state), do: notice(state, "error", "Nothing to submit here.")

  # An agent may give the answers of whom it assists, on their behalf (IS-Atlas-47): the
  # change is the agent's, its cause says for whom.
  defp answer(route, kind, key, name, item, viewer, raw, state) do
    with {:write, answer} <- state.model.module.answer(kind, name, item, viewer),
         {:ok, content, cause} <-
           AtlasControl.Answers.change(
             answer,
             key,
             state.by,
             raw["note"],
             DateTime.utc_now(),
             get_in(item, ["fact", "version"])
           ) do
      put_fact(%{state | cause: cause}, kind, content, {:item, kind, key})
    else
      {:refuse, why} -> not_sent(state, route, [why])
      {:error, problem} -> not_sent(state, route, [problem])
    end
  end

  # Delegate (D-0106), as its form chose (`Pages.AnswerPage.delegate_submit/2`): to the proposer, the
  # answer's own change; to someone else, the page's own hand-over of the work to them,
  # as Hand to… gives it. Nothing is sent without a choice the form offered.
  defp delegate(d, route, kind, key, item, viewer, raw, state) do
    case Pages.AnswerPage.delegate_submit(d, raw) do
      {:answer, name} ->
        answer(route, kind, key, name, item, viewer, raw, state)

      {:link, part_kind, part_key, relation, whom} ->
        change = Pages.Links.change_action(state.model, relation)
        cause = Pages.Links.change_cause(change || %{}, [whom], state.by, "")
        state = if cause, do: %{state | cause: cause}, else: state
        put_fact(state, part_kind, link(part_key, relation, [whom]), {:item, kind, key})

      {:error, why} ->
        not_sent(state, route, [why])
    end
  end

  # Each of `facts` (`[{kind, key}]`) deleted, after what is under it (`Pages.Supervision.under/3`):
  # `:ok`, or the reasons the first that was not deleted gives. One gone already is done.
  # A delete makes Flow and Facts busy (a run ends, a task is cancelled), so each is waited
  # for as long as a stored write is (`@first_resend`), and one whose answer did not come
  # is read again: gone is done.
  defp delete_all(state, facts) do
    Enum.reduce_while(facts, :ok, fn {kind, key}, :ok ->
      with %{"fact" => %{}} = answer <- ask(kind, %{"key" => key}),
           :ok <- delete_all(state, Pages.Supervision.under(state.model, kind, answer)),
           %{"fact" => %{"version" => version}} <- ask(kind, %{"key" => key}),
           content = %{"op" => "delete", "key" => key, "values" => %{}, "version" => version},
           {:stored, _} <- fact_now(kind, Map.put(content, "by", state.by), @first_resend) do
        {:cont, :ok}
      else
        %{"fact" => nil} ->
          {:cont, :ok}

        {:refused, answer} ->
          {:halt, refusal_reasons(answer, "Facts refused to delete #{key}")}

        {:error, :outcome_unknown} ->
          case ask(kind, %{"key" => key}) do
            %{"fact" => nil} -> {:cont, :ok}
            _ -> {:halt, ["Facts did not say whether #{key} is deleted; try again."]}
          end

        reasons when is_list(reasons) ->
          {:halt, reasons}

        _ ->
          {:halt, ["#{key} cannot be read now; try again."]}
      end
    end)
  end

  # A refusal's reasons; without any, what it says instead (its code), never nothing.
  defp refusal_reasons(%{"reasons" => [_ | _] = reasons}, _what), do: reasons
  defp refusal_reasons(%{"code" => code}, what) when is_binary(code), do: ["#{what} (#{code})."]
  defp refusal_reasons(_answer, what), do: ["#{what}."]

  # Who views a page, as the pages take it: the client's key, its kind, which client, and
  # whom it assists when it is an agent (`AtlasBus.Actors.assisted/1`; IS-Atlas-47).
  defp viewer(state),
    do: %{
      by: state.by,
      by_kind: state.by_kind,
      client: state.client,
      assists:
        if(state.client not in ["tui", "migration"], do: AtlasBus.Actors.assisted(state.by))
    }

  defp link(key, relation, keys),
    do: %{
      "op" => "change",
      "key" => key,
      "values" => %{},
      "links" => %{relation => keys},
      "version" => nil
    }

  # The parents a change form names that differ from those the fact had: `{:ok, %{relation
  # => [key]}}`. A change moves a fact; it never leaves one without the parent it had.
  defp moves(parents, was) do
    empty = for {relation, ""} <- parents, Map.has_key?(was, relation), do: relation

    if empty == [] do
      {:ok,
       for({relation, parent} <- parents, parent != "", parent != was[relation], into: %{}) do
         {relation, [parent]}
       end}
    else
      {:error, Enum.map(empty, &"#{&1} cannot be empty; choose where it goes")}
    end
  end

  # The cause a move is stored with: "Moved from UC-Atlas-01 to UC-Atlas-30 (in_use_case),
  # by a change in Control".
  defp loose(value) when value in [nil, ""], do: nil
  defp loose(value), do: to_string(value)

  defp moved(links, was) do
    changes =
      Enum.map_join(links, "; ", fn {relation, [to]} ->
        "from #{was[relation] || "nothing"} to #{to} (#{relation})"
      end)

    "Moved #{changes}, by a change in Control"
  end

  # A new fact gets the next free key of its kind; nobody types one. When two clients make
  # the same key at once, Facts refuses the second ("exists"), and it tries the next number.
  # Who puts it in is linked in the same write when its kind says so (`create.producer`,
  # IS-Atlas-70): the client, or whom the agent assists, never what the form says; a form
  # that names it is refused before anything is sent. So is the one who proposes it
  # (`create.proposer`, D-0106).
  defp create(route, kind, raw, links, state) do
    k = Pages.Kinds.kind_view(state.model, kind)

    case Pages.Forms.put_in_by(state.model, kind, raw, viewer(state)) do
      {:refuse, reasons} ->
        not_sent(%{state | route: route, form: %{values: raw}}, route, reasons)

      {:ok, put_in, on_behalf} ->
        links = Map.merge(links, put_in)
        state = %{state | cause: put_in_cause(state.cause, on_behalf)}

        if k && k.id.from,
          do: create_made(route, kind, raw, links, state),
          else: create_numbered(route, kind, k, raw, links, state)
    end
  end

  # An agent that puts a fact in for whom it assists says so, as an answer on their
  # behalf does (`AtlasControl.Answers`): the write stays the agent's.
  defp put_in_cause(cause, nil), do: cause
  defp put_in_cause(nil, {by, who}), do: "Put in by #{by} on behalf of #{who}"
  defp put_in_cause(cause, {by, who}), do: "#{cause} (#{by} on behalf of #{who})"

  # An id made from a field: the same value is the same fact, so a taken key is never
  # retried with another number. When the key cannot be made, nothing goes to Facts.
  defp create_made(route, kind, raw, links, state) do
    state = %{state | route: route, form: %{values: raw}}

    case state.model.module.key(kind, raw) do
      {:ok, key} ->
        content = new_fact(state, kind, key, raw, links)
        put_fact(state, kind, content, {:item, kind, key})

      {:error, reason} ->
        not_sent(state, route, [reason])
    end
  end

  defp create_numbered(route, kind, k, raw, links, state) do
    keys =
      case ask(kind, %{}) do
        %{"facts" => facts} -> Enum.map(facts, & &1["key"])
        _ -> []
      end

    {key, number} = Pages.Forms.next_key(k, keys)
    content = new_fact(state, kind, key, raw, links)
    state = %{state | route: route, form: %{values: raw}}
    put_fact(state, kind, content, {:item, kind, key}, %{number: number, tries: 1, skipped: []})
  end

  defp delete(route, kind, key, state) do
    answer = ask(kind, %{"key" => key})

    held =
      Pages.Supervision.children(state.model, kind, answer)
      |> Enum.reject(fn {_, keys} -> keys == [] end)

    case answer do
      %{"fact" => %{"version" => version}} when held == [] ->
        content = %{"op" => "delete", "key" => key, "values" => %{}, "version" => version}

        put_fact(
          %{state | route: route},
          kind,
          content,
          Pages.after_delete(state.model, kind, answer)
        )

      # Remove deleted the work first: what still hangs under the fact is said, never an
      # open page a client without a screen cannot take as an answer.
      %{"fact" => %{}} when elem(route, 0) == :remove_item ->
        under = Enum.map_join(held, " and ", &String.downcase(elem(&1, 0)))
        not_sent(state, route, ["#{key} still has #{under} under it; remove that first."])

      _ ->
        show(state, route, "open", nil)
    end
  end

  # Why nothing was sent: in the form's errors, or, on a page without a form (a confirm),
  # as the page's `refused`, so a client without a screen gets the reasons too.
  defp not_sent(state, route, reasons) do
    if form_shown?(state, route) do
      state = notice(state, "error", "Not sent: the form says why.")
      show(put_in(state.form[:errors], reasons), route, "refused", nil, reasons)
    else
      state = notice(state, "error", "Not sent: " <> Enum.join(reasons, "; "))
      show(state, route, "refused", nil, reasons)
    end
  end

  # Whether the page of `route` has a form to say why, as it was last sent: an answer
  # without a note is a confirm page, though its route is a form's (`Pages.form?/1`).
  defp form_shown?(state, route) do
    Pages.form?(route) and
      case Recent.get(state.recent, current_path(route)) do
        %{view: %{"blocks" => blocks}} -> Enum.any?(blocks, &(&1["type"] == "form"))
        _ -> true
      end
  end

  defp new_fact(state, kind, key, raw, links) do
    content = %{
      "op" => "create",
      "key" => key,
      "values" => Pages.Forms.create_values(state.model, kind, raw),
      "version" => nil
    }

    if links == %{}, do: content, else: Map.put(content, "links", links)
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
      do: notice(state, "pending", "Atlas is restarting; waiting until Facts is ready…"),
      else: state
  end

  defp restarting(state) do
    if form_shown?(state, state.route) do
      form = Map.put(state.form, :errors, [@restarting <> "."])
      state = notice(state, "error", @restarting)
      show(%{state | form: form}, state.route, "refused", nil, [@restarting <> "."])
    else
      state = notice(state, "error", @restarting)
      show(state, state.route, "refused", nil, [@restarting <> "."])
    end
  end

  defp put_fact(state, kind, content, after_route, retry \\ nil, note \\ nil) do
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
    notice(state, "pending", note || "Sent to Facts; waiting until it is stored…")
  end

  # Reads

  # Listen for hints of every kind of the model, and find out which kind of fact the
  # client is: once, at its hello. The model is compiled in and never changes under a
  # running session; which kind the client is, a hint about it says (`flush/1`).
  defp describe(state) do
    state = listen(state)
    %{state | by_kind: known_kind(state, actor_kind(state))}
  end

  defp listen(state) do
    kinds = ["_inbox" | Map.keys(state.model.kinds)]
    Enum.each(kinds, &AtlasBus.listen/1)
    %{state | listening: MapSet.new(kinds)}
  end

  defp inbox_viewer?(state),
    do: state.client == "tui" and state.by_kind in Pages.Supervision.supervisor_kinds(state.model)

  defp inbox_scope({:assigned, _}), do: "assigned"
  defp inbox_scope({:open_for_you, _}), do: "open"
  defp inbox_scope({:supervised_by_you, _}), do: "supervised"
  defp inbox_scope({:group, :assigned, _, _}), do: "assigned"
  defp inbox_scope({:group, :open_for_you, _, _}), do: "open"
  defp inbox_scope({:group, :supervised_by_you, _, _}), do: "supervised"
  defp inbox_scope(_), do: nil

  defp read_inbox(%{inbox_page: nil} = state), do: state

  defp read_inbox(state) do
    envelope = Envelope.new("read", "_inbox")

    case AtlasBus.send(envelope, %{"by" => state.by}) do
      :ok -> %{state | inbox_read: {envelope.id, state.inbox_page.generation}}
      _ -> %{state | inbox_read: nil}
    end
  end

  # What the client was known to be stays while Facts does not answer whether it still is
  # (Facts is busy): only a clear "no such fact" makes it nobody, so the start page does not
  # flip to the plan and back.
  defp known_kind(%{by_kind: nil}, found), do: found

  defp known_kind(state, nil) do
    case ask(state.by_kind, %{"key" => state.by}) do
      %{"fact" => nil} -> nil
      _ -> state.by_kind
    end
  end

  defp known_kind(_state, found), do: found

  # Which kind of fact the client is and its name (its fact's label), for a boot. While
  # Facts does not answer, the kind stays (`known_kind/2`) and so does the name read last;
  # a client of a kind without a name read yet is named by its key.
  defp booting(state) do
    {found, fact} = actor_fact(state)
    by_kind = known_kind(state, found)

    by_name =
      cond do
        by_kind == nil -> nil
        fact != nil -> Pages.Values.label(Pages.Kinds.kind_view(state.model, by_kind), fact)
        by_kind == state.by_kind and state.by_name != nil -> state.by_name
        true -> state.by
      end

    %{state | by_kind: by_kind, by_name: by_name}
  end

  # The kind of fact the client is (the user at a TUI), or nil (an agent, a migration):
  # the kind whose ids its key fits, when a fact with that key exists.
  defp actor_kind(state), do: state |> actor_fact() |> elem(0)

  # `{kind, fact}` of the client, or `{nil, nil}`.
  defp actor_fact(state) do
    route = {:item, "_", state.by}

    resolved =
      case Pages.resolve(route, state.model) do
        :unknown -> by_key(route, nil, state)
        resolved -> resolved
      end

    case resolved do
      {:item, kind, key} ->
        case ask(kind, %{"key" => key}) do
          %{"fact" => %{} = fact} -> {kind, fact}
          _ -> {nil, nil}
        end

      _ ->
        {nil, nil}
    end
  end

  defp worker_call(state, operation, request) do
    actor = %{key: state.by, kind: actor_kind(state)}
    AtlasControl.Workers.handle(operation, request, state.model, actor, &ask/2, &fact_now/2)
  end

  # A fact sent and its answer waited for: `{:stored, answer}`, `{:refused, answer}` or
  # `{:error, :outcome_unknown}`.
  defp fact_now(kind, content, timeout \\ read_timeout()) do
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

  defp ask(kind, content), do: ask(kind, content, @read_attempts, read_timeout())

  defp ask(kind, content, attempts, timeout),
    do: await_read(Envelope.new("read", kind), content, attempts, timeout)

  defp await_read(_envelope, _content, 0, _timeout), do: %{"error" => "Facts did not answer"}

  # Each try waits `timeout` from its send (`AtlasControl.Clock`); answers to other reads do
  # not stretch it. An answer cancels the try's timer, and drops its message if it came.
  defp await_read(envelope, content, attempts, timeout) do
    :ok = AtlasBus.send(envelope, content)
    id = envelope.id
    timer = AtlasControl.Clock.after_ms({:read_expired, id, attempts}, timeout)

    receive do
      {:atlas_bus, %Envelope{id: ^id, class: "answer"}, answer} ->
        Process.cancel_timer(timer)

        receive do
          {:read_expired, ^id, ^attempts} -> answer
        after
          0 -> answer
        end

      {:read_expired, ^id, ^attempts} ->
        await_read(envelope, content, attempts - 1, timeout)
    end
  end

  # How long a read waits for Facts' answer before it asks again (a setting for tests).
  defp read_timeout, do: Application.get_env(:atlas_control, :read_timeout_ms, 2_000)

  defp page_answers(route, m) do
    PageReads.answers(route, m, fn kind, content, budget ->
      ask(kind, content, @read_attempts, read_timeout() * budget)
    end)
  end

  defp show(state, route, reason, position, refused \\ nil, welcome \\ nil) do
    route = start(route, state)

    state =
      case route do
        {:worker_page, :worker_guidance, _} ->
          %{
            state
            | form:
                Map.put_new_lazy(state.form, :worker_client_key, fn ->
                  :crypto.strong_rand_bytes(18) |> Base.url_encode64(padding: false)
                end)
          }

        _ ->
          state
      end

    {page, answers, set} = page(state, route, state.form)
    state = count(state, route, answers, set)

    # Remember the version a change form was made from, so the change names it; the values
    # it was read with, so only a change to the same fields refuses it; and the parents the
    # fact had, so only a parent that differs moves it.
    form =
      case {route, answers} do
        {{:edit, kind, _}, [%{"fact" => %{"version" => version} = fact} | _]} ->
          parents = Pages.Forms.parent_values(state.model, kind, fact)

          Map.merge(state.form, %{
            version: version,
            parents: parents,
            was: fact["values"] || %{},
            links: fact["links"] || %{}
          })

        _ ->
          state.form
      end

    as_of = position || Enum.find_value(answers, & &1["position"])
    message = message(state, route, page, reason, as_of, refused)
    flagged = deliver_marked(state, message, set.row_keys, welcome)
    recent = Recent.viewed(state.recent, message["path"], entry(route, set, message, flagged))
    state = seen(%{state | route: route, form: form, recent: recent}, set.as_of)
    read_inbox_page(state, route, message, set.row_keys)
  end

  # Keep the last inbox while its item is open; its path-tagged hints update cached lists.
  defp read_inbox_page(state, route, message, row_keys) do
    scope = inbox_scope(route)

    if scope && inbox_viewer?(state) do
      generation = make_ref()

      page = %{
        route: route,
        message: message,
        scope: scope,
        row_keys: row_keys,
        generation: generation
      }

      entry = Recent.get(state.recent, message["path"])

      recent =
        Recent.sent(state.recent, message["path"], Map.put(entry, :inbox_generation, generation))

      read_inbox(%{state | inbox_page: page, recent: recent})
    else
      state
    end
  end

  # A recent page off screen, read again and pushed (reason "hint"), without the form or
  # the route on screen.
  defp push(state, path, position) do
    %{route: route} = Recent.get(state.recent, path)
    {page, _answers, set} = page(state, route, %{})
    message = message(state, route, page, "hint", position, nil)
    flagged = deliver_marked(state, message, set.row_keys, nil)
    recent = Recent.sent(state.recent, path, entry(route, set, message, flagged))
    state = seen(%{state | recent: recent}, set.as_of)

    if state.inbox_page && state.inbox_page.route == route &&
         state.inbox_page.message["path"] == path,
       do: read_inbox_page(state, route, message, set.row_keys),
       else: state
  end

  # A page as it goes out: its rows flagged by the session's marks. Returns the marked
  # keys the flags stand for; the page is kept without them.
  defp deliver_marked(state, message, row_keys, welcome) do
    {blocks, flagged} = Marks.overlay(message["blocks"], row_keys, state.marks)
    deliver(state, %{message | "blocks" => blocks}, welcome)
    flagged
  end

  # The recent pages whose flags, as the client has them, differ from the marks now: each
  # sent again as it was last sent, with the same position, flagged anew (`reason:
  # "pending"`), at most `@pushes`, the most recently viewed first. No read; a form is
  # left as it is.
  defp sync_marks(state) do
    state.recent
    |> Recent.paths()
    |> Enum.map(&{&1, Recent.get(state.recent, &1)})
    |> Enum.filter(fn {_path, entry} ->
      not Pages.form?(entry.route) and
        Marks.flagged(entry.view["blocks"], entry.row_keys, state.marks) !=
          Map.get(entry, :marked, [])
    end)
    |> Enum.take(@pushes)
    |> Enum.reduce(state, fn {path, entry}, state ->
      message =
        %{entry.view | "reason" => "pending", "at" => now()}
        |> then(&if(text = count_text(state), do: Map.put(&1, "count", text), else: &1))

      flagged = deliver_marked(state, message, entry.row_keys, nil)
      %{state | recent: Recent.sent(state.recent, path, %{entry | marked: flagged})}
    end)
  end

  # A page off screen that can be read again as it is: none that holds what is typed or
  # what the session only has while on it.
  defp pushable?(%{route: route}) do
    not Pages.form?(route) and
      not match?({tag, _, _} when tag in [:worker_page, :machine_page, :fault], route) and
      not match?({tag, _} when tag in [:faults], route) and
      not match?({:unavailable, _, _}, route) and route != :unknown
  end

  # How far the session has seen: a hint at `position`, or a page read at it.
  defp seen(state, position) when is_integer(position),
    do: %{state | seen: max(state.seen, position)}

  defp seen(state, _position), do: state

  # Whether the page on screen, `route`, is to be read again at a reconcile: `:current`
  # (it is as Facts has it: Facts is not past what the session has seen, and no value on
  # it changed by time since), `:timed` (a value changed by time alone) or `:missed`
  # (Facts is past it, the page was read at no position, or it says nothing of what it
  # depended on). Only the first asks Facts anything: its position.
  defp reconcile(state, route) do
    entry = route == state.route && Recent.get(state.recent, current_path(route))

    cond do
      not (is_map(entry) and entry.route == route and pushable?(entry)) -> :missed
      not is_integer(entry.as_of) -> :missed
      due?(entry.until) -> :timed
      past?(ask(@position, %{}), state.seen) -> :missed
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
  defp missed(state) do
    state = put_in(state.count.set, nil)
    %{state | by_kind: known_kind(state, actor_kind(state)), tab_counts: %{}}
  end

  # A hint that the fact the client is was made or deleted: which kind of fact the client
  # is, found again. `{state, changed?}`.
  defp client_kind(state, changes) do
    about? =
      Enum.any?(changes, fn {_position, entries} ->
        Enum.any?(entries, &(&1["key"] == state.by and &1["op"] in ["create", "delete"]))
      end)

    by_kind = if about?, do: known_kind(state, actor_kind(state)), else: state.by_kind

    if by_kind == state.by_kind do
      {state, false}
    else
      state = %{state | by_kind: by_kind}
      {put_in(state.count.set, nil), true}
    end
  end

  # The page `route` shows, the answers it was read from and what it depended on.
  defp page(state, route, form) do
    answers = page_answers(route, state.model)

    case route do
      route when route == :block_gallery or elem(route, 0) == :block_gallery_sample ->
        {AtlasControl.BlockGallery.render(route), answers, ReadSet.none()}

      # The core's health: never read from Facts, so it shows while Facts is stuck.
      {:worker_page, :health, _} ->
        {health_page(state), answers, ReadSet.none()}

      # The machines: read from Facts as the page is made, with Flow's health answer (each
      # Runtime's last poll and the queue); read again at every reconcile, as it ages.
      {:machine_page, _, _} = machine_route ->
        if workers_reader?(state) do
          flow = ask_health()

          {page, read} =
            recording(fn ask ->
              AtlasControl.MachinesPage.render(machine_route, state.model, ask, flow)
            end)

          reads = for {kind, _} <- read, do: {kind, :rows}
          {page, answers, ReadSet.of(reads, Enum.map(read, &elem(&1, 1)), page.blocks)}
        else
          {AtlasControl.WorkerPages.error("forbidden", "/machines"), answers, ReadSet.none()}
        end

      {:worker_page, _, _} = worker_route ->
        {page, read} =
          recording(fn ask ->
            AtlasControl.WorkerPages.render(
              worker_route,
              state.model,
              %{key: state.by, kind: actor_kind(state)},
              ask,
              Map.put(form, :output_capability, &AtlasControl.Output.capability/1)
            )
          end)

        reads = for {kind, _} <- read, do: {kind, :rows}
        {page, answers, ReadSet.of(reads, Enum.map(read, &elem(&1, 1)), page.blocks)}

      {:faults, on} ->
        {Faults.page(route, Faults.offers(on)), answers, ReadSet.none()}

      {:fault, _fault, on} ->
        {Faults.page(route, Faults.offers(on)), answers, ReadSet.none()}

      route ->
        # What this session wrote and Flow has not settled stays on its pages, marked.
        viewer = Map.merge(form, Map.put(viewer(state), :marked, Map.keys(state.marks)))

        page = route |> Pages.render(state.model, answers, viewer) |> Faults.with_action(route)
        set = ReadSet.of(PageReads.roles(route, state.model), answers, page.blocks)
        with_alerts(state, route, page, answers, set)
    end
  end

  # The decider's start page carries the core's alerts on top (IS-Atlas-117): one per
  # stall, worked out from the health report as the page is made, so nothing is stored
  # or scheduled for them (D-0100). The page is read again when an alert may come or go
  # (`AtlasControl.HealthPage.until/2`), a reconcile reading it then.
  defp with_alerts(state, route, page, answers, set) do
    decider = Pages.AnswerPage.decider(state.model)

    if start_route?(route) and is_binary(decider) and state.by == decider do
      now = DateTime.utc_now()
      report = health_report()
      view = AtlasControl.HealthPage.alert_view(AtlasControl.HealthPage.alerts(report, now))

      page = %{
        page
        | blocks: view.blocks ++ page.blocks,
          markup: view.markup ++ (page.markup || [])
      }

      until = %ReadSet{as_of: set.as_of, until: AtlasControl.HealthPage.until(report, now)}
      {page, answers, ReadSet.union(set, until)}
    else
      {page, answers, set}
    end
  end

  defp start_route?(:home), do: true
  defp start_route?({:assigned, _by}), do: true
  defp start_route?(_route), do: false

  # The health page (IS-Atlas-117), for those who may read the Workers page: whom the
  # settings name, without asking Facts whether their fact exists, since the page is for
  # when Facts or Flow is stuck. Flow is asked once (`health_timeout_ms`, 1 s); Facts'
  # queue is counted on the Bus, without asking Facts.
  defp health_page(state) do
    if workers_reader?(state) do
      AtlasControl.HealthPage.render(health_report())
    else
      AtlasControl.WorkerPages.error("forbidden", "/machines")
    end
  end

  defp workers_reader?(state) do
    readers = get_in(state.model.settings || %{}, ["workers", "read", "actors"])
    is_list(readers) and state.by in readers
  end

  # What the health page and the decider's alerts are made from.
  defp health_report,
    do: %{flow: ask_health(), facts_waiting: AtlasBus.waiting(AtlasBus.store())}

  defp ask_health do
    address = Application.get_env(:atlas_control, :health_endpoint, @flow_health)
    envelope = %{Envelope.new("request", "_health") | address: address}
    :ok = AtlasBus.send(envelope, %{})
    id = envelope.id
    timeout = Application.get_env(:atlas_control, :health_timeout_ms, 1_000)

    receive do
      {:atlas_bus, %Envelope{id: ^id, class: "answer"}, answer} -> answer
    after
      timeout -> nil
    end
  end

  # `fun` given a read that notes each read and its answer: `{fun's result, [{kind,
  # answer}]}`, for a page that reads as it renders.
  defp recording(fun) do
    key = {__MODULE__, :reads}
    Process.put(key, [])

    ask = fn kind, content ->
      answer = ask(kind, content)
      Process.put(key, [{kind, answer} | Process.get(key, [])])
      answer
    end

    try do
      result = fun.(ask)
      {result, Enum.reverse(Process.get(key, []))}
    after
      Process.delete(key)
    end
  end

  # `view`: the page as it was sent, without its flags; `marked`: the marked keys its
  # flags stood for.
  defp entry(route, set, message, marked),
    do: %{
      route: route,
      deps: set.deps,
      row_keys: set.row_keys,
      view: message,
      marked: marked,
      as_of: set.as_of,
      until: set.until,
      last_sent: now_ms()
    }

  # A refusal's reasons go with the page (`refused`) unless the page has a form, whose
  # errors say them: a client that submits without opening the page first (an agent) gets
  # a confirm page, which says nothing by itself.
  defp message(state, route, page, reason, position, refused) do
    blocks = RowKey.put(page.blocks)
    refused = if refused && not Enum.any?(blocks, &(&1["type"] == "form")), do: refused

    %{
      "op" => "page",
      "path" => current_path(route),
      "title" => page.title,
      "back" => page.back,
      "blocks" => blocks,
      "markup" => page.markup,
      "reason" => reason,
      "position" => position,
      "at" => now()
    }
    |> then(&if(refused, do: Map.put(&1, "refused", refused), else: &1))
    |> then(&if(text = count_text(state), do: Map.put(&1, "count", text), else: &1))
    |> Map.put(:console_actions, Map.get(page, :console_actions, []))
  end

  defp deliver(state, message, welcome) do
    {console_actions, message} = Map.pop(message, :console_actions)

    projected =
      if state.surface == "console" do
        with {:ok, shell} <-
               AtlasControl.Shell.boot(
                 state.model,
                 state.by_kind,
                 nil,
                 nil,
                 state.by_name
               ),
             {:ok, page} <- AtlasControl.Console.project(message, shell["tabs"], console_actions),
             do: {:ok, page}
      else
        {:ok, message}
      end

    case projected do
      {:ok, message} ->
        if welcome, do: send_client(state, welcome)
        send_client(state, message)

      {:error, why} ->
        send_client(state, %{"op" => "bye", "text" => "Console projection unavailable: #{why}"})
        send(self(), :presentation_failed)
    end
  end

  # Hints

  # The hints collected so far, handled at once: each page they made stale is read once.
  # The page on screen is sent again (a form gets a notice); up to `@pushes` other recent
  # pages are pushed, the most recently viewed first; the other stale ones are forgotten,
  # and read when they are opened again.
  defp flush(state) do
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
      {state, kind?} = client_kind(state, changes)
      screen = current_path(state.route)
      stale = Affected.affected(state.recent, changes)
      state = screen(state, screen, kind? or screen in stale, count? or kind?, changes, position)

      {pushed, dropped} =
        stale
        |> List.delete(screen)
        |> Enum.split_with(&pushable?(Recent.get(state.recent, &1)))
        |> then(fn {pushable, unpushable} ->
          {first, rest} = Enum.split(pushable, @pushes)
          {first, rest ++ unpushable}
        end)

      state = Enum.reduce(pushed, state, &push(&2, &1, position))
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
          notice(state, "info", "#{change["key"]} was changed elsewhere (position #{at}).")

        _ ->
          state
      end
    else
      show(state, state.route, "hint", position)
    end
  end

  # The header's count, made due when what it was read from changed: `{state, changed?}`.
  defp stale_count(%{count: %{set: %ReadSet{} = set}} = state, changes) do
    if Affected.stale?(set.deps, set.as_of, changes),
      do: {put_in(state.count.set, nil), true},
      else: {state, false}
  end

  defp stale_count(state, _changes), do: {state, false}

  defp stale_tab_counts(state, changes) do
    fresh =
      for {_to, %{set: set}} = entry <- state.tab_counts,
          not Affected.stale?(set.deps, set.as_of, changes),
          into: %{},
          do: entry

    %{state | tab_counts: fresh}
  end

  defp cancel_flush(%{flush_timer: nil} = state), do: state

  defp cancel_flush(state) do
    Process.cancel_timer(state.flush_timer)
    %{state | flush_timer: nil}
  end

  # Wait for Flow to have settled past `position`, at most `budget` ms; then show the
  # stored page (`stored`), if any, and handle the hints collected meanwhile. A wait still
  # running gives way: a stored page it held is not shown, its notice is.
  defp settle(state, position, budget, stored) do
    state =
      case state.settling do
        nil ->
          state

        old ->
          Process.cancel_timer(old.timer)
          state = %{state | settling: nil}
          if old.stored, do: notice(state, "ok", old.stored.text), else: state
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
  defp settled(%{settling: settling} = state) do
    Process.cancel_timer(settling.timer)
    state = %{state | settling: nil}

    state =
      case settling.stored do
        nil ->
          state

        stored ->
          state = notice(state, "ok", stored.text)
          # The count it heads is read with it when the write, or one meanwhile, changed it.
          {state, _} = stale_count(state, Batch.changes(state.batch.hints))

          if stored.opened,
            do: state,
            else: show(state, stored.after, "stored", settling.position)
      end

    flush(state)
  end

  # While marks are held and nothing is waited for, Flow is asked again, briefly
  # (`hint_settle_ms`), whether it settled past them; its answer clears them. Hints are not
  # held back by it.
  defp ask_settled(%{settling: nil} = state) do
    if Marks.held?(state.marks),
      do: settle(state, Marks.lowest(state.marks), hint_settle_ms(), nil),
      else: state
  end

  defp ask_settled(state), do: state

  defp settle_ms, do: Application.get_env(:atlas_control, :settle_ms, 1_000)
  defp hint_settle_ms, do: Application.get_env(:atlas_control, :hint_settle_ms, 250)

  defp batch_timing,
    do: [
      quiet: Application.get_env(:atlas_control, :batch_quiet_ms, 20),
      most: Application.get_env(:atlas_control, :batch_most_ms, 100)
    ]

  defp now_ms, do: System.monotonic_time(:millisecond)

  # `/` for a client that is a fact of a kind the start's relation points at:
  # what is assigned to it, when the model has such a start page.
  defp start(:home, state) do
    if Pages.WorkScreens.assigned_start?(state.model, state.by_kind),
      do: {:assigned, state.by},
      else: :home
  end

  # The supervision screens and Hand over… read for the client too (its running work).
  defp start({screen, _by}, state) when screen in [:open_for_you, :supervised_by_you],
    do: {screen, state.by}

  # A group of a screen reads for the client as its screen does; what is assigned
  # only for a client that has it (`start(:home, state)`).
  defp start({:group, :assigned, key, _by}, state) do
    if Pages.WorkScreens.assigned_start?(state.model, state.by_kind),
      do: {:group, :assigned, key, state.by},
      else: :unknown
  end

  defp start({:group, screen, key, _by}, state), do: {:group, screen, key, state.by}

  defp start({:hand_over, kind, key, run}, state), do: {:hand_over, kind, key, run, state.by}

  defp start(route, _state), do: route

  # The header's count: from the page when it is the start page of assignments (or one of
  # its groups, which reads the same), else read with the page when what it was read from
  # changed (its own read set) or it was never read.
  defp count(state, {:group, :assigned, _key, by}, answers, set),
    do: count(state, {:assigned, by}, answers, set)

  defp count(state, {:assigned, _} = _route, answers, set),
    do: %{
      state
      | count: %{
          text: Pages.WorkScreens.assigned_count(state.model, answers, Map.keys(state.marks)),
          set: set
        }
    }

  defp count(%{count: %{set: nil}} = state, _route, _answers, _set) do
    if Pages.WorkScreens.assigned_start?(state.model, state.by_kind) do
      route = {:assigned, state.by}
      answers = page_answers(route, state.model)
      set = ReadSet.of(PageReads.roles(route, state.model), answers, [])
      count(state, route, answers, set)
    else
      %{state | count: %{text: nil, set: ReadSet.none()}}
    end
  end

  defp count(state, _route, _answers, _set), do: state

  defp count_text(%{count: %{text: text}}), do: text

  defp current_path({:assigned, _}), do: "/"
  defp current_path(:home), do: "/"
  defp current_path(:unknown), do: "/"
  defp current_path({:unavailable, path, _failed}), do: path
  defp current_path(route), do: Pages.path(route)

  defp notice(state, tone, text) do
    send_client(state, %{"op" => "notice", "tone" => tone, "text" => text, "at" => now()})
    state
  end

  defp send_client(state, message) do
    case :gen_tcp.send(state.socket, [JSON.encode!(message), "\n"]) do
      :ok -> :ok
      {:error, reason} -> Logger.debug("Control could not reach its client: #{inspect(reason)}")
    end
  end

  defp now, do: NaiveDateTime.local_now() |> NaiveDateTime.to_time() |> Time.to_iso8601()
end
