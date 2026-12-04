defmodule AtlasControl.Session.Inbox do
  @moduledoc false

  alias AtlasBus.Envelope
  alias AtlasControl.Freshness.Recent
  alias AtlasControl.Pages
  alias AtlasControl.Session.Client
  alias AtlasControl.Session.Delivery

  @doc false
  def page_answer(
        answer,
        %{
          inbox_page: %{
            generation: generation,
            message: message,
            scope: scope,
            row_keys: row_keys
          }
        } = state
      ) do
    state = %{state | inbox_read: nil}
    path = message["path"]

    with %{"entries" => entries} when is_list(entries) <- answer,
         %{inbox_generation: ^generation, view: view} = entry <- Recent.get(state.recent, path),
         updated = AtlasControl.InboxOverlay.apply(message, scope, answer),
         true <- updated["blocks"] != view["blocks"] do
      updated = %{updated | "reason" => "hint", "at" => Client.now()}
      flagged = Delivery.deliver_marked(state, updated, row_keys, nil)
      recent = Recent.sent(state.recent, path, %{entry | view: updated, marked: flagged})
      {:noreply, %{state | recent: recent}}
    else
      _ -> {:noreply, state}
    end
  end

  @doc false
  def entries_answer(id, answer, state) do
    case Map.pop(state.inbox_entries_reads, id) do
      {nil, _} ->
        {:noreply, state}

      {client_id, pending} ->
        reply =
          case answer do
            %{"entries" => entries} when is_list(entries) -> %{"entries" => entries}
            _ -> %{"error" => "Inbox read state is unavailable."}
          end

        Client.send_client(
          state,
          reply |> Map.put("op", "inbox_entries") |> Map.put("id", client_id)
        )

        {:noreply, %{state | inbox_entries_reads: pending}}
    end
  end

  @doc false
  def written(class, id, state) do
    if MapSet.member?(state.inbox_writes, id) do
      state = %{state | inbox_writes: MapSet.delete(state.inbox_writes, id)}
      result = if class == "stored", do: "stored", else: "refused"
      Client.send_client(state, %{"op" => "inbox_viewed", "result" => result})
      {:noreply, if(class == "stored", do: read_inbox(state), else: state)}
    else
      {:noreply, if(class == "stored", do: read_inbox(state), else: state)}
    end
  end

  @doc false
  def entries(id, state) do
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

  @doc false
  def viewed(kind, key, ids, state) do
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

  defp inbox_entries_error(state, id) do
    Client.send_client(state, %{
      "op" => "inbox_entries",
      "id" => id,
      "error" => "Inbox read state is unavailable."
    })

    {:noreply, state}
  end

  @doc false
  def inbox_viewed_refused(state) do
    Client.send_client(state, %{"op" => "inbox_viewed", "result" => "refused"})
    {:noreply, state}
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

  # Keep the last inbox while its item is open; its path-tagged hints update cached lists.
  @doc false
  def read_inbox_page(state, route, message, row_keys) do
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
end
