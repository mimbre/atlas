defmodule AtlasAgent.RuntimeInstallTest do
  # IS-Atlas-116: `atlas runtime install` makes the machinery by name, links its supervisor
  # and registers only the sha256 of a credential made here, then prints the install
  # command of the release (install-macos.sh), the credential in its environment and never
  # in a process's arguments.
  use ExUnit.Case, async: false

  alias AtlasAgent.RuntimeInstall

  @base ~w(--machine new-mac --workers dev1,dev2 --for ada --build master-0123456789ab
           --source https://flow.example.ts.net:7596)
  @tailnet ~w(--bus-host atlas-prod.example.ts.net --bus-port 7594)
  @fly ~w(--fly-app eyra-atlas --fly-remote-port 7594)
  @args @base ++ @tailnet ++ ~w(--infisical-project-id p-1)

  defmodule Api do
    @moduledoc """
    Control, as far as the command uses it: what was asked goes to the test. `existing`:
    the machineries there, each with its stored digest; `answer`: what a write gets
    (`:ok`, `:refused` (the set), `:lost`; `{:lost_on, :put | :set}` loses only that one).
    """
    def exists(%{test: test, existing: existing}, "machinery", key) do
      send(test, {:exists, key})

      case Map.fetch(existing, key) do
        :error -> :missing
        {:ok, :unavailable} -> {:error, "#{key}: Facts did not answer. timeout"}
        {:ok, _} -> :there
      end
    end

    def put(%{test: test} = client, kind, values, parent, _cause) do
      send(test, {:put, kind, values, parent})
      answer(client, :put, {:ok, values["name"]})
    end

    def set(client, key, values, cause), do: set(client, key, values, cause, %{})

    # The form shows what a concurrent writer stored meanwhile (`stored_meanwhile`).
    def set(%{test: test} = client, key, values, _cause, expect) do
      send(test, {:set, key, values, expect})

      shown = %{
        "credential_sha256" => client[:stored_meanwhile] || "",
        "bus_credential_sha256" => client[:stored_meanwhile] || ""
      }

      if Enum.all?(expect, fn {name, value} -> shown[name] == value end),
        do: answer(client, :set, {:ok, key}),
        else: {:refused, ["#{key}: credential_sha256 changed meanwhile; not written"]}
    end

    defp answer(%{answer: answer}, step, ok) do
      case answer do
        :ok ->
          ok

        :refused when step == :set ->
          {:refused, ["only the supervisor sets runs_for, to themselves"]}

        :refused ->
          ok

        :lost ->
          {:error, "Control did not answer"}

        {:lost_on, ^step} ->
          {:error, "Control did not answer"}

        {:lost_on, _other} ->
          ok
      end
    end
  end

  defp client(existing \\ %{}, answer \\ :ok, more \\ %{}),
    do: Map.merge(%{env: "prod", test: self(), existing: Map.new(existing), answer: answer}, more)

  defp install(options, client), do: RuntimeInstall.run(options, client, Api)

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
      assert o.git == nil and o.fly == nil and o.bus == {"atlas-prod.example.ts.net", "7594"}
      refute o.renew

      # Without a Fly proxy the Mac needs no Infisical identity; a Fly proxy does.
      assert {:ok, %{infisical_project_id: nil}} = RuntimeInstall.options(@base ++ @tailnet)

      assert {:error, "--fly-app needs --infisical-project-id" <> _} =
               RuntimeInstall.options(@base ++ @fly)

      assert {:ok, %{fly: {"eyra-atlas", "7594"}, bus: nil}} =
               RuntimeInstall.options(@base ++ @fly ++ ~w(--infisical-project-id p-1))

      # Exactly one route to the Bus, and never the Mac's loopback without a Fly proxy.
      assert {:error, "the Bus needs a route" <> _} = RuntimeInstall.options(@base)

      assert {:error, "one Bus route" <> _} =
               RuntimeInstall.options(@args ++ @fly)

      for host <- ["127.0.0.1", "localhost", "::1"] do
        assert {:error, "--bus-host is the core's TLS edge" <> _} =
                 RuntimeInstall.options(@base ++ ["--bus-host", host, "--bus-port", "7595"])
      end

      assert {:error, "--bus-host and --bus-port go together"} =
               RuntimeInstall.options(@base ++ ~w(--bus-host atlas-prod.example.ts.net))

      assert {:error, "--bus-host must be a host name" <> _} =
               RuntimeInstall.options(@base ++ ["--bus-host", "a b", "--bus-port", "7594"])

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
               RuntimeInstall.options(
                 @base ++ ~w(--infisical-project-id p-1 --fly-app eyra-atlas)
               )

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

  test "it makes the machinery by name, then links its supervisor and the credential's sha256" do
    {:ok, o} =
      with_as(nil, fn ->
        RuntimeInstall.options(
          @base ++
            ~w(--infisical-project-id p-1 --git https://code.example.ts.net:7597) ++ @fly
        )
      end)

    assert {:runtime_install, made} = install(o, client())

    assert_received {:put, "machinery", %{"name" => "new-mac"} = values, nil}
    refute Map.has_key?(values, "credential_sha256")

    assert_received {:set, "new-mac",
                     %{
                       "runs_for" => "ada",
                       "credential_sha256" => sha,
                       "bus_credential_sha256" => bus_sha
                     }, _}

    assert made["machinery"] == "new-mac"

    [_, credential] = Regex.run(~r/ATLAS_WORK_SOURCE_TOKEN='([^']+)'/, made["command"])
    [_, bus] = Regex.run(~r/ATLAS_BUS_TOKEN='([^']+)'/, made["command"])
    assert RuntimeInstall.sha256(credential) == sha
    assert RuntimeInstall.sha256(bus) == bus_sha
    assert byte_size(Base.url_decode64!(credential, padding: false)) == 32
    assert byte_size(Base.url_decode64!(bus, padding: false)) == 32
    # Two credentials: the Bus link's is not the work source's.
    refute bus == credential

    # The credentials are in zsh's environment, not in curl's or zsh's arguments.
    [curl, zsh] = String.split(made["command"], " && ")
    refute curl =~ credential
    refute curl =~ bus

    assert curl ==
             "curl -fsSLO 'https://github.com/mimbre/atlas/releases/download/atlas-runtime-master-0123456789ab/install-macos.sh'"

    assert zsh ==
             "ATLAS_WORK_SOURCE_TOKEN='#{credential}' ATLAS_BUS_TOKEN='#{bus}' zsh install-macos.sh " <>
               "'--build' 'master-0123456789ab' " <>
               "'--environment' 'prod' '--machine' 'new-mac' '--workers' 'dev1,dev2' " <>
               "'--source-url' 'https://flow.example.ts.net:7596' " <>
               "'--git-url' 'https://code.example.ts.net:7597' '--infisical-project-id' 'p-1' " <>
               "'--fly-app' 'eyra-atlas' '--fly-remote-port' '7594'"

    [_, args] = String.split(zsh, " install-macos.sh ")
    refute args =~ credential
    refute args =~ bus

    assert RuntimeInstall.text(made) =~ "\n #{made["command"]}\n"
    assert RuntimeInstall.text(made) =~ "INFISICAL_UNIVERSAL_AUTH_CLIENT_ID"
  end

  defp options(extra \\ []),
    do: with_as(nil, fn -> RuntimeInstall.options(@args ++ extra) end) |> elem(1)

  test "a plain install registers only over no digest: never one stored meanwhile" do
    assert {:runtime_install, _} = install(options(), client())

    assert_received {:set, "new-mac", %{"credential_sha256" => _, "bus_credential_sha256" => _},
                     %{"credential_sha256" => "", "bus_credential_sha256" => ""}}

    # Made by another run just before this one registered: refused, nothing replaced.
    assert {:refused, [_, why]} =
             install(options(), client(%{}, :ok, %{stored_meanwhile: "other"}))

    assert why =~ "changed meanwhile; not written"
  end

  test "a refused registration says so" do
    assert {:refused, [why | _]} = install(options(), client(%{}, :refused))
    assert why == "this attempt did not register its credential on new-mac for ada"
  end

  test "a machinery that is there is refused, unless it gets a new credential" do
    assert {:refused, [why]} = install(options(), client(%{"new-mac" => "old"}))
    assert why =~ "--new-credential"
    refute_received {:put, _, _, _}
    refute_received {:set, _, _, _}

    assert {:runtime_install, made} =
             install(options(~w(--new-credential --quiesced)), client(%{"new-mac" => "old"}))

    refute_received {:put, _, _, _}
    # An explicit rotation: over whatever is stored.
    assert_received {:set, "new-mac", %{"credential_sha256" => sha, "runs_for" => "ada"}, expect}
    assert expect == %{}
    assert RuntimeInstall.sha256(token(made)) == sha
  end

  test "Control or Facts not answering the read: nothing written, and it says so" do
    for extra <- [[], ~w(--new-credential --quiesced)] do
      assert {:error, "cannot read new-mac, nothing written" <> _} =
               install(options(extra), client(%{"new-mac" => :unavailable}))
    end

    refute_received {:put, _, _, _}
    refute_received {:set, _, _, _}
  end

  test "a lost answer after a write: ambiguous, said so, no credential shown, no retry" do
    for {extra, existing, answer} <- [
          {[], %{}, {:lost_on, :put}},
          {[], %{}, {:lost_on, :set}},
          {~w(--new-credential --quiesced), %{"new-mac" => "old"}, :lost}
        ] do
      assert {:error, why} = install(options(extra), client(existing, answer))
      assert why =~ "was lost"
      assert why =~ "may or may not have been registered, and this one is not shown again"
      # The recovery says to quiesce the Runtime first: a new credential revokes its own.
      assert why =~ "--new-credential --quiesced"
      assert why =~ "atlas-runtime service drain"
      refute why =~ ~r/[A-Za-z0-9_-]{43}/
    end

    # Run again without --new-credential: the machinery is there, so it is refused: never an
    # implicit rotation.
    assert {:refused, [refusal]} = install(options(), client(%{"new-mac" => ""}))
    assert refusal =~ "--new-credential --quiesced"
    assert refusal =~ "atlas-runtime service drain"
  end

  test "a new credential only for a Runtime quiesced first: refused before anything is read or written" do
    assert {:error, why} =
             with_as(nil, fn -> RuntimeInstall.options(@args ++ ["--new-credential"]) end)

    assert why =~ "--new-credential needs --quiesced; nothing read or written"
    assert why =~ "atlas-runtime service drain"
    assert why =~ "until no slot is busy"
    refute_received {:exists, _}
    refute_received {:set, _, _, _}

    assert {:error, "--quiesced goes only with --new-credential"} =
             with_as(nil, fn -> RuntimeInstall.options(@args ++ ["--quiesced"]) end)

    assert RuntimeInstall.usage() =~ "--new-credential --quiesced"
    assert RuntimeInstall.usage() =~ "atlas-runtime service drain"
  end

  test "after a new credential it says how to restart, check and resume the Runtime" do
    assert {:runtime_install, made} =
             install(options(~w(--new-credential --quiesced)), client(%{"new-mac" => "old"}))

    text = RuntimeInstall.text(made)
    assert text =~ "given a new credential"
    assert text =~ "atlas-runtime service stop"
    assert text =~ "launchctl kickstart gui/$(id -u)/com.mimbre.atlas-runtime"
    assert text =~ "atlas get new-mac"
    assert text =~ "runtime_incarnation"
    assert text =~ "atlas-runtime service resume"
    assert text =~ "one that was drained before stays so"

    # A first install says nothing of a restart.
    assert {:runtime_install, first} = install(options(), client())
    refute RuntimeInstall.text(first) =~ "service resume"
    assert RuntimeInstall.text(first) =~ "atlas set new-mac configuration=@policy.json"
  end

  test "over the tailnet, with no Fly proxy: the Bus address given, no Infisical identity asked" do
    args = @base ++ @tailnet
    {:ok, o} = with_as(nil, fn -> RuntimeInstall.options(args) end)
    assert {:runtime_install, made} = install(o, client())
    assert made["command"] =~ "'--bus-host' 'atlas-prod.example.ts.net' '--bus-port' '7594'"
    refute made["command"] =~ "--infisical-project-id"
    refute RuntimeInstall.text(made) =~ "INFISICAL"
  end

  test "each command has its own credential" do
    refute RuntimeInstall.credential() == RuntimeInstall.credential()
  end
end
