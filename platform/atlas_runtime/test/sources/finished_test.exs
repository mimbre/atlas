defmodule AtlasRuntime.Sources.FinishedTest do
  # A puller's finished leases: marked in the Runtime home, read back for the leases asked
  # about, and the marks of leases no record names any more removed.
  use ExUnit.Case, async: true

  alias AtlasRuntime.Sources.Finished

  @name "flow-test"

  setup do
    home = Path.join(System.tmp_dir!(), "finished-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)
    on_exit(fn -> File.rm_rf!(home) end)
    %{home: home}
  end

  test "marked, read back for the leases asked about, and removed once no record names them",
       %{home: home} do
    assert Finished.among(home, @name, ["L~1~a"]) == MapSet.new()
    assert :ok = Finished.put(home, @name, "L~1~a")
    assert :ok = Finished.put(home, @name, "L~2~b")

    assert Finished.among(home, @name, ["L~1~a", "L~2~b", "L~3~c"]) ==
             MapSet.new(["L~1~a", "L~2~b"])

    # Named by the lease id's digest, never by the id.
    dir = Path.join([home, "sources", @name, "finished"])
    refute Enum.any?(File.ls!(dir), &(&1 =~ "L~"))

    assert :ok = Finished.keep(home, @name, ["L~2~b", "L~3~c"])
    assert Finished.among(home, @name, ["L~1~a", "L~2~b"]) == MapSet.new(["L~2~b"])
    assert {:error, :invalid_name} = Finished.put(home, "../x", "L~1~a")
  end
end
