defmodule AtlasRuntime.Sources.CapabilitiesTest do
  # work_source 0.7.0 (IS-Atlas-116, PR #580 review): a lease's capability is kept where the
  # source's credential is (here a test home, which counts as an unmarked Mac's), 0600 in a
  # 0700 folder, read back only from such a file, and removed once its lease is not held;
  # and the transport's log filter leaves no Lease-Capability header's value in a log event.
  use ExUnit.Case, async: true
  import Bitwise

  alias AtlasRuntime.Sources.{Capabilities, Transport}

  @name "flow-test"

  setup do
    home = Path.join(System.tmp_dir!(), "capabilities-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)
    on_exit(fn -> File.rm_rf!(home) end)
    %{home: home}
  end

  test "kept with the credential, private, read back, and removed once not held", %{home: home} do
    assert Capabilities.get(home, @name, "L~1~a") == nil
    assert :ok = Capabilities.put(home, @name, "L~1~a", "cap-a")
    assert :ok = Capabilities.put(home, @name, "L~2~b", "cap-b")
    assert Capabilities.get(home, @name, "L~1~a") == "cap-a"

    dir = Path.join([home, "sources", @name, "leases"])
    assert (File.stat!(dir).mode &&& 0o777) == 0o700

    for file <- File.ls!(dir) do
      assert (File.stat!(Path.join(dir, file)).mode &&& 0o777) == 0o600
      # Named by the lease id's digest, never by the id.
      refute file =~ "L~"
    end

    # A file another process loosened is not read.
    [loose | _] = File.ls!(dir)
    File.chmod!(Path.join(dir, loose), 0o644)
    assert Enum.count(["L~1~a", "L~2~b"], &(Capabilities.get(home, @name, &1) == nil)) == 1

    assert :ok = Capabilities.keep(home, @name, ["L~2~b"])
    assert Capabilities.get(home, @name, "L~1~a") == nil
    assert length(File.ls!(dir)) == 1
    assert {:error, :invalid_name} = Capabilities.put(home, "../x", "L~1~a", "cap")
  end

  test "the log filter redacts every Lease-Capability header's value" do
    secret = fn -> "Bearer the-token" end

    event = %{
      level: :error,
      meta: %{time: 1},
      msg:
        {:report,
         %{
           request:
             {~c"https://x/v1/leases/L/reports",
              [{~c"authorization", ~c"Bearer the-token"}, {~c"Lease-Capability", ~c"cap-1"}]},
           text: "sent lease-capability: cap-2 and Lease-Capability=cap-3"
         }}
    }

    filtered = Transport.log_filter(event, {secret, make_ref()})
    text = inspect(filtered, limit: :infinity, printable_limit: :infinity)

    for value <- ["the-token", "cap-1", "cap-2", "cap-3"], do: refute(text =~ value)
    assert text =~ "[redacted]"
  end
end
