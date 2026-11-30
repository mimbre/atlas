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
    def get(%{test: test, existing: existing}, key) do
      send(test, {:get, key})

      case Map.fetch(existing, key) do
        {:ok, sha} -> {:ok, %{"key" => key, "values" => %{"credential_sha256" => sha}}}
        :error -> {:error, "#{key} not found"}
      end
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

  test "a refused registration says the machinery is made without a credential", %{tmp_dir: dir} do
    {:ok, o} = with_as(nil, fn -> RuntimeInstall.options(@args) end)
    assert {:refused, [why | _]} = install(o, client(%{}, :refused), dir)
    assert why == "new-mac is made, but has no credential of ada"
  end

  test "a machinery that is there is refused, unless it gets a new credential", %{tmp_dir: dir} do
    {:ok, o} = with_as(nil, fn -> RuntimeInstall.options(@args) end)
    assert {:refused, [why]} = install(o, client(%{"new-mac" => "old"}), dir)
    assert why =~ "--new-credential"
    refute_received {:put, _, _, _}
    refute_received {:set, _, _}
    assert File.ls!(dir) == []

    {:ok, o} = with_as(nil, fn -> RuntimeInstall.options(@args ++ ["--new-credential"]) end)
    assert {:runtime_install, made} = install(o, client(%{"new-mac" => "old"}), dir)
    refute_received {:put, _, _, _}
    assert_received {:set, "new-mac", %{"credential_sha256" => sha, "runs_for" => "ada"}}
    assert RuntimeInstall.sha256(token(made)) == sha
  end

  test "the credential is kept, 600 in a 700 folder, until its command is shown", %{tmp_dir: tmp} do
    dir = Path.join(tmp, "pending")
    {:ok, o} = with_as(nil, fn -> RuntimeInstall.options(@args) end)
    assert {:runtime_install, made} = install(o, client(), dir)
    assert made["pending"] == Path.join(dir, "prod-new-mac.credential")
    assert File.read!(made["pending"]) == token(made)
    assert Bitwise.band(File.stat!(made["pending"]).mode, 0o777) == 0o600
    assert Bitwise.band(File.stat!(dir).mode, 0o777) == 0o700

    :ok = RuntimeInstall.delivered(made)
    refute File.exists?(made["pending"])
  end

  test "a lost answer: run again, the same credential, stored already, is shown without a write",
       %{tmp_dir: dir} do
    {:ok, o} = with_as(nil, fn -> RuntimeInstall.options(@args ++ ["--new-credential"]) end)

    # The rotation is stored, but its answer never reaches the command.
    assert {:error, _} = install(o, client(%{"new-mac" => "old"}, :lost), dir)
    assert_received {:set, "new-mac", %{"credential_sha256" => sha}}

    # Run again (also without --new-credential): Facts holds that digest; no new rotation.
    {:ok, plain} = with_as(nil, fn -> RuntimeInstall.options(@args) end)
    assert {:runtime_install, made} = install(plain, client(%{"new-mac" => sha}), dir)
    refute_received {:set, _, _}
    refute_received {:put, _, _, _}
    assert RuntimeInstall.sha256(token(made)) == sha
  end

  test "an interrupted install: run again, it finishes the same registration", %{tmp_dir: dir} do
    {:ok, o} = with_as(nil, fn -> RuntimeInstall.options(@args) end)

    # Made, but the link and digest never got an answer.
    assert {:error, _} = install(o, client(%{}, :lost), dir)
    assert_received {:put, "machinery", _, nil}
    assert_received {:set, "new-mac", %{"credential_sha256" => sha}}

    # The machinery is there without a digest: no --new-credential needed, the same one.
    assert {:runtime_install, made} = install(o, client(%{"new-mac" => ""}), dir)
    assert_received {:set, "new-mac", %{"credential_sha256" => ^sha, "runs_for" => "ada"}}
    refute_received {:put, _, _, _}
    assert RuntimeInstall.sha256(token(made)) == sha
  end

  test "each command has its own credential" do
    refute RuntimeInstall.credential() == RuntimeInstall.credential()
  end
end
