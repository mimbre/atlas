defmodule AtlasAgent.RuntimeInstallTest do
  # IS-Atlas-116: `atlas runtime install` makes the machinery by name, links its supervisor
  # and registers only the sha256 of a credential made here, then prints the install
  # command of the release (install-macos.sh), the credential in its environment and never
  # in a process's arguments.
  use ExUnit.Case, async: false
  @moduletag :tmp_dir

  alias AtlasAgent.RuntimeInstall

  @args ~w(--machine new-mac --workers dev1,dev2 --for ada --build master-0123456789ab
           --source https://flow.example.ts.net:7596 --infisical-project-id p-1)

  defmodule Api do
    @moduledoc "Control, as far as the command uses it: what was asked goes to the test."
    def exists(%{test: test, existing: existing}, "machinery", key) do
      send(test, {:exists, key})

      case Map.fetch(existing, key) do
        :error -> :missing
        {:ok, :unavailable} -> {:error, "#{key}: Facts did not answer. timeout"}
        {:ok, _} -> :there
      end
    end

    def get(%{existing: existing}, key) do
      {:ok, %{"key" => key, "values" => %{"credential_sha256" => Map.fetch!(existing, key)}}}
    end

    def put(%{test: test}, kind, values, parent, _cause) do
      send(test, {:put, kind, values, parent})
      {:ok, values["name"]}
    end

    def set(%{test: test, refuse: refuse}, key, values, _cause) do
      send(test, {:set, key, values})

      case refuse do
        false -> {:ok, key}
        :refused -> {:refused, ["only the supervisor sets runs_for, to themselves"]}
        :lost -> {:error, "Control did not answer"}
      end
    end
  end

  # `existing`: the machineries there, each with its stored digest ("" for none).
  defp client(existing \\ %{}, refuse \\ false),
    do: %{env: "prod", test: self(), existing: Map.new(existing), refuse: refuse}

  defp install(options, client, dir), do: RuntimeInstall.run(options, client, Api, dir)

  defp token(made),
    do: Regex.run(~r/ATLAS_WORK_SOURCE_TOKEN='([^']+)'/, made["command"]) |> List.last()

  defp with_as(value, fun) do
    old = System.get_env("ATLAS_AS")
    if value, do: System.put_env("ATLAS_AS", value), else: System.delete_env("ATLAS_AS")

    try do
      fun.()
    after
      if old, do: System.put_env("ATLAS_AS", old), else: System.delete_env("ATLAS_AS")
    end
  end

  test "options: every one checked, the credential never one of them" do
    with_as(nil, fn ->
      assert {:ok, o} = RuntimeInstall.options(@args)
      assert o.machine == "new-mac" and o.workers == ["dev1", "dev2"] and o.for == "ada"
      assert o.git == nil and o.fly == nil
      refute o.renew

      assert {:error, "runtime install needs --infisical-project-id" <> _} =
               RuntimeInstall.options(Enum.drop(@args, -2))

      assert {:error, "--machine must be" <> _} =
               RuntimeInstall.options(["--machine", "Mac Mini" | Enum.drop(@args, 2)])

      assert {:error, "--source must be" <> _} =
               RuntimeInstall.options(
                 Enum.map(@args, fn
                   "https://" <> _ -> "http://flow.example:7596"
                   arg -> arg
                 end)
               )

      assert {:error, "--workers must be" <> _} =
               RuntimeInstall.options(
                 Enum.map(@args, fn
                   "dev1,dev2" -> "dev1,dev1"
                   arg -> arg
                 end)
               )

      assert {:error, "--fly-app and --fly-remote-port go together"} =
               RuntimeInstall.options(@args ++ ["--fly-app", "eyra-atlas"])

      assert {:error, "unknown option --credential" <> _} =
               RuntimeInstall.options(@args ++ ["--credential", "x"])
    end)
  end

  test "an agent cannot: only the supervisor registers a Runtime, as themselves" do
    with_as("coordinator", fn ->
      assert {:error, "atlas runtime install is the supervisor's own" <> _} =
               RuntimeInstall.options(@args)
    end)
  end

  test "it makes the machinery by name, then links its supervisor and the credential's sha256",
       %{tmp_dir: dir} do
    {:ok, o} =
      with_as(nil, fn ->
        RuntimeInstall.options(
          @args ++
            ~w(--git https://code.example.ts.net:7597 --fly-app eyra-atlas --fly-remote-port 7594)
        )
      end)

    assert {:runtime_install, made} = install(o, client(), dir)

    assert_received {:put, "machinery", %{"name" => "new-mac"} = values, nil}
    refute Map.has_key?(values, "credential_sha256")
    assert_received {:set, "new-mac", %{"runs_for" => "ada", "credential_sha256" => sha}}
    assert made["machinery"] == "new-mac"

    [_, credential] = Regex.run(~r/ATLAS_WORK_SOURCE_TOKEN='([^']+)'/, made["command"])
    assert RuntimeInstall.sha256(credential) == sha
    assert byte_size(Base.url_decode64!(credential, padding: false)) == 32

    # The credential is in zsh's environment, not in curl's or zsh's arguments.
    [curl, zsh] = String.split(made["command"], " && ")
    refute curl =~ credential

    assert curl ==
             "curl -fsSLO 'https://github.com/mimbre/atlas/releases/download/atlas-runtime-master-0123456789ab/install-macos.sh'"

    assert zsh ==
             "ATLAS_WORK_SOURCE_TOKEN='#{credential}' zsh install-macos.sh '--build' 'master-0123456789ab' " <>
               "'--environment' 'prod' '--machine' 'new-mac' '--workers' 'dev1,dev2' " <>
               "'--source-url' 'https://flow.example.ts.net:7596' '--infisical-project-id' 'p-1' " <>
               "'--git-url' 'https://code.example.ts.net:7597' '--fly-app' 'eyra-atlas' '--fly-remote-port' '7594'"

    [_, args] = String.split(zsh, " install-macos.sh ")
    refute args =~ credential

    assert RuntimeInstall.text(made) =~ "\n #{made["command"]}\n"
    assert RuntimeInstall.text(made) =~ "INFISICAL_UNIVERSAL_AUTH_CLIENT_ID"
  end

  defp kept(dir), do: Path.join(dir, "prod-new-mac.json")
  defp record(dir), do: dir |> kept() |> File.read!() |> JSON.decode!()

  defp options(extra \\ []),
    do: with_as(nil, fn -> RuntimeInstall.options(@args ++ extra) end) |> elem(1)

  test "a refused registration: nothing of it stored, nothing kept", %{tmp_dir: dir} do
    assert {:refused, [why | _]} = install(options(), client(%{}, :refused), dir)
    assert why == "new-mac has no credential of ada"
    refute File.exists?(kept(dir))
  end

  test "a machinery that is there is refused, unless it gets a new credential", %{tmp_dir: dir} do
    assert {:refused, [why]} = install(options(), client(%{"new-mac" => "old"}), dir)
    assert why =~ "--new-credential"
    refute_received {:put, _, _, _}
    refute_received {:set, _, _}
    assert File.ls!(dir) == []

    assert {:runtime_install, made} =
             install(options(["--new-credential"]), client(%{"new-mac" => "old"}), dir)

    refute_received {:put, _, _, _}
    assert_received {:set, "new-mac", %{"credential_sha256" => sha, "runs_for" => "ada"}}
    assert RuntimeInstall.sha256(token(made)) == sha
  end

  test "Control or Facts not answering: nothing kept, nothing written", %{tmp_dir: dir} do
    for extra <- [[], ["--new-credential"]] do
      assert {:error, "cannot read new-mac, nothing written" <> _} =
               install(options(extra), client(%{"new-mac" => :unavailable}), dir)
    end

    refute_received {:put, _, _, _}
    refute_received {:set, _, _}
    assert File.ls!(dir) == []
  end

  test "the operation is kept 600, each folder it makes 700, until its command is shown",
       %{tmp_dir: tmp} do
    home = Path.join(tmp, "runtime-home")
    dir = Path.join([home, "sources", "_install"])
    assert {:runtime_install, made} = install(options(), client(), dir)
    assert made["pending"] == kept(dir)

    assert %{"credential" => credential, "for" => "ada", "intent" => "create", "observed" => nil} =
             record(dir)

    assert credential == token(made)
    assert Bitwise.band(File.stat!(made["pending"]).mode, 0o777) == 0o600

    for path <- [home, Path.join(home, "sources"), dir],
        do: assert(Bitwise.band(File.stat!(path).mode, 0o777) == 0o700, path)

    :ok = RuntimeInstall.delivered(made)
    refute File.exists?(made["pending"])
  end

  test "a lost answer: run again, the same credential, stored already, is shown without a write",
       %{tmp_dir: dir} do
    # The rotation is stored, but its answer never reaches the command.
    assert {:error, _} =
             install(options(["--new-credential"]), client(%{"new-mac" => "old"}, :lost), dir)

    assert_received {:set, "new-mac", %{"credential_sha256" => sha}}
    assert %{"intent" => "rotate", "observed" => "old"} = record(dir)

    # Run again: Facts holds that digest; shown again, no new rotation, no write.
    assert {:runtime_install, made} = install(options(), client(%{"new-mac" => sha}), dir)
    refute_received {:set, _, _}
    refute_received {:put, _, _, _}
    assert RuntimeInstall.sha256(token(made)) == sha
  end

  test "an interrupted rotation finishes only when asked again, and only over the digest it saw",
       %{tmp_dir: dir} do
    assert {:error, _} =
             install(options(["--new-credential"]), client(%{"new-mac" => "old"}, :lost), dir)

    assert_received {:set, "new-mac", %{"credential_sha256" => sha}}

    # The write never landed (Facts still holds "old"). A plain run does not rotate.
    assert {:refused, [why]} = install(options(), client(%{"new-mac" => "old"}), dir)
    assert why =~ "run it again with --new-credential"
    refute_received {:set, _, _}
    assert File.exists?(kept(dir))

    # Asked again: the same credential, over the digest it saw.
    assert {:runtime_install, made} =
             install(options(["--new-credential"]), client(%{"new-mac" => "old"}), dir)

    assert_received {:set, "new-mac", %{"credential_sha256" => ^sha}}
    assert RuntimeInstall.sha256(token(made)) == sha
  end

  test "stale: a digest changed meanwhile, a machinery gone, another supervisor, a day old",
       %{tmp_dir: dir} do
    rotate = fn ->
      assert {:error, _} =
               install(options(["--new-credential"]), client(%{"new-mac" => "old"}, :lost), dir)

      assert_received {:set, "new-mac", _}
    end

    for {extra, existing, edit, why} <- [
          {["--new-credential"], %{"new-mac" => "other"}, & &1, "changed meanwhile"},
          {["--new-credential"], %{}, & &1, "gone meanwhile"},
          {["--new-credential", "--for", "bea"], %{"new-mac" => "old"}, & &1, "it was for ada"},
          {["--new-credential"], %{"new-mac" => "old"},
           &Map.put(&1, "at", System.os_time(:second) - 2 * 86_400), "older than a day"}
        ] do
      rotate.()
      File.write!(kept(dir), JSON.encode!(edit.(record(dir))))
      options = options(extra)

      assert {:refused, [refusal]} = install(options, client(existing), dir)
      assert refusal =~ "is stale (" and refusal =~ why
      refute_received {:set, _, _}
      refute_received {:put, _, _, _}
      # Removed: the next run starts afresh, with a new credential.
      refute File.exists?(kept(dir))
    end
  end

  test "an interrupted install finishes on its own machinery, never over another digest",
       %{tmp_dir: dir} do
    # Made, but the link and digest never got an answer.
    assert {:error, _} = install(options(), client(%{}, :lost), dir)
    assert_received {:put, "machinery", _, nil}
    assert_received {:set, "new-mac", %{"credential_sha256" => sha}}

    # The machinery is there without a digest: the same credential, no --new-credential.
    assert {:runtime_install, made} = install(options(), client(%{"new-mac" => ""}), dir)
    assert_received {:set, "new-mac", %{"credential_sha256" => ^sha, "runs_for" => "ada"}}
    refute_received {:put, _, _, _}
    assert RuntimeInstall.sha256(token(made)) == sha
    :ok = RuntimeInstall.delivered(made)

    # Again interrupted; meanwhile someone registered another digest on it: stale.
    assert {:error, _} = install(options(), client(%{}, :lost), dir)
    assert {:refused, [why]} = install(options(), client(%{"new-mac" => "other"}), dir)
    assert why =~ "changed meanwhile"
  end

  test "an unreadable kept install stops it before any write", %{tmp_dir: dir} do
    File.write!(kept(dir), "{not json")
    assert {:error, "cannot read the kept install" <> _} = install(options(), client(), dir)
    refute_received {:put, _, _, _}
    refute_received {:set, _, _}
  end

  test "the Runtime home: ATLAS_RUNTIME_HOME, machine.json, or the default; never two", %{
    tmp_dir: user
  } do
    old = System.get_env("ATLAS_RUNTIME_HOME")

    on_exit(fn ->
      if old,
        do: System.put_env("ATLAS_RUNTIME_HOME", old),
        else: System.delete_env("ATLAS_RUNTIME_HOME")
    end)

    System.delete_env("ATLAS_RUNTIME_HOME")

    assert RuntimeInstall.runtime_home(user) ==
             {:ok, Path.join(user, ".local/state/atlas-runtime")}

    File.mkdir_p!(Path.join(user, ".config/atlas-runtime"))

    File.write!(
      Path.join(user, ".config/atlas-runtime/machine.json"),
      ~s({"runtime_home": "/a/home"})
    )

    assert RuntimeInstall.runtime_home(user) == {:ok, "/a/home"}

    System.put_env("ATLAS_RUNTIME_HOME", "/a/home")
    assert RuntimeInstall.runtime_home(user) == {:ok, "/a/home"}
    System.put_env("ATLAS_RUNTIME_HOME", "/b/home")

    assert {:error, "ATLAS_RUNTIME_HOME (/b/home) and machine.json's runtime_home" <> _} =
             RuntimeInstall.runtime_home(user)

    System.put_env("ATLAS_RUNTIME_HOME", "relative")

    assert {:error, "ATLAS_RUNTIME_HOME must be an absolute path"} =
             RuntimeInstall.runtime_home(user)
  end

  test "each command has its own credential" do
    refute RuntimeInstall.credential() == RuntimeInstall.credential()
  end
end
