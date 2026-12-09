defmodule AtlasFacts.RelaEventsNativeTest do
  @moduledoc """
  rela's change feed against the pinned rela: its response never ends, so it must not hold
  up Facts' own requests to the same rela, which would each wait for their timeout. As Facts
  starts: it reads rela first (a kept-alive connection), then opens the feed.
  """
  use ExUnit.Case, async: false
  alias AtlasFacts.{NativeRela, Rela}
  @moduletag :tmp_dir
  # Needs rela-server-headless-sqlite and platform/atlas_facts/rela/scripts/config.py (Python with PyYAML).
  @moduletag :integration
  @root NativeRela.root()
  @moduletag skip: not NativeRela.available?()

  test "requests to rela are answered at once while its change feed is open", %{tmp_dir: dir} do
    python = System.get_env("ATLAS_CONFIG_PYTHON") || "python3"
    project = Path.join(@root, "products/software_factory/model/targets/rela")
    config = Path.join(@root, "platform/atlas_facts/rela/scripts/config.py")

    {output, code} =
      System.cmd(python, [config, "copy", "--root", project, "--data", dir],
        stderr_to_stdout: true
      )

    assert code == 0, output
    {{Rela.Http, url} = rela, _pid, _process} = NativeRela.start(dir)
    {:ok, description} = Rela.description(rela)
    plural = description["entities"] |> Map.values() |> hd() |> Map.fetch!("plural")

    feed = start_supervised!({Rela.Events, url: url, notify: self()})
    # The feed's request is out once the feed handled its first message (`:open`).
    :sys.get_state(feed)

    for _ <- 1..5 do
      {micros, answer} = :timer.tc(fn -> Rela.list(rela, plural) end)
      assert {:ok, _} = answer
      assert micros < 1_000_000
    end
  end
end
