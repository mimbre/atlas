defmodule AtlasBus.LinkTlsTest do
  # IS-Atlas-116: a Runtime's Bus link leaves this machine only over TLS, its peer verified
  # by its CA and name before the token is sent; plain TCP only to loopback (a local tunnel).
  # The core end here is a TLS relay in front of the link server, as `tailscale serve
  # --tls-terminated-tcp` is on the core.
  use ExUnit.Case, async: false
  alias AtlasBus.Link

  @token "private-test-token"

  setup do
    Application.put_env(:atlas_bus, :environment, "test")
    start_supervised!({Link.Server, %{"port" => 0, "tokens" => %{"laptop" => @token}}})
    seen = start_supervised!({Agent, fn -> "" end})
    server = chain(~c"localhost")
    relay = relay(server, Link.Server.port(), seen)
    %{relay: relay, cacerts: server[:cacerts], seen: seen}
  end

  # A server certificate for `name`, under a CA of its own: `[cert:, key:, cacerts:]`.
  defp chain(name) do
    san = {:Extension, {2, 5, 29, 17}, false, [{:dNSName, name}]}
    key = {:rsa, 2048, 65_537}

    :public_key.pkix_test_data(%{
      server_chain: %{root: [key: key], intermediates: [], peer: [key: key, extensions: [san]]},
      client_chain: %{root: [key: key], intermediates: [], peer: [key: key]}
    })[:server_config]
  end

  # TLS on a port of its own, each connection relayed to the link server; what a client sent
  # inside TLS is kept in `seen`.
  defp relay(server, upstream, seen) do
    {:ok, listen} =
      :ssl.listen(0, server ++ [:binary, active: false, reuseaddr: true, versions: [:"tlsv1.3"]])

    {:ok, {_, port}} = :ssl.sockname(listen)
    test = self()
    pid = spawn_link(fn -> accept(listen, upstream, seen, test) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    port
  end

  defp accept(listen, upstream, seen, test) do
    {:ok, raw} = :ssl.transport_accept(listen)
    spawn(fn -> connection(:ssl.handshake(raw, 5_000), upstream, seen, test) end)
    accept(listen, upstream, seen, test)
  end

  defp connection({:ok, tls}, upstream, seen, _test) do
    {:ok, tcp} = :gen_tcp.connect(~c"127.0.0.1", upstream, [:binary, active: false])
    spawn(fn -> pipe(fn -> :gen_tcp.recv(tcp, 0) end, &:ssl.send(tls, &1)) end)

    pipe(fn -> :ssl.recv(tls, 0) end, fn data ->
      Agent.update(seen, &(&1 <> data))
      :gen_tcp.send(tcp, data)
    end)
  end

  defp connection({:error, reason}, _upstream, _seen, test),
    do: send(test, {:handshake_failed, reason})

  defp pipe(read, write) do
    case read.() do
      {:ok, data} ->
        write.(data)
        pipe(read, write)

      _ ->
        :ok
    end
  end

  defp state(settings),
    do: %{
      settings: Map.merge(%{"machine" => "laptop"}, settings),
      secret: fn -> @token end,
      socket: nil,
      refs: %{},
      delay: 2_000,
      names: %{}
    }

  test "over TLS to the right name under a trusted CA: welcomed", c do
    settings = %{"host" => "localhost", "port" => c.relay, "tls" => true, "cacerts" => c.cacerts}
    assert {:noreply, %{socket: {:ssl, tls}}} = Link.Client.handle_info(:connect, state(settings))
    assert Agent.get(c.seen, & &1) =~ ~s("op":"hello")
    :ssl.close(tls)
  end

  test "another name, or a CA it does not trust: no connection, and the token never sent", c do
    other = chain(~c"localhost")[:cacerts]

    for settings <- [
          # The certificate names localhost, not this address.
          %{"host" => "127.0.0.1", "port" => c.relay, "tls" => true, "cacerts" => c.cacerts},
          # Right name, CA it does not know.
          %{"host" => "localhost", "port" => c.relay, "tls" => true, "cacerts" => other},
          # The system's CAs do not know the test CA either.
          %{"host" => "localhost", "port" => c.relay, "tls" => true}
        ] do
      assert {:noreply, %{socket: nil}} = Link.Client.handle_info(:connect, state(settings))
      assert_receive {:handshake_failed, _}, 5_000
    end

    assert Agent.get(c.seen, & &1) == ""
  end

  test "plain TCP only to loopback: any other host is never connected to" do
    for host <- ["127.0.0.1", "::1", "localhost"],
        do: assert(Link.Client.safe_route?(%{"host" => host}))

    assert Link.Client.safe_route?(%{"host" => "atlas-prod.example.ts.net", "tls" => true})

    for host <- ["atlas-prod.example.ts.net", "100.92.5.117", "10.0.0.1"] do
      refute Link.Client.safe_route?(%{"host" => host})

      assert {:noreply, %{socket: nil}} =
               Link.Client.handle_info(:connect, state(%{"host" => host, "port" => 7594}))
    end
  end
end
