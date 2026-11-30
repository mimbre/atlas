defmodule AtlasTui.App do
  @moduledoc """
  The running TUI: raw terminal input, the connection to Control, and the screen.

  - Every key goes through `AtlasTui.Model`; Control messages go through `AtlasTui.Console`.
  - Every `reconcile_seconds` it asks Control to refresh the page from Facts, so a lost
    hint only delays what the screen shows.
  - A link's key opens its web address in the browser (`AtlasTui.Browser`).
  - When the connection drops it says why, in its status line, retries every 2 seconds,
    and on return opens the page it was on.
  - The first `:` starts the agent (`atlas steer`, a Control client of its own) as a
    child process, and keeps it while the TUI runs. They talk in JSON lines on its stdin
    and stdout (`AtlasAgent.Steer`); its stderr goes to `steer.log` beside the
    environment's other logs.
  """

  alias AtlasTui.{
    Console,
    Inbox,
    Keys,
    Model,
    Protocol,
    View,
    WorkerConversation,
    WorkerOutputConnection
  }

  # How long a lone escape byte waits for the rest of a key's sequence (`\e[B` is Down)
  # before it counts as Escape: `escape_ms` in the settings. The input is read a byte at
  # a time, so on a busy machine the bytes of one key can come further apart than this.
  @escape_wait 30
  # While it makes a plan the agent says how far it is every 5 s (`AtlasAgent.Steer`);
  # silent this long, it is taken as stopped, so a request never hangs at Planning….
  @agent_silence 30_000
  @root Path.expand("../../../../..", __DIR__)

  @doc """
  Runs until its user quits (`:ok`). Option `to` opens a page instead of Control's start page.
  """
  def run(env, settings, opts \\ []) do
    with {:error, reason} <- :shell.start_interactive({:noshell, :raw}) do
      IO.puts(:stderr, "atlas: the TUI needs a terminal (#{inspect(reason)})")
      System.halt(1)
    end

    Logger.configure(level: :error)
    IO.write("\e[?1049h\e[?25l\e[?1004h")
    parent = self()
    spawn_link(fn -> read_input(parent) end)
    AtlasTui.Resize.watch(parent)
    reconcile = settings["reconcile_seconds"] || 5
    :timer.send_interval(reconcile * 1_000, :reconcile)

    model = Model.new(env)
    model = put_in(model.console.start_to, opts[:to])
    model = put_in(model.console.truecolor, AtlasTui.Palette.truecolor?())

    state = %{
      model: model,
      settings: settings,
      inbox: Inbox.new(),
      terminal_focused: true,
      reconcile: reconcile,
      socket: nil,
      output: nil,
      output_target: nil,
      output_monitor: nil,
      output_tick: nil,
      output_retry: nil,
      buffer: "",
      escape_wait: settings["escape_ms"] || @escape_wait,
      agent: nil,
      agent_buffer: "",
      agent_heard: nil,
      # Whether the terminal reports mouse clicks: while the screen shows columns.
      mouse: false
    }

    state = connect(state)

    try do
      loop(draw(state))
    after
      IO.write("\e[?1004l\e[?1000l\e[?1006l\e[0m\e[?25h\e[?1049l")
    end
  end

  defp read_input(parent) do
    case IO.getn(:stdio, "", 1) do
      data when is_binary(data) ->
        send(parent, {:input, data})
        read_input(parent)

      _eof ->
        send(parent, {:input, <<3>>})
    end
  end

  defp loop(state) do
    receive do
      {:input, data} ->
        {keys, rest} = Keys.parse(state.buffer <> data)
        if rest != "", do: Process.send_after(self(), {:flush, rest}, state.escape_wait)
        keys(%{state | buffer: rest}, keys)

      {:flush, rest} when rest == state.buffer ->
        keys(%{state | buffer: ""}, Keys.flush(rest))

      {:flush, _old} ->
        loop(state)

      {transport, socket, line} when transport in [:tcp, :ssl] and socket == state.socket ->
        loop(incoming(state, line))

      {:inbox_elapsed, token} ->
        {inbox, outgoing} = Inbox.elapsed(state.inbox, token)
        loop(inbox_effects(%{state | inbox: inbox}, outgoing))

      {:inbox_retry, token} ->
        {inbox, outgoing} = Inbox.retry(state.inbox, token)
        loop(inbox_effects(%{state | inbox: inbox}, outgoing))

      {closed, socket} when closed in [:tcp_closed, :ssl_closed] and socket == state.socket ->
        Process.send_after(self(), :reconnect, Console.retry_ms())

        loop(
          draw(%{
            state
            | socket: nil,
              inbox: Inbox.new(),
              model: Model.disconnected(state.model, :silent)
          })
        )

      {error, socket, _reason}
      when error in [:tcp_error, :ssl_error] and socket == state.socket ->
        loop(draw(connection_lost(state)))

      {:boot_timeout, socket, serial} when socket == state.socket ->
        if state.model.console.boot_pending && state.model.console.boot_serial == serial do
          loop(draw(connection_lost(state)))
        else
          loop(state)
        end

      {:handshake_timeout, socket} when socket == state.socket ->
        if state.model.console.phase in [:welcome, :compatibility] do
          loop(draw(connection_lost(state)))
        else
          loop(state)
        end

      {:boot_timeout, _socket, _serial} ->
        loop(state)

      {:handshake_timeout, _socket} ->
        loop(state)

      {transport, _old_socket, _line} when transport in [:tcp, :ssl, :tcp_error, :ssl_error] ->
        loop(state)

      {closed, _old_socket} when closed in [:tcp_closed, :ssl_closed] ->
        loop(state)

      # A wider or narrower screen may show the columns, and with them the list's row open.
      :resized ->
        {width, height} = size()
        model = AtlasTui.Legend.resize(state.model, width, height)
        {model, outgoing} = AtlasTui.Columns.settle(model)
        loop(draw(effects(%{state | model: model}, outgoing)))

      {:worker_output_connection, pid, :ready} when pid == state.output ->
        {model, outgoing} = WorkerConversation.output_connected(state.model)
        loop(draw(effects(%{state | model: model}, outgoing)))

      {:worker_output_connection, pid, {:message, message}} when pid == state.output ->
        {model, outgoing} = WorkerConversation.output_receive(state.model, message)
        loop(draw(effects(%{state | model: model}, outgoing)))

      {:worker_output_connection, pid, {:closed, reason}} when pid == state.output ->
        loop(draw(output_failed(state, reason)))

      {:worker_output_connection, pid, {:rejected, _id, reason}} when pid == state.output ->
        loop(draw(output_failed(state, reason)))

      {:worker_output_connection, _old, _message} ->
        loop(state)

      {:DOWN, monitor, :process, pid, reason}
      when monitor == state.output_monitor and pid == state.output ->
        loop(draw(output_failed(state, reason)))

      {:worker_output_poll, pid, token} when pid == state.output ->
        case state.output_tick do
          {_timer, ^token} ->
            {model, outgoing} = WorkerConversation.output_next(state.model)
            loop(effects(%{state | model: model, output_tick: nil}, outgoing))

          _ ->
            loop(state)
        end

      {:worker_output_retry, target, token} ->
        case state.output_retry do
          {_timer, ^token} when target == state.output_target ->
            loop(draw(%{state | output_retry: nil}))

          _ ->
            loop(state)
        end

      {:worker_output_poll, _old, _token} ->
        loop(state)

      :reconnect ->
        loop(draw(connect(state)))

      {port, {:data, {:eol, line}}} when port == state.agent ->
        line = state.agent_buffer <> line
        state = heard_agent(%{state | agent_buffer: ""})

        case JSON.decode(line) do
          {:ok, message} -> loop(draw(%{state | model: Model.agent(state.model, message)}))
          _ -> loop(state)
        end

      {port, {:data, {:noeol, part}}} when port == state.agent ->
        loop(%{state | agent_buffer: state.agent_buffer <> part})

      {port, {:exit_status, status}} when port == state.agent ->
        why = "it exited with #{status}; see #{agent_log()}"

        loop(
          draw(%{state | agent: nil, agent_buffer: "", model: Model.agent_gone(state.model, why)})
        )

      # Only a plan being made waits for the agent; else the agent may well be quiet.
      {:agent_silent, token}
      when token == state.agent_heard and state.model.plan.state == "planning" ->
        if state.agent, do: Port.close(state.agent)
        why = "it said nothing for #{div(@agent_silence, 1000)} s; see #{agent_log()}"
        model = Model.agent_gone(state.model, why)
        loop(draw(%{state | agent: nil, agent_buffer: "", agent_heard: nil, model: model}))

      {:agent_silent, _token} ->
        loop(state)

      :reconcile ->
        {model, outgoing} = Console.refresh(state.model)
        state = effects(%{state | model: model}, outgoing)

        if state.socket && model.connected && model.console.phase == :ready &&
             is_nil(model.console.expected) && !Console.draft?(model),
           do: send_line(state, %{"op" => "refresh"})

        loop(state)
    end
  end

  defp keys(state, [:terminal_focus | rest]),
    do: keys(draw(%{state | terminal_focused: true}), rest)

  defp keys(state, [:terminal_blur | rest]),
    do: keys(draw(%{state | terminal_focused: false}), rest)

  defp keys(state, []), do: loop(draw(state))

  defp keys(state, [key | rest]) do
    {model, effects} = Model.key(state.model, key)
    state = %{state | model: model}

    if :quit in effects do
      stop(state)
    else
      state = effects(state, effects)

      keys(draw(state), rest)
    end
  end

  defp stop(state) do
    stop_output(state)
    if state.socket, do: AtlasControlTransport.close(state.socket)
    if state.agent, do: Port.close(state.agent)
    :ok
  end

  defp effects(state, effects) do
    Enum.reduce(effects, state, fn
      {:send, %{"op" => "boot"} = message}, state ->
        send_line(state, message)

        Process.send_after(
          self(),
          {:boot_timeout, state.socket, state.model.console.boot_serial},
          5_000
        )

        state

      {:send, message}, state ->
        send_line(state, message)
        state

      {:worker_output_send, message}, state ->
        if state.output do
          WorkerOutputConnection.send_request(state.output, message)
          state
        else
          output_failed(state, :not_connected)
        end

      {:worker_output_poll, delay}, state ->
        schedule_output_poll(state, delay)

      :worker_output_restart, state ->
        stop_output(state)

      {:worker_output_retry, delay}, state ->
        output_failed(state, :output_unavailable, delay)

      {:copy, text}, state ->
        AtlasTui.Clipboard.copy(text)
        state

      {:open_url, url}, state ->
        AtlasTui.Browser.open(url, state.settings)
        state

      {:agent, message}, state ->
        to_agent(state, message)
    end)
  end

  # The agent, started when it is first needed.
  defp to_agent(state, message) do
    state = if state.agent, do: state, else: %{state | agent: start_agent(state.model.env)}
    Port.command(state.agent, [JSON.encode!(message), "\n"])
    if message["op"] == "ask", do: heard_agent(state), else: state
  end

  # Restart the wait for the agent's next word.
  defp heard_agent(state) do
    token = make_ref()
    Process.send_after(self(), {:agent_silent, token}, @agent_silence)
    %{state | agent_heard: token}
  end

  defp start_agent(env) do
    atlas = Path.join(System.get_env("ATLAS_ROOT") || @root, "bin/atlas")

    Port.open({:spawn_executable, "/bin/sh"}, [
      :binary,
      :exit_status,
      {:line, 1_048_576},
      args: ["-c", ~s|exec "$0" steer --env "$1" 2>>"$2"|, atlas, env, agent_log()]
    ])
  end

  # Beside the environment's other logs (bin/atlas names their folder), else in tmp.
  defp agent_log,
    do: Path.join(System.get_env("ATLAS_TEST_ROOT") || System.tmp_dir!(), "steer.log")

  defp connect(state) do
    options = [:binary, packet: :line, active: true, buffer: 4_194_304]

    case AtlasControlTransport.connect(state.settings["control"], options, 2_000) do
      {:ok, socket} ->
        state = %{state | socket: socket, model: Model.disconnected(state.model)}

        case send_line(state, Console.hello(state.model)) do
          :ok ->
            Process.send_after(self(), {:handshake_timeout, socket}, 5_000)
            state

          {:error, _} ->
            connection_lost(state)
        end

      {:error, _} ->
        Process.send_after(self(), :reconnect, Console.retry_ms())
        %{state | socket: nil, model: Model.disconnected(state.model, unreached())}
    end
  end

  # Nothing answers where Control is: on Fly (bin/atlas sets ATLAS_FLY_IN_USE), the
  # settings' address is this Mac's end of the tunnel; else Control's own address.
  defp unreached do
    tunnel = AtlasControlTransport.endpoint() == {:ok, :settings}
    if tunnel and System.get_env("ATLAS_FLY_IN_USE") == "true", do: :no_tunnel, else: :unreachable
  end

  # Reached, but Control does not answer (or no longer): it may be restarting.
  defp connection_lost(state) do
    if state.socket, do: AtlasControlTransport.close(state.socket)
    Process.send_after(self(), :reconnect, Console.retry_ms())
    %{state | socket: nil, inbox: Inbox.new(), model: Model.disconnected(state.model, :silent)}
  end

  defp send_line(%{socket: nil}, _message), do: :ok

  defp send_line(%{socket: socket}, message) do
    case AtlasControlTransport.send(socket, [JSON.encode!(message), "\n"]) do
      :ok ->
        :ok

      {:error, reason} = error ->
        AtlasControlTransport.close(socket)
        send(self(), {:tcp_error, socket, reason})
        error
    end
  end

  defp draw(state) do
    {width, height} = size()
    state = %{state | model: AtlasTui.Legend.resize(state.model, width, height)}

    theme = AtlasTui.Palette.theme(state.settings["tui_theme"])

    {rows, model} = View.frame(state.model, width, height, state.reconcile)
    rows |> View.to_ansi(theme, state.model.console.truecolor) |> IO.write()

    state = sync_output(%{state | model: model} |> mouse())

    {inbox, outgoing} = Inbox.visible(state.inbox, visible_subject(state))
    inbox_effects(%{state | inbox: inbox}, outgoing)
  end

  defp visible_subject(%{terminal_focused: true, socket: socket, buffer: "", model: model})
       when not is_nil(socket) do
    if model.connected and model.console.phase == :ready and not model.console.stale and
         is_nil(model.console.expected) and model.viewports[:subject_visible] do
      case AtlasTui.Blocks.match(model.path) do
        {:ok, :item, %{kind: kind, key: key}} -> {kind, key}
        _ -> nil
      end
    end
  end

  defp visible_subject(_state), do: nil

  defp incoming(state, line) do
    case JSON.decode(line) do
      {:ok, %{"op" => "inbox_entries"} = message} ->
        case Protocol.decode_reply(:inbox_entries, message) do
          {:ok, _, reply} ->
            {inbox, outgoing} = Inbox.entries(state.inbox, reply)
            inbox_effects(%{state | inbox: inbox}, outgoing)

          _ ->
            state
        end

      {:ok, %{"op" => "inbox_viewed"} = message} ->
        case Protocol.decode_reply(:inbox_viewed, message) do
          {:ok, _, %{"result" => result}} ->
            {inbox, outgoing} = Inbox.result(state.inbox, result)
            inbox_effects(%{state | inbox: inbox}, outgoing)

          _ ->
            state
        end

      {:ok, message} ->
        {model, outgoing} = Console.receive(state.model, message)
        draw(effects(%{state | model: model}, outgoing))

      _ ->
        state
    end
  end

  defp inbox_effects(state, outgoing) do
    Enum.reduce(outgoing, state, fn
      {:request, id}, state ->
        send_line(state, Protocol.request(:inbox_entries, %{"id" => id}))
        state

      {:timer, token}, state ->
        Process.send_after(self(), {:inbox_elapsed, token}, 2_000)
        state

      {:retry, token}, state ->
        Process.send_after(self(), {:inbox_retry, token}, 5_000)
        state

      {:viewed, kind, key, occurrences}, state ->
        send_line(
          state,
          Protocol.request(:inbox_viewed, %{
            "kind" => kind,
            "key" => key,
            "occurrences" => occurrences
          })
        )

        state
    end)
  end

  # A click focuses a column (`AtlasTui.Columns`); the terminal reports clicks only while
  # there are columns, so elsewhere text selects with the mouse as in any terminal.
  defp mouse(state) do
    wanted = AtlasTui.Columns.shown?(state.model)

    if wanted != state.mouse,
      do: IO.write(if(wanted, do: "\e[?1000h\e[?1006h", else: "\e[?1000l\e[?1006l"))

    %{state | mouse: wanted}
  end

  defp sync_output(state) do
    target = WorkerConversation.output_target(state.model)

    cond do
      target == nil ->
        stop_output(state)

      target == state.output_target and (state.output != nil or state.output_retry != nil) ->
        state

      true ->
        state = stop_output(state)

        {:ok, {pid, monitor}} =
          WorkerOutputConnection.start_monitor(self(), state.model.env, state.settings)

        %{state | output: pid, output_target: target, output_monitor: monitor}
    end
  end

  defp stop_output(
         %{output: nil, output_target: nil, output_tick: nil, output_retry: nil} = state
       ),
       do: state

  defp stop_output(state) do
    if state.output, do: WorkerOutputConnection.stop(state.output)
    if state.output_monitor, do: Process.demonitor(state.output_monitor, [:flush])
    cancel_output_timer(state.output_tick)
    cancel_output_timer(state.output_retry)

    model =
      if state.model.conversation != nil and
           state.model.conversation.execution == state.output_target,
         do: WorkerConversation.output_disconnected(state.model),
         else: state.model

    %{
      state
      | model: model,
        output: nil,
        output_target: nil,
        output_monitor: nil,
        output_tick: nil,
        output_retry: nil
    }
  end

  defp output_failed(state, reason, delay \\ Console.retry_ms()) do
    target = state.output_target
    state = stop_output(state)
    token = make_ref()
    timer = Process.send_after(self(), {:worker_output_retry, target, token}, delay)

    notice = %{
      tone: "error",
      source: :worker_output,
      text: "Worker output disconnected (#{inspect(reason)}); guidance is independent."
    }

    %{
      state
      | output_target: target,
        output_retry: {timer, token},
        model: %{state.model | notice: notice}
    }
  end

  defp schedule_output_poll(%{output_tick: nil, output: pid} = state, delay) when pid != nil do
    token = make_ref()
    timer = Process.send_after(self(), {:worker_output_poll, pid, token}, delay)
    %{state | output_tick: {timer, token}}
  end

  defp schedule_output_poll(state, _delay), do: state
  defp cancel_output_timer(nil), do: :ok
  defp cancel_output_timer({timer, _token}), do: Process.cancel_timer(timer)

  defp size do
    with {:ok, width} <- :io.columns(), {:ok, height} <- :io.rows() do
      {width, height}
    else
      _ -> {100, 30}
    end
  end
end
