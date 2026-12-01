defmodule AtlasBus.Link.Client do
  @moduledoc """
  Reconnectable Runtime Bus connection; registrations are replayed after reconnect.

  The token goes only over a connection that keeps it secret and reaches the core: TLS
  (`"tls" => true`), its peer verified against the system's CAs (or the settings'
  `"cacerts"`, DER) and the host name it was given; or plain TCP to this machine's own
  loopback, where a private tunnel (a Fly proxy) listens. Any other plain host is never
  connected to, so the token is never sent there.
  """
  use GenServer
  alias AtlasBus.Link

  # No settings pass through the supervisor: its child spec and start arguments carry no token.
  def start_link(_ \\ []), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)
  def sync(pid), do: GenServer.call(__MODULE__, {:sync, pid})
  def forward(envelope, content), do: GenServer.cast(__MODULE__, {:send, envelope, content})
  def status, do: GenServer.call(__MODULE__, :status)

  # The token is kept apart, in a closure called only for `hello`, so printed diagnostics
  # (state, failure arguments, exits) show `#Function<…>`. Code in this VM can still read it.
  def init(:ok) do
    settings = Link.settings()
    token = settings["token"]
    send(self(), :connect)

    {:ok,
     %{
       settings: Map.delete(settings, "token"),
       secret: fn -> token end,
       socket: nil,
       refs: %{},
       delay: 2_000,
       names: %{}
     }}
  end

  def handle_call(:status, _, state), do: {:reply, state.socket != nil, state}

  def handle_call({:sync, pid}, _, state) do
    refs =
      if Map.has_key?(state.refs, pid),
        do: state.refs,
        else: Map.put(state.refs, pid, Process.monitor(pid))

    replay(state.socket, pid)

    {:reply, :ok,
     %{
       state
       | refs: refs,
         names: Map.put(state.names, pid, Registry.keys(AtlasBus.Endpoints, pid))
     }}
  end

  def handle_cast({:send, envelope, content}, state) do
    emit(state.socket, "send", %{
      "endpoint" => envelope.sender,
      "envelope" => Link.envelope_out(envelope),
      "content" => content
    })

    {:noreply, state}
  end

  def handle_info(:connect, state) do
    s = state.settings
    {module, tls} = transport(s)

    result =
      with true <- safe_route?(s),
           {:ok, raw} <-
             module.connect(
               String.to_charlist(s["host"] || "127.0.0.1"),
               s["port"],
               [:binary, packet: :line, packet_size: 4_194_304, buffer: 4_194_304, active: false] ++
                 tls,
               if(tls == [], do: 2_000, else: 10_000)
             ) do
        socket = {module, raw}

        emit(socket, "hello", %{
          "environment" => AtlasBus.environment(),
          "machine" => s["machine"],
          "token" => state.secret.()
        })

        case module.recv(raw, 0, 2_000) do
          {:ok, line} ->
            case JSON.decode(line) do
              {:ok, %{"op" => "welcome"}} ->
                {:ok, socket}

              _ ->
                close(socket)
                :error
            end

          _ ->
            close(socket)
            :error
        end
      end

    case result do
      {:ok, socket} ->
        Enum.each(Map.keys(state.refs), &replay(socket, &1))
        active_once(socket)
        {:noreply, %{state | socket: socket, delay: 2_000}}

      _ ->
        {:noreply, reconnect(state)}
    end
  end

  def handle_info({tag, raw, line}, %{socket: {_, raw} = socket} = state)
      when tag in [:tcp, :ssl] do
    case JSON.decode(line) do
      {:ok,
       %{"op" => "deliver", "endpoint" => name, "envelope" => %{} = map, "content" => content}} ->
        envelope = Link.envelope_in(map)

        if envelope.environment == AtlasBus.environment() &&
             AtlasBus.Envelope.validate(envelope) == :ok &&
             Link.deliver_allowed?(name, state.settings["machine"], envelope) do
          for {pid, _} <- Registry.lookup(AtlasBus.Endpoints, name),
              do: send(pid, {:atlas_bus, envelope, content})
        end

        active_once(socket)
        {:noreply, state}

      _ ->
        close(socket)
        {:noreply, reconnect(state)}
    end
  end

  def handle_info({event, raw}, %{socket: {_, raw}} = state)
      when event in [:tcp_closed, :ssl_closed],
      do: {:noreply, reconnect(state)}

  def handle_info({event, raw, _}, %{socket: {_, raw}} = state)
      when event in [:tcp_error, :ssl_error],
      do: {:noreply, reconnect(state)}

  def handle_info({:DOWN, ref, :process, pid, _}, state) do
    if state.refs[pid] == ref do
      # Registry entries may already be gone: remember the endpoint at sync time instead.
      for name <- Map.get(state.names, pid, []),
          do: emit(state.socket, "detach", %{"endpoint" => name})
    end

    {:noreply, %{state | refs: Map.delete(state.refs, pid), names: Map.delete(state.names, pid)}}
  end

  def handle_info(_, state), do: {:noreply, state}
  def terminate(_, state), do: if(state.socket, do: close(state.socket))

  @loopback ["127.0.0.1", "::1", "localhost"]

  @doc "Whether `settings` name a route the token may go over: TLS, or plain to loopback."
  def safe_route?(%{"tls" => true}), do: true
  def safe_route?(settings), do: (settings["host"] || "127.0.0.1") in @loopback

  # The transport of `settings`: {module, connect options}. TLS verifies the peer's chain
  # and its name (SNI and the https host check) before anything is sent.
  defp transport(%{"tls" => true} = s) do
    host = String.to_charlist(s["host"])

    {:ssl,
     [
       verify: :verify_peer,
       cacerts: s["cacerts"] || :public_key.cacerts_get(),
       server_name_indication: host,
       customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)],
       versions: [:"tlsv1.3", :"tlsv1.2"]
     ]}
  end

  defp transport(_s), do: {:gen_tcp, []}

  defp reconnect(state) do
    if state.socket, do: close(state.socket)
    Process.send_after(self(), :connect, state.delay)
    %{state | socket: nil, delay: min(state.delay * 2, 30_000)}
  end

  defp replay(nil, _), do: :ok

  defp replay(socket, pid) do
    for name <- Registry.keys(AtlasBus.Endpoints, pid) do
      emit(socket, "attach", %{"endpoint" => name})

      for kind <- Registry.keys(AtlasBus.Listeners, pid),
          do: emit(socket, "listen", %{"endpoint" => name, "kind" => kind})
    end
  end

  defp emit(nil, _, _), do: :ok
  defp emit({module, raw}, op, fields), do: module.send(raw, Link.encode(op, fields))

  defp close({module, raw}), do: module.close(raw)

  defp active_once({:ssl, raw}), do: :ssl.setopts(raw, active: :once)
  defp active_once({:gen_tcp, raw}), do: :inet.setopts(raw, active: :once)
end
