defmodule AtlasAgent.RuntimeInstallTest do
  # IS-Atlas-116: `atlas runtime install` makes the machinery by name, links its supervisor
  # and registers only the sha256 of two credentials made here (the work source's and the
  # Bus link's), then prints the install command of the release (install-macos.sh), which
  # holds neither: it asks for them on the terminal (--ask-tokens), and the two tokens are
  # printed apart, labelled, to paste there. No shell input or history ever holds one.
  use ExUnit.Case, async: false

  alias AtlasAgent.RuntimeInstall

  @base ~w(--machine new-mac --workers dev1,dev2 --for ada --build master-0123456789ab
           --source https://flow.example.ts.net:7596)
  @tailnet ~w(--bus-host atlas-prod.example.ts.net --bus-port 7594)
  @args @base ++ @tailnet
  @now ~U[2026-12-01 12:00:00Z]

  defmodule Api do
    @moduledoc """
    Control, as far as the command uses it: what was asked goes to the test. `existing`:
    the machineries there, each with its stored digests (a string: the same for both);
    `answer`: what a write gets (`:ok`, `:refused` (the set), `:lost`; `{:lost_on, :put |
    :set}` loses only that one).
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

    @fields ~w(credential_sha256 bus_credential_sha256 previous_credential_sha256
               previous_bus_credential_sha256 previous_until handed_off_sha256)

    # The machinery's fields: a string `s` stands for digests `s` and `s-bus`, no overlap.
    def stored(client, key) do
      blank = Map.new(@fields, &{&1, ""})

      case client[:stored_meanwhile] || client.existing[key] || "" do
        "" ->
          blank

        digest when is_binary(digest) ->
          %{blank | "credential_sha256" => digest, "bus_credential_sha256" => digest <> "-bus"}

        %{} = fields ->
          Map.merge(blank, fields)
      end
    end

    # The change form as Control shows it: the supervisor's fields to fill in and Flow's
    # handoff read-only (the machinery's guards), but those an older Control does not show
    # (`not_shown`).
    def change_form(client, key) do
      fields = stored(Map.delete(client, :stored_meanwhile), key)

      inputs =
        for {name, value} <- fields,
            name not in (client[:not_shown] || []),
            do: %{"name" => name, "kind" => kind(name), "value" => value}

      {:ok, %{"inputs" => [%{"name" => "_key", "kind" => "readonly", "value" => key} | inputs]}}
    end

    defp kind("handed_off_sha256"), do: "readonly"
    defp kind(_name), do: "text"

    def set(client, key, values, cause), do: set(client, key, values, cause, %{})

    # The form shows what a concurrent writer stored meanwhile (`stored_meanwhile`).
    def set(%{test: test} = client, key, values, _cause, expect) do
      send(test, {:set, key, values, expect})
      shown = stored(client, key)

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

  defp install(options, client), do: RuntimeInstall.run(options, client, Api, fn -> @now end)

  defp token(made), do: made["tokens"]["work_source"]

  defp with_as(value, fun) do
    old = System.get_env("ATLAS_AS")
    if value, do: System.put_env("ATLAS_AS", value), else: System.delete_env("ATLAS_AS")

    try do
      fun.()
    after
      if old, do: System.put_env("ATLAS_AS", old), else: System.delete_env("ATLAS_AS")
    end
  end

  defp options(extra \\ []),
    do: with_as(nil, fn -> RuntimeInstall.options(@args ++ extra) end) |> elem(1)

  test "options: every one checked, the credential never one of them" do
    with_as(nil, fn ->
      assert {:ok, o} = RuntimeInstall.options(@args)
      assert o.machine == "new-mac" and o.workers == ["dev1", "dev2"] and o.for == "ada"
      assert o.git == nil and o.bus == {"atlas-prod.example.ts.net", "7594"}
      refute o.renew or o.revoke

      # The Bus only over the core's TLS edge: never without it, never to loopback.
      assert {:error, "runtime install needs --bus-host and --bus-port" <> _} =
               RuntimeInstall.options(@base)

      for host <- ["127.0.0.1", "localhost", "::1"] do
        assert {:error, "--bus-host is the core's TLS edge" <> _} =
                 RuntimeInstall.options(@base ++ ["--bus-host", host, "--bus-port", "7595"])
      end

      # No Fly proxy, no Infisical: a registered Bus token never goes over a plain route.
      for extra <- [~w(--fly-app eyra-atlas), ~w(--infisical-project-id p-1)] do
        assert {:error, "unknown option --" <> _} = RuntimeInstall.options(@args ++ extra)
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

      assert {:error, "--revoke-old goes only with --new-credential"} =
               RuntimeInstall.options(@args ++ ["--revoke-old"])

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

  test "it makes the machinery by name, then links its supervisor and the credentials' sha256" do
    {:ok, o} =
      with_as(nil, fn ->
        RuntimeInstall.options(@args ++ ~w(--git https://code.example.ts.net:7597))
      end)

    assert {:runtime_install, made} = install(o, client())

    assert_received {:put, "machinery", %{"name" => "new-mac"} = values, nil}
    refute Map.has_key?(values, "credential_sha256")

    assert_received {:set, "new-mac",
                     %{
                       "runs_for" => "ada",
                       "credential_sha256" => sha,
                       "bus_credential_sha256" => bus_sha
                     } = registered, _}

    refute Map.has_key?(registered, "previous_credential_sha256")
    assert made["machinery"] == "new-mac"

    %{"work_source" => credential, "bus" => bus} = made["tokens"]
    assert RuntimeInstall.sha256(credential) == sha
    assert RuntimeInstall.sha256(bus) == bus_sha
    assert byte_size(Base.url_decode64!(credential, padding: false)) == 32
    assert byte_size(Base.url_decode64!(bus, padding: false)) == 32
    # Two credentials: the Bus link's is not the work source's.
    refute bus == credential

    # The command holds no credential: pasted into a shell, its history keeps it whole.
    command = made["command"]
    refute command =~ credential
    refute command =~ bus
    refute command =~ "TOKEN"

    assert command ==
             "curl -fsSLO 'https://github.com/mimbre/atlas/releases/download/atlas-runtime-master-0123456789ab/install-macos.sh' " <>
               "&& zsh install-macos.sh " <>
               "'--build' 'master-0123456789ab' " <>
               "'--environment' 'prod' '--machine' 'new-mac' '--workers' 'dev1,dev2' " <>
               "'--source-url' 'https://flow.example.ts.net:7596' " <>
               "'--git-url' 'https://code.example.ts.net:7597' " <>
               "'--bus-host' 'atlas-prod.example.ts.net' '--bus-port' '7594' '--ask-tokens'"

    # The tokens apart from it, labelled, after it, each on a line of its own.
    text = RuntimeInstall.text(made)
    assert [above, below] = String.split(text, "\n  #{command}\n")
    refute above =~ credential or above =~ bus
    assert below =~ "\n  work source token:  #{credential}\n"
    assert below =~ "\n  Bus token:          #{bus}\n"
    assert below =~ "without showing it: paste it there, never on a\ncommand line"
    refute text =~ "INFISICAL"
    assert text =~ "atlas set new-mac configuration=@policy.json"
    refute text =~ "service stop"
  end

  test "a plain install registers only over no digests: never ones stored meanwhile" do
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
    assert why == "this attempt did not register its credentials on new-mac for ada"
  end

  test "new credentials keep the replaced ones admitted for what the Runtime holds, till it uses them" do
    assert {:refused, [why]} = install(options(), client(%{"new-mac" => "old"}))
    assert why =~ "--new-credential"
    refute_received {:put, _, _, _}
    refute_received {:set, _, _, _}

    assert {:runtime_install, made} =
             install(options(["--new-credential"]), client(%{"new-mac" => "old"}))

    refute_received {:put, _, _, _}
    # Over exactly the digests it read, which become the previous ones.
    assert_received {:set, "new-mac", values, expect}
    # Over exactly the fields it read, the overlap's included (compare and set).
    assert expect == %{
             "credential_sha256" => "old",
             "bus_credential_sha256" => "old-bus",
             "previous_credential_sha256" => "",
             "previous_bus_credential_sha256" => "",
             "previous_until" => "",
             "handed_off_sha256" => ""
           }

    assert values["previous_credential_sha256"] == "old"
    assert values["previous_bus_credential_sha256"] == "old-bus"
    assert values["previous_until"] == "2026-12-02T12:00:00Z"
    assert RuntimeInstall.sha256(token(made)) == values["credential_sha256"]

    # Changed meanwhile by another rotation: refused, nothing written over it.
    assert {:refused, [_]} =
             install(
               options(["--new-credential"]),
               client(%{"new-mac" => "old"}, :ok, %{stored_meanwhile: "newer"})
             )

    text = RuntimeInstall.text(made)
    assert text =~ "given new credentials"
    assert text =~ "stay admitted for what the running Runtime holds"
    assert text =~ "restart the Runtime soon"
    assert text =~ "no turn of the machine is still running"
    assert text =~ "no running turn of the machine remain; until then --revoke-old is the cutoff"
    assert text =~ "atlas-runtime service stop"
    assert text =~ "launchctl kickstart gui/$(id -u)/com.mimbre.atlas-runtime"
    assert text =~ "runtime_incarnation"
    refute text =~ "drain"
  end

  test "a second rotation before the handoff keeps the credentials the Runtime still uses" do
    # A in use, rotated to B (overlap A/B, until noon tomorrow), B never used.
    pending = %{
      "credential_sha256" => "b",
      "bus_credential_sha256" => "b-bus",
      "previous_credential_sha256" => "a",
      "previous_bus_credential_sha256" => "a-bus",
      "previous_until" => "2026-12-02T12:00:00Z",
      "handed_off_sha256" => ""
    }

    # Rotated again (or recovered from a lost answer about B), also past its deadline, since
    # A stays admitted while it holds a live lease: B is replaced, A stays the previous one
    # with its deadline, and the write is compare-and-set on all of it.
    for still <- [pending, %{pending | "previous_until" => "2026-12-01T11:00:00Z"}] do
      assert {:runtime_install, _} =
               install(options(["--new-credential"]), client(%{"new-mac" => still}))

      assert_received {:set, "new-mac", values, ^still}
      refute Map.has_key?(values, "previous_credential_sha256")
      refute Map.has_key?(values, "previous_until")
      refute values["credential_sha256"] in ["a", "b"]
    end

    # Once the Runtime used B (the handoff), B becomes the previous one.
    done = %{pending | "handed_off_sha256" => "b"}

    assert {:runtime_install, _} =
             install(options(["--new-credential"]), client(%{"new-mac" => done}))

    assert_received {:set, "new-mac", values, ^done}
    assert values["previous_credential_sha256"] == "b"
    assert values["previous_bus_credential_sha256"] == "b-bus"
    assert values["previous_until"] == "2026-12-02T12:00:00Z"

    # Another rotation, or Flow's handoff, between the read and the write: refused, nothing written.
    for meanwhile <- [
          %{pending | "credential_sha256" => "c"},
          %{pending | "handed_off_sha256" => "b"}
        ] do
      assert {:refused, [why]} =
               install(
                 options(["--new-credential"]),
                 client(%{"new-mac" => pending}, :ok, %{stored_meanwhile: meanwhile})
               )

      assert why =~ "changed meanwhile"
    end
  end

  test "a change form without the handoff (an older Control): never read as none, nothing written" do
    used = %{
      "credential_sha256" => "b",
      "bus_credential_sha256" => "b-bus",
      "previous_credential_sha256" => "a",
      "previous_bus_credential_sha256" => "a-bus",
      "previous_until" => "2026-12-02T12:00:00Z",
      "handed_off_sha256" => "b"
    }

    assert {:error, why} =
             install(
               options(["--new-credential"]),
               client(%{"new-mac" => used}, :ok, %{not_shown: ["handed_off_sha256"]})
             )

    assert why =~ "nothing written"
    assert why =~ "handed_off_sha256"
    refute_received {:set, _, _, _}
  end

  test "--revoke-old turns the old credentials away at once, and says what that costs" do
    assert {:runtime_install, made} =
             install(options(~w(--new-credential --revoke-old)), client(%{"new-mac" => "old"}))

    assert_received {:set, "new-mac", values, %{"credential_sha256" => "old"}}

    assert Map.take(
             values,
             ~w(previous_credential_sha256 previous_bus_credential_sha256 previous_until)
           ) ==
             %{
               "previous_credential_sha256" => "",
               "previous_bus_credential_sha256" => "",
               "previous_until" => ""
             }

    assert RuntimeInstall.text(made) =~ "refused from now on"
    assert RuntimeInstall.text(made) =~ "cannot be"
  end

  test "Control or Facts not answering the read: nothing written, and it says so" do
    for extra <- [[], ["--new-credential"]] do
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
          {["--new-credential"], %{"new-mac" => "old"}, :lost}
        ] do
      assert {:error, why} = install(options(extra), client(existing, answer))
      assert why =~ "was lost"
      assert why =~ "may or may not have been registered, and these are not shown again"
      assert why =~ "--new-credential"
      refute why =~ ~r/[A-Za-z0-9_-]{43}/
    end

    # Run again without --new-credential: the machinery is there, so it is refused: never an
    # implicit rotation.
    assert {:refused, [refusal]} = install(options(), client(%{"new-mac" => ""}))
    assert refusal =~ "--new-credential"
  end

  test "each command has its own credential" do
    refute RuntimeInstall.credential() == RuntimeInstall.credential()
  end
end
