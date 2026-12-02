defmodule AtlasControl.Session.Client do
  @moduledoc false

  require Logger

  @doc false
  def bye(state, text) do
    send_client(state, %{"op" => "bye", "text" => text})
    {:stop, :normal, state}
  end

  @doc false
  def now_ms, do: System.monotonic_time(:millisecond)

  @doc false
  def notice(state, tone, text) do
    send_client(state, %{"op" => "notice", "tone" => tone, "text" => text, "at" => now()})
    state
  end

  @doc false
  def send_client(state, message) do
    case :gen_tcp.send(state.socket, [JSON.encode!(message), "\n"]) do
      :ok -> :ok
      {:error, reason} -> Logger.debug("Control could not reach its client: #{inspect(reason)}")
    end
  end

  @doc false
  def now, do: NaiveDateTime.local_now() |> NaiveDateTime.to_time() |> Time.to_iso8601()
end
