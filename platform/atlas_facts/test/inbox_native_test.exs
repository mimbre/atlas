defmodule AtlasFacts.InboxNativeTest do
  use ExUnit.Case, async: false
  alias AtlasFacts.{Inbox, NativeRela}
  @moduletag :tmp_dir
  @moduletag :integration
  @root NativeRela.root()
  @moduletag skip: not NativeRela.available?()

  test "real Rela retains occurrence and viewer receipt through restart and re-entry", %{
    tmp_dir: dir
  } do
    python = System.get_env("ATLAS_CONFIG_PYTHON") || "python3"

    {output, code} =
      System.cmd(
        python,
        [
          Path.join(@root, "platform/atlas_facts/rela/scripts/config.py"),
          "copy",
          "--root",
          Path.join(@root, "products/software_factory/model/targets/rela"),
          "--data",
          dir
        ],
        stderr_to_stdout: true
      )

    assert code == 0, output
    {rela, pid, process} = NativeRela.start(dir)
    member = {"open", "widget", "I-native", nil}
    assert {:ok, :changed} = Inbox.reconcile(rela, [member], "baseline")
    assert {:ok, [first]} = Inbox.active(rela, "alice")
    assert {:ok, receipt} = Inbox.mark(rela, "alice", first["key"])
    System.cmd("kill", ["-TERM", to_string(pid)])
    assert_receive {^process, {:exit_status, _}}, 2_000
    {fresh, _, _} = NativeRela.start(dir)
    assert {:ok, [restored]} = Inbox.active(fresh, "alice")
    assert restored["key"] == first["key"]
    assert restored["read"]
    assert {:ok, ^receipt} = Inbox.mark(fresh, "alice", first["key"])
    assert {:ok, [other]} = Inbox.active(fresh, "bob")
    refute other["read"]
    assert {:ok, :changed} = Inbox.reconcile(fresh, [], "transition")
    assert {:ok, :changed} = Inbox.reconcile(fresh, [member], "transition")
    assert {:ok, [replacement]} = Inbox.active(fresh, "alice")
    refute replacement["key"] == first["key"]
    refute replacement["read"]
  end
end
