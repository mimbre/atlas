defmodule AtlasControl.Session.WorkerOps do
  @moduledoc false

  alias AtlasBus.Envelope
  alias AtlasControl.Session.Client
  alias AtlasControl.Session.Identity
  alias AtlasControl.Session.Reads

  @doc false
  def output(op, message, state) do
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

  @doc false
  def request(op, message, state) do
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
