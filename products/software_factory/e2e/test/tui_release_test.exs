defmodule AtlasE2E.TuiReleaseTest do
  # A newer Control version is informational; a live TUI keeps its connection and
  # remains navigable. The clone preserves the normal bin/atlas startup path.
  use ExUnit.Case, async: true

  @root Path.expand("../../../..", __DIR__)
  @moduletag timeout: 600_000
  @identity [
    {"GIT_AUTHOR_NAME", "atlas test"},
    {"GIT_AUTHOR_EMAIL", "test@atlas"},
    {"GIT_COMMITTER_NAME", "atlas test"},
    {"GIT_COMMITTER_EMAIL", "test@atlas"}
  ]

  defp git(dir, args, env \\ []) do
    {out, 0} = System.cmd("git", ["-C", dir | args], env: env, stderr_to_stdout: true)
    String.trim(out)
  end

  defp tmp! do
    dir = Path.join(System.tmp_dir!(), "atlas-release-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    # Resolved, as bin/atlas resolves its own checkout (/var → /private/var on macOS).
    {real, 0} = System.cmd("/bin/sh", ["-c", ~s(cd "$0" && pwd -P), dir])
    String.trim(real)
  end

  # `{dir, clone, upstream}`: a main clone on develop of this working tree.
  defp main_clone! do
    dir = tmp!()
    index = Path.join(dir, "index")
    File.cp!(git(@root, ["rev-parse", "--path-format=absolute", "--git-path", "index"]), index)
    git(@root, ["add", "-A"], [{"GIT_INDEX_FILE", index}])
    tree = git(@root, ["write-tree"], [{"GIT_INDEX_FILE", index}])
    commit = git(@root, ["commit-tree", tree, "-m", "the tree under test"], @identity)
    upstream = Path.join(dir, "up.git")
    git(dir, ["init", "-q", "--bare", upstream])

    git(@root, [
      "-c",
      "core.hooksPath=/dev/null",
      "push",
      "-q",
      upstream,
      "#{commit}:refs/heads/develop"
    ])

    clone = Path.join(dir, "atlas")
    git(dir, ["clone", "-q", "-b", "develop", upstream, clone])
    {dir, clone, upstream}
  end

  # The test Control: a loopback listener, and settings of an environment on this Mac
  # whose Control it is.
  defp control!(dir) do
    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :line,
        active: false,
        ip: {127, 0, 0, 1},
        reuseaddr: true
      ])

    {:ok, {_, port}} = :inet.sockname(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)
    file = Path.join(dir, "test.json")

    settings = %{
      "env" => "test",
      "actors" => %{"decider" => "melle"},
      "control" => %{"host" => "127.0.0.1", "port" => port},
      "rela" => %{
        "url" => "http://127.0.0.1:2/api/v1",
        "port" => 2,
        "data" => Path.join(dir, "rela"),
        "bin" => Path.join(dir, "bin")
      },
      "facts" => %{"data" => Path.join(dir, "beam")},
      "reconcile_seconds" => 60
    }

    File.write!(file, JSON.encode!(settings))
    {listener, file}
  end

  describe "a real TUI under bin/atlas, in tmux" do
    @describetag skip: is_nil(System.find_executable("tmux"))

    test "a newer Control leaves the same session connected and usable" do
      {dir, clone, _upstream} = main_clone!()
      {listener, file} = control!(dir)
      server = "atlas-release-#{System.unique_integer([:positive])}"
      on_exit(fn -> System.cmd("tmux", ["-L", server, "kill-server"], stderr_to_stdout: true) end)

      command =
        "cd #{clone} && ATLAS_NO_UPDATE=1 ATLAS_ENV_FILE=#{file} bin/atlas tui --env test"

      tmux(server, ["new-session", "-d", "-s", "console", "-x", "120", "-y", "30", command])
      {socket, hello} = hello(listener, 120_000)
      welcome(socket, hello, "/k/widget", "99.0.0")
      assert %{"op" => "open", "to" => "/k/widget"} = read(socket)
      send_message(socket, content("/k/widget"))
      see(server, "▸ Widgets")
      see(server, "test speaks 99.0")

      tmux(server, ["send-keys", "-t", "console", "Tab"])
      assert %{"op" => "open", "to" => "/k/part"} = read(socket)
      send_message(socket, content("/k/part"))
      see(server, "▸ Parts")
    end
  end

  # The test Control's side.

  # A client's hello, and its socket. bin/atlas first sees whether Control answers (a
  # connection that closes unsaid): that is no client.
  defp hello(listener, wait) do
    {:ok, socket} = :gen_tcp.accept(listener, wait)

    case :gen_tcp.recv(socket, 0, 10_000) do
      {:ok, line} -> {socket, JSON.decode!(line)}
      {:error, :closed} -> hello(listener, wait)
    end
  end

  defp send_message(socket, message), do: :gen_tcp.send(socket, [JSON.encode!(message), "\n"])

  defp read(socket) do
    {:ok, line} = :gen_tcp.recv(socket, 0, 10_000)
    JSON.decode!(line)
  end

  # Welcome on Control's contract, the compatibility page, then boot.
  defp welcome(socket, %{"op" => "hello", "spec" => spec}, start, control) do
    send_message(socket, %{
      "op" => "welcome",
      "surface" => "console",
      "env" => "test",
      "spec" => control
    })

    send_message(socket, content("/"))
    assert %{"op" => "boot"} = read(socket)
    send_message(socket, shell(spec, start))
  end

  defp shell(spec, start) do
    %{
      "op" => "boot",
      "title" => "Atlas Console",
      "env" => "test",
      "spec" => spec,
      "revision" => "fixture",
      "initial_to" => start,
      "tabs" => [
        %{"id" => "widgets", "label" => "Widgets", "to" => "/k/widget", "section" => "work"},
        %{"id" => "parts", "label" => "Parts", "to" => "/k/part", "section" => "work"}
      ]
    }
  end

  defp content(path) do
    actions = [
      action("next", "Tab", "tab_next", path),
      action("previous", "Shift+Tab", "tab_previous", path)
    ]

    %{
      "op" => "page",
      "path" => path,
      "title" => "Widgets",
      "reason" => "open",
      "actions_revision" => "fixture",
      "blocks" => [
        %{
          "id" => "list",
          "type" => "list",
          "props" => %{
            "title" => "Widgets",
            "rows" => [%{"id" => "W1", "label" => "First widget", "to" => "/k/widget/W1"}]
          }
        }
        | actions
      ],
      "markup" => [
        %{
          "kind" => "legend",
          "start" => "next",
          "end" => "previous",
          "props" => %{"title" => "Navigation", "context" => "browse"}
        }
      ]
    }
  end

  defp action(id, key, name, path) do
    %{
      "id" => id,
      "type" => "console_action",
      "props" => %{
        "label" => id,
        "keys" => [key],
        "operation" => %{"name" => name},
        "available" => true,
        "scope" => %{"page" => path, "revision" => "fixture", "context" => "browse"}
      }
    }
  end

  # The screen.

  defp tmux(server, args) do
    {output, 0} = System.cmd("tmux", ["-L", server | args], stderr_to_stdout: true)
    output
  end

  defp screen(server), do: tmux(server, ["capture-pane", "-p", "-t", "console"])

  # The screen once it shows `expected`, read again whenever tmux says the pane changed: a
  # control-mode client of the session (its `%output` lines) is the wake source.
  defp see(server, expected) do
    AtlasTestAwait.until(
      fn ->
        screen = screen(server)
        if String.contains?(screen, expected), do: screen
      end,
      wake:
        {:subscribe,
         fn ->
           Port.open({:spawn_executable, System.find_executable("tmux")}, [
             :binary,
             args: ["-L", server, "-C", "attach", "-t", "console"]
           ])
         end},
      cap: 300_000,
      label: "the screen to show #{inspect(expected)}",
      state: fn -> %{screen: screen(server)} end
    )
  end
end
