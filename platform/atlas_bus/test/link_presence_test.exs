defmodule AtlasBus.LinkPresenceTest do
  # IS-Atlas-116/148: the link server knows which machine and token digest each link it
  # admitted authenticated with; a machine's link with a digest is gone once none is
  # connected and none was for `absent_ms`, counted from its last disconnect or from the
  # server's start. Time is the test's clock.
  use ExUnit.Case, async: false
  alias AtlasBus.Link

  @secret "private-test-token"
  @old "the-replaced-token"
  @new "the-new-token"
  @absent_ms 90_000

  setup do
    Application.put_env(:atlas_bus, :environment, "test")
    {:ok, clock} = Agent.start_link(fn -> 0 end)
    registered = %{"new-mac" => [sha(@new), sha(@old)], "other-mac" => [sha(@old)]}
    start(clock, registered)
    %{clock: clock, digests: registered}
  end

  defp start(clock, registered) do
    start_supervised!(
      {Link.Server,
       %{
         "port" => 0,
         "tokens" => %{"laptop" => @secret},
         "registered" => fn -> registered end,
         "absent_ms" => @absent_ms,
         "clock" => fn -> Agent.get(clock, & &1) end
       }}
    )
  end

  defp sha(token), do: :crypto.hash(:sha256, token)
  defp at(clock, ms), do: Agent.update(clock, fn _ -> ms end)

  defp linked(machine, token) do
    {:ok, s} =
      :gen_tcp.connect(~c"127.0.0.1", Link.Server.port(), [:binary, packet: :line, active: false])

    hello = %{"environment" => "test", "machine" => machine, "token" => token}
    :ok = :gen_tcp.send(s, Link.encode("hello", hello))
    {:ok, line} = :gen_tcp.recv(s, 0, 5_000)
    assert JSON.decode!(line)["op"] == "welcome"
    s
  end

  # Closes the link and returns once the server handled its end.
  defp unlinked(s) do
    connections = MapSet.size(:sys.get_state(Link.Server).connections)
    :gen_tcp.close(s)

    AtlasTestAwait.until(
      fn -> MapSet.size(:sys.get_state(Link.Server).connections) < connections end,
      wake: {:trace, Link.Server}
    )
  end

  test "a link with a digest is present while connected and for absent_ms after it went", %{
    clock: clock
  } do
    at(clock, @absent_ms)
    assert Link.Server.gone?("new-mac", [sha(@old)])

    s = linked("new-mac", @old)
    at(clock, 10 * @absent_ms)
    refute Link.Server.gone?("new-mac", [sha(@old)])
    refute Link.Server.gone?("new-mac", [sha(@new), sha(@old)])
    # Only that machine's link with that digest: not the new one's, nor another machine's.
    assert Link.Server.gone?("new-mac", [sha(@new)])
    assert Link.Server.gone?("other-mac", [sha(@old)])

    unlinked(s)
    refute Link.Server.gone?("new-mac", [sha(@old)])
    at(clock, 11 * @absent_ms - 1)
    refute Link.Server.gone?("new-mac", [sha(@old)])
    at(clock, 11 * @absent_ms)
    assert Link.Server.gone?("new-mac", [sha(@old)])
  end

  test "while either of two links with the digest is connected it is not gone", %{clock: clock} do
    first = linked("new-mac", @old)
    second = linked("new-mac", @old)
    unlinked(first)
    at(clock, 5 * @absent_ms)
    refute Link.Server.gone?("new-mac", [sha(@old)])
    unlinked(second)
    at(clock, 6 * @absent_ms)
    assert Link.Server.gone?("new-mac", [sha(@old)])
  end

  test "a link the core secret admitted is known by its token's digest too", %{clock: clock} do
    s = linked("laptop", @secret)
    at(clock, 2 * @absent_ms)
    refute Link.Server.gone?("laptop", [sha(@secret)])
    unlinked(s)
    at(clock, 3 * @absent_ms)
    assert Link.Server.gone?("laptop", [sha(@secret)])
  end

  test "after a restart nothing is gone before absent_ms, so its links can come back", %{
    clock: clock,
    digests: digests
  } do
    s = linked("new-mac", @old)
    at(clock, 3 * @absent_ms)
    stop_supervised!(Link.Server)
    :gen_tcp.close(s)

    # Not running: nothing is gone.
    refute Link.Server.gone?("new-mac", [sha(@old)])

    start(clock, digests)
    refute Link.Server.gone?("new-mac", [sha(@old)])
    refute Link.Server.gone?("other-mac", [sha(@old)])
    at(clock, 4 * @absent_ms - 1)
    refute Link.Server.gone?("new-mac", [sha(@old)])

    # Back within absent_ms: present again.
    s = linked("new-mac", @old)
    at(clock, 4 * @absent_ms)
    refute Link.Server.gone?("new-mac", [sha(@old)])
    assert Link.Server.gone?("other-mac", [sha(@old)])
    :gen_tcp.close(s)
  end

  test "a refused hello is no link", %{clock: clock} do
    {:ok, s} =
      :gen_tcp.connect(~c"127.0.0.1", Link.Server.port(), [:binary, packet: :line, active: false])

    hello = %{"environment" => "test", "machine" => "other-mac", "token" => @new}
    :ok = :gen_tcp.send(s, Link.encode("hello", hello))
    {:ok, line} = :gen_tcp.recv(s, 0, 5_000)
    assert JSON.decode!(line)["op"] == "refused"
    :gen_tcp.close(s)
    at(clock, @absent_ms)
    assert Link.Server.gone?("other-mac", [sha(@new)])
  end
end
