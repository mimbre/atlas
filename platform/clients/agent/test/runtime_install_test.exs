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
               previous_bus_credential_sha256)

    # The machinery's fields: a string `s` stands for digests `s` and `s-bus`, no old ones.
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

    # The change form as Control shows it: the supervisor's fields to fill in (the
    # machinery's guards), but those an older Control does not show (`not_shown`).
    def change_form(client, key) do
      fields = stored(Map.delete(client, :stored_meanwhile), key)

      inputs =
        for {name, value} <- fields,
            name not in (client[:not_shown] || []),
            do: %{"name" => name, "kind" => "text", "value" => value}

      {:ok, %{"inputs" => [%{"name" => "_key", "kind" => "readonly", "value" => key} | inputs]}}
    end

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

  defp install(options, client), do: RuntimeInstall.run(options, client, Api)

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

      assert {:error, "--replace-new goes only with --new-credential"} =
               RuntimeInstall.options(@args ++ ["--replace-new"])

      assert {:error, "--replace-new and --revoke-old do not go together"} =
               RuntimeInstall.options(@args ++ ~w(--new-credential --replace-new --revoke-old))

      assert {:ok, %{renew: true, replace: true, revoke: false}} =
               RuntimeInstall.options(@args ++ ~w(--new-credential --replace-new))

      # --retire-old takes the machine only.
      assert {:ok, %{machine: "new-mac", retire: true}} =
               RuntimeInstall.options(~w(--machine new-mac --retire-old))

      for extra <- [~w(--new-credential), ~w(--revoke-old), ~w(--replace-new)] do
        assert {:error, "--retire-old goes alone, with --machine only"} =
                 RuntimeInstall.options(~w(--machine new-mac --retire-old) ++ extra)
      end

      assert {:error, "--retire-old takes only --machine, not --workers" <> _} =
               RuntimeInstall.options(~w(--machine new-mac --workers dev1 --retire-old))

      assert {:error, "runtime install needs --machine" <> _} =
               RuntimeInstall.options(~w(--retire-old))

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

  test "new credentials keep the replaced ones admitted until they are retired" do
    assert {:refused, [why]} = install(options(), client(%{"new-mac" => "old"}))
    assert why =~ "--new-credential"
    refute_received {:put, _, _, _}
    refute_received {:set, _, _, _}

    assert {:runtime_install, made} =
             install(options(["--new-credential"]), client(%{"new-mac" => "old"}))

    refute_received {:put, _, _, _}
    # Over exactly the four digests it read (compare and set); the current ones become the
    # previous ones, with no deadline.
    assert_received {:set, "new-mac", values, expect}

    assert expect == %{
             "credential_sha256" => "old",
             "bus_credential_sha256" => "old-bus",
             "previous_credential_sha256" => "",
             "previous_bus_credential_sha256" => ""
           }

    assert Map.delete(values, "runs_for") |> Map.keys() |> Enum.sort() ==
             ~w(bus_credential_sha256 credential_sha256 previous_bus_credential_sha256
                previous_credential_sha256)

    assert values["previous_credential_sha256"] == "old"
    assert values["previous_bus_credential_sha256"] == "old-bus"
    assert RuntimeInstall.sha256(token(made)) == values["credential_sha256"]

    # Changed meanwhile by another rotation: refused, nothing written over it.
    assert {:refused, [_]} =
             install(
               options(["--new-credential"]),
               client(%{"new-mac" => "old"}, :ok, %{stored_meanwhile: "newer"})
             )

    text = RuntimeInstall.text(made)
    assert text =~ "given new credentials"
    assert text =~ "The old credentials stay valid, next to the new ones, until you retire them"
    assert text =~ "nothing ends them on its own"
    assert text =~ "atlas-runtime service stop"
    assert text =~ "launchctl kickstart -k gui/$(id -u)/com.mimbre.atlas-runtime"
    assert text =~ "`atlas get new-mac` shows the new runtime_incarnation"
    assert text =~ "no work held from\n   before the restart"
    assert text =~ "atlas runtime install --machine new-mac --retire-old"
    refute text =~ "previous_until"
    refute text =~ "drain"
  end

  # A in use, rotated to B: A kept as the previous one, until retired.
  @rotated %{
    "credential_sha256" => "b",
    "bus_credential_sha256" => "b-bus",
    "previous_credential_sha256" => "a",
    "previous_bus_credential_sha256" => "a-bus"
  }

  test "while old credentials are kept a new rotation is refused; --replace-new keeps them" do
    for kept <- [@rotated, %{@rotated | "previous_credential_sha256" => ""}] do
      assert {:refused, [why]} =
               install(options(["--new-credential"]), client(%{"new-mac" => kept}))

      assert why ==
               "new-mac: the old credentials are not retired: once the Runtime runs on the " <>
                 "new ones, `atlas runtime install --machine new-mac --retire-old`; if the new " <>
                 "ones were never installed (an answer lost), `--new-credential --replace-new`"

      refute_received {:set, _, _, _}
    end

    # B never installed (an answer lost): only B is replaced; A stays the previous one, and
    # the write is compare-and-set on all four.
    assert {:runtime_install, made} =
             install(
               options(~w(--new-credential --replace-new)),
               client(%{"new-mac" => @rotated})
             )

    assert_received {:set, "new-mac", values, @rotated}
    refute Map.has_key?(values, "previous_credential_sha256")
    refute Map.has_key?(values, "previous_bus_credential_sha256")
    refute values["credential_sha256"] in ["a", "b"]
    assert RuntimeInstall.text(made) =~ "(never installed) are no longer admitted"
    assert RuntimeInstall.text(made) =~ "--retire-old"

    # Without old ones kept, --replace-new would turn away what the Runtime runs on.
    assert {:refused, [why]} =
             install(options(~w(--new-credential --replace-new)), client(%{"new-mac" => "a"}))

    assert why =~ "keeps no old credentials"
    refute_received {:set, _, _, _}

    # Retired or rotated between the read and the write: refused, nothing written.
    for meanwhile <- [%{@rotated | "previous_credential_sha256" => ""}, "c"] do
      assert {:refused, [why]} =
               install(
                 options(~w(--new-credential --replace-new)),
                 client(%{"new-mac" => @rotated}, :ok, %{stored_meanwhile: meanwhile})
               )

      assert why =~ "changed meanwhile"
    end
  end

  defp retire(client),
    do:
      with_as(nil, fn -> RuntimeInstall.options(~w(--machine new-mac --retire-old)) end)
      |> elem(1)
      |> RuntimeInstall.run(client, Api)

  test "--retire-old clears the old credentials over exactly what it read, and says so" do
    assert {:runtime_install, made} = retire(client(%{"new-mac" => @rotated}))

    assert_received {:set, "new-mac", values, @rotated}

    assert values == %{
             "previous_credential_sha256" => "",
             "previous_bus_credential_sha256" => ""
           }

    assert made == %{"machinery" => "new-mac", "retired" => true}
    text = RuntimeInstall.text(made)
    assert text =~ "The old credentials of new-mac are retired"
    assert text =~ "refuse\nthem from now on"

    # A rotation or retirement between the read and the write: refused, nothing written.
    for meanwhile <- [%{@rotated | "credential_sha256" => "c"}, "b"] do
      assert {:refused, [why]} =
               retire(client(%{"new-mac" => @rotated}, :ok, %{stored_meanwhile: meanwhile}))

      assert why =~ "changed meanwhile"
      assert_received {:set, "new-mac", _, @rotated}
    end

    # None kept, or no such machinery: refused, nothing written.
    assert {:refused, [why]} = retire(client(%{"new-mac" => "b"}))
    assert why == "new-mac keeps no old credentials: there are none to retire"
    assert {:refused, [why]} = retire(client())
    assert why =~ "new-mac is not there"
    refute_received {:set, _, _, _}

    # A form that does not show them all, or no answer: nothing written.
    assert {:error, why} =
             retire(
               client(%{"new-mac" => @rotated}, :ok, %{
                 not_shown: ["previous_bus_credential_sha256"]
               })
             )

    assert why =~ "nothing written"

    assert {:error, "cannot read new-mac, nothing written" <> _} =
             retire(client(%{"new-mac" => :unavailable}))

    refute_received {:set, _, _, _}

    # The answer lost after the write: ambiguous, said so.
    assert {:error, why} = retire(client(%{"new-mac" => @rotated}, :lost))
    assert why =~ "may or may not be retired"
    assert why =~ "run --retire-old again"
  end

  test "a change form without the old digests (an older Control): never read as none, nothing written" do
    assert {:error, why} =
             install(
               options(["--new-credential"]),
               client(%{"new-mac" => @rotated}, :ok, %{
                 not_shown: ["previous_credential_sha256"]
               })
             )

    assert why =~ "nothing written"
    assert why =~ "previous_credential_sha256"
    refute_received {:set, _, _, _}
  end

  test "--revoke-old turns the old credentials away at once, and says what that costs" do
    for existing <- ["old", @rotated] do
      assert {:runtime_install, made} =
               install(
                 options(~w(--new-credential --revoke-old)),
                 client(%{"new-mac" => existing})
               )

      assert_received {:set, "new-mac", values, %{"credential_sha256" => _}}

      assert Map.take(values, ~w(previous_credential_sha256 previous_bus_credential_sha256)) ==
               %{"previous_credential_sha256" => "", "previous_bus_credential_sha256" => ""}

      assert RuntimeInstall.text(made) =~ "refused from now on"
      assert RuntimeInstall.text(made) =~ "cannot be"
    end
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
      assert why =~ "--replace-new when it shows old ones kept"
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
