defmodule AtlasControl.Session.Reads do
  @moduledoc false

  alias AtlasBus.Envelope
  alias AtlasControl.PageReads
  alias AtlasControl.Pages
  alias AtlasControl.Session.Client

  @read_attempts 3

  # Who answers what Flow says about its health (`_health`, AtlasFlow.Health); a setting
  # (`health_endpoint`) for tests.
  @flow_health "flow/health"

  # `{:ok, kind}`; else the first failed read when one failed (it may have been that kind);
  # else nil.
  @doc false
  def kind_holding(key, state) do
    Enum.reduce_while(Pages.Kinds.unprefixed_kinds(state.model), nil, fn kind, failed ->
      case ask(kind, %{"key" => key}) do
        %{"fact" => %{}} -> {:halt, {:ok, kind}}
        %{"error" => _} = answer -> {:cont, failed || answer}
        _ -> {:cont, failed}
      end
    end)
  end

  @doc false
  def ask("_page", %{"reads" => reads} = content) when is_list(reads),
    do: ask("_page", content, @read_attempts, read_timeout() * max(length(reads), 1))

  def ask(kind, content), do: ask(kind, content, @read_attempts, read_timeout())

  def ask(kind, content, attempts, timeout),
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
  @doc false
  def read_timeout, do: Application.get_env(:atlas_control, :read_timeout_ms, 2_000)

  @doc false
  def page_answers(route, m, extra \\ []) do
    PageReads.answers(
      route,
      m,
      fn kind, content, budget ->
        ask(kind, content, @read_attempts, read_timeout() * budget)
      end,
      extra
    )
  end

  # What the health page and the decider's alerts are made from.
  @doc false
  def health_report,
    do: %{flow: ask_health(), facts_waiting: AtlasBus.waiting(AtlasBus.store())}

  @doc false
  def ask_health do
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
  @doc false
  def recording(fun) do
    key = {AtlasControl.Session, :reads}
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

  @doc false
  def facts_read(message, state) do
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

    Client.send_client(state, reply)
    {:noreply, state}
  end
end
