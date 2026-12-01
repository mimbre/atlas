defmodule AtlasBus.LinkRegisteredTest do
  # IS-Atlas-116: a Runtime installed through Control links with a token whose sha256 is
  # registered for its machine (`registered`), without a core secret; the core secret's
  # tokens win; a registration cleared or replaced ends the link it admitted.
  use ExUnit.Case, async: false
  alias AtlasBus.Link

  @secret "private-test-token"
  @token "registered-token-of-new-mac"

  setup do
    Application.put_env(:atlas_bus, :environment, "test")
    {:ok, digests} = Agent.start_link(fn -> %{"new-mac" => [sha(@token)]} end)

    start_supervised!(
      {Link.Server,
       %{
         "port" => 0,
         "tokens" => %{"laptop" => @secret},
         "registered" => fn ->
           case Agent.get(digests, & &1) do
             :raise -> raise "Facts is down"
             digests -> digests
           end
         end,
         "recheck_ms" => 50
       }}
    )

    %{port: Link.Server.port(), digests: digests}
  end

  defp sha(token), do: :crypto.hash(:sha256, token)

  defp connect(port, machine, token) do
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, packet: :line, active: false])

    hello = %{"environment" => "test", "machine" => machine, "token" => token}
    :ok = :gen_tcp.send(socket, Link.encode("hello", hello))
    socket
  end

  defp recv(socket) do
    {:ok, line} = :gen_tcp.recv(socket, 0, 5_000)
    JSON.decode!(line)
  end

  defp refused?(port, machine, token) do
    s = connect(port, machine, token)
    answer = recv(s)
    closed = :gen_tcp.recv(s, 0, 5_000) == {:error, :closed}
    :gen_tcp.close(s)
    answer["op"] == "refused" and closed
  end

  defp attached?(name), do: Registry.lookup(AtlasBus.Endpoints, name) != []

  defp attach(socket, name) do
    :ok = :gen_tcp.send(socket, Link.encode("attach", %{"endpoint" => name}))
    # A listen after the attach is answered only by a refusal, so a refused attach shows here.
    :ok = :gen_tcp.send(socket, Link.encode("listen", %{"endpoint" => name, "kind" => "probe"}))
  end

  test "a registered token admits its own machine only, as runtime@ that machine", %{port: port} do
    s = connect(port, "new-mac", @token)
    assert recv(s)["op"] == "welcome"
    attach(s, "runtime@new-mac")
    attach(s, "runtime@new-mac/output")
    Stream.repeatedly(fn -> attached?("runtime@new-mac/output") end) |> Enum.find(& &1)
    assert attached?("runtime@new-mac")

    # Another machine's endpoint closes the link.
    :ok = :gen_tcp.send(s, Link.encode("attach", %{"endpoint" => "runtime@laptop"}))
    assert recv(s)["op"] == "refused"
    :gen_tcp.close(s)

    # The token for another machine, a wrong token, an empty one: refused.
    assert refused?(port, "other-mac", @token)
    assert refused?(port, "new-mac", "wrong")
    assert refused?(port, "new-mac", "")
  end

  test "during an overlap the replaced token still links, until its retirement ends it", %{
    port: port,
    digests: digests
  } do
    Agent.update(digests, fn _ -> %{"new-mac" => [sha("the-next-token"), sha(@token)]} end)
    s = connect(port, "new-mac", @token)
    assert recv(s)["op"] == "welcome"
    t = connect(port, "new-mac", "the-next-token")
    assert recv(t)["op"] == "welcome"

    # Retired (`--retire-old`): only the new one is registered now; at the next recheck the
    # old link is revoked, the new one stays.
    Agent.update(digests, fn _ -> %{"new-mac" => [sha("the-next-token")]} end)
    assert recv(s) == %{"op" => "refused", "reason" => "revoked"}
    attach(t, "runtime@new-mac")
    Stream.repeatedly(fn -> attached?("runtime@new-mac") end) |> Enum.find(& &1)
    :gen_tcp.close(s)
    :gen_tcp.close(t)
  end

  test "the core secret wins: a machine it names is never admitted by a registered token", %{
    port: port,
    digests: digests
  } do
    Agent.update(digests, &Map.put(&1, "laptop", [sha(@token)]))
    assert refused?(port, "laptop", @token)

    s = connect(port, "laptop", @secret)
    assert recv(s)["op"] == "welcome"
    :gen_tcp.close(s)
  end

  test "a registration cleared, replaced or no longer readable ends the link it admitted", %{
    port: port,
    digests: digests
  } do
    for change <- [
          &Map.delete(&1, "new-mac"),
          &Map.put(&1, "new-mac", [sha("the-next-token")]),
          fn _ -> :not_a_map end,
          fn _ -> :raise end
        ] do
      Agent.update(digests, fn _ -> %{"new-mac" => [sha(@token)]} end)
      s = connect(port, "new-mac", @token)
      assert recv(s)["op"] == "welcome"
      attach(s, "runtime@new-mac")
      Stream.repeatedly(fn -> attached?("runtime@new-mac") end) |> Enum.find(& &1)

      Agent.update(digests, change)
      assert recv(s) == %{"op" => "refused", "reason" => "revoked"}
      assert :gen_tcp.recv(s, 0, 5_000) == {:error, :closed}
      :gen_tcp.close(s)
      # And a new hello with it is refused.
      assert refused?(port, "new-mac", @token)
    end
  end

  test "a link admitted by the core secret outlives a registration's revocation", %{
    port: port,
    digests: digests
  } do
    secret = connect(port, "laptop", @secret)
    assert recv(secret)["op"] == "welcome"
    registered = connect(port, "new-mac", @token)
    assert recv(registered)["op"] == "welcome"

    Agent.update(digests, fn _ -> %{} end)
    assert recv(registered) == %{"op" => "refused", "reason" => "revoked"}

    # After that recheck the core secret's link still serves its frames.
    attach(secret, "runtime@laptop")
    Stream.repeatedly(fn -> attached?("runtime@laptop") end) |> Enum.find(& &1)
    :gen_tcp.close(secret)
    :gen_tcp.close(registered)
  end
end
