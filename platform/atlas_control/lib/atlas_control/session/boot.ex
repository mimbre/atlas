defmodule AtlasControl.Session.Boot do
  @moduledoc false

  require Logger

  alias AtlasControl.Freshness.Recent
  alias AtlasControl.Pages
  alias AtlasControl.Session.Client
  alias AtlasControl.Session.Delivery
  alias AtlasControl.Session.Identity
  alias AtlasControl.Session.Page
  alias AtlasControl.Session.Routing

  @doc false
  def boot(message, state) do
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
        case scopes(state) do
          {:ok, scopes} ->
            {shell, missing} = counted(shell, state.tab_counts, state.model)
            shell = if scopes, do: Map.put(shell, "scopes", scopes), else: shell
            Client.send_client(state, Map.put(shell, "op", "boot"))
            {:noreply, candidate |> listen() |> count_later(missing)}

          {:error, why} ->
            Client.send_client(state, %{"op" => "boot", "error" => why})
            {:noreply, state}
        end

      {:error, why} ->
        Client.send_client(state, %{"op" => "boot", "error" => why})
        {:noreply, state}
    end
  end

  defp scopes(state) do
    if AtlasControl.Scope.enabled?(state.model) and
         (state.surface != "console" or
            AtlasControl.Console.scope_enabled?(state.model, state.specs)) do
      with {:ok, answers} <-
             AtlasControl.Scope.fetch_options(state.model, &AtlasControl.Session.Reads.ask/2) do
        {:ok, AtlasControl.Scope.options(state.model, answers)}
      end
    else
      {:ok, nil}
    end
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

  @doc false
  def count_tabs(state, to) do
    {page, _answers, set} =
      Page.page(state, to |> Routing.route(state) |> Routing.start(state), %{})

    case Map.get(page, :group_total) do
      n when is_integer(n) -> put_in(state.tab_counts[to], %{count: n, set: set})
      _ -> state
    end
  end

  @doc false
  def welcomed(state, message, environment, version) do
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
          scope: nil,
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
  @doc false
  def versions(state, message, version) do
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
end
