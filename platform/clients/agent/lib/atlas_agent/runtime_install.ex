defmodule AtlasAgent.RuntimeInstall do
  @moduledoc """
  `atlas runtime install` (IS-Atlas-116, UC-Atlas-50): a supervisor gets, from Control,
  the one command that installs a Runtime on a Mac.

      atlas runtime install --machine <name> --workers <w1,w2> --for <you> \\
        --build <released build> --source <work source URL> [--git <Code Git URL>] \\
        --bus-host <host> --bus-port <port> \\
        [--releases <URL>] [--new-credential [--replace-new | --revoke-old]] [--env test|prod]
      atlas runtime install --machine <name> --retire-old [--env test|prod]

  It runs as the user at this Control client (Control's `tui_user`), never as an agent
  (`ATLAS_AS` set is refused): it makes the machinery `<name>` through Control, links that
  user as its supervisor (`runs_for`) and registers the sha256 of two credentials it makes
  here, 32 random bytes each that never reach Control, rela or a log: the work source's
  (`credential_sha256`) and the Bus link's (`bus_credential_sha256`). Facts stores the
  link and the digests only from that supervisor, for themselves (the model's write
  rules), so `--for` must name you. Flow's work source and Code's Git endpoint admit the
  Runtime by the first, the core's Bus link by the second, as `runtime@<name>` only: no
  core secret; a machine either core secret names is refused (Facts keeps its digests
  empty), since its install would only replace the Mac's working tokens.

  The Bus link goes over TLS to the core's tailnet edge (`--bus-host`, its tailnet name, and
  `--bus-port`), which the link verifies by name before it sends its token: a registered
  Bus token never goes in the clear, not even to a local Fly proxy. That edge is served
  only where the core runs with `ATLAS_CONTROL_TAILSCALE_BUS=1` (`control-tailscale.sh`).

  Then it prints the install command: the release's `install-macos.sh`
  (`platform/atlas_runtime/host/macos/bootstrap.sh`) with `--ask-tokens`, and no
  credential in it, then the two tokens, each labelled. The installer asks for each on the
  terminal and reads it with echo off, so a token is never shell input, a command line or a
  history line (a shell history file is readable by workers), nor a process's argument.

  The credentials are shown once. For a machinery that is there already the command is
  refused, unless `--new-credential` gives it new ones and prints the command and them.
  The ones they replace stay admitted (`previous_credential_sha256`,
  `previous_bus_credential_sha256`), by Flow, Code and the Bus, next to the new ones, until
  their supervisor retires them: nothing ends them by time or use. So the running Runtime
  renews, uploads and reports what it holds with them until it restarts on the new ones;
  Flow grants it no new work on them. Rotation is not revocation: until they are retired
  both credentials act as the same machine (whoever holds the old ones can report its turns
  and settle its leases); a credential that may have leaked is turned away at once with
  `--revoke-old`. Once it runs on the new ones (`atlas get <machine>` shows the runtime_incarnation that
  `atlas-runtime service status` shows, and that status shows no work held from before the
  restart), `--retire-old` clears them (it takes only `--machine`, and is refused when
  there are none). While old ones are kept, another `--new-credential` is refused: they are
  not retired yet. If the new ones were never installed (an answer lost),
  `--new-credential --replace-new` replaces only the current ones and keeps the old ones,
  which the running Runtime still uses. `--revoke-old` turns the old ones away at once
  instead (within 10 s, the Bus link within 15 s), live leases or not, for a credential that
  leaked: what the running Runtime holds then cannot be renewed or reported until it
  restarts on the new ones.

  It first reads whether the machinery exists. Control or Facts not answering stops it
  with nothing written. A plain install never replaces a stored credential: it makes the
  machinery, then registers the digests only while the change form still shows none
  (Control sends what the form read, and Facts refuses the write when the digests changed
  meanwhile). `--new-credential` and `--retire-old` decide on the four digests (current and
  previous) as the change form shows them and write over exactly those: Control sends what
  its form read of all of them, so Facts refuses the write when any changed meanwhile. A
  change form that does not show them all (an older Control) stops it with nothing written.

  Nothing is kept on disk. When an answer is lost after a write was sent, the command says
  so: the credentials it made may or may not be registered and are not shown again. Look
  with `atlas get <machine>`, and give it new ones with `--new-credential` (with
  `--replace-new` when it shows old ones kept); that is the way to recover. Two runs that
  overlap: the one whose form is older is refused ("changed meanwhile"); one after
  another, the second is decided on what the first stored.
  """

  @releases "https://github.com/mimbre/atlas/releases/download"
  @name ~r/\A[a-z][a-z0-9-]{0,23}\z/
  @worker ~r/\A[A-Za-z0-9._-]{1,64}\z/
  @build ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/
  @holder ~r/\A[A-Za-z0-9._-]{1,64}\z/
  @digests ~w(credential_sha256 bus_credential_sha256)
  @previous ~w(previous_credential_sha256 previous_bus_credential_sha256)
  # The machinery's guards: a rotation or retirement is decided on all four as read.
  @guards @digests ++ @previous

  @usage """
  atlas runtime install --machine <name> --workers <w1,w2> --for <you> --build <build>
                        --source <work source https URL> [--git <Code Git https URL>]
                        --bus-host <the core's tailnet name> --bus-port <port>
                        [--releases <URL>] [--new-credential [--replace-new | --revoke-old]]
  atlas runtime install --machine <name> --retire-old

  --new-credential gives an installed Runtime new credentials; the old ones stay admitted
  until you retire them: restart the Runtime on the new ones, then --retire-old. It is
  refused while old ones are kept; --replace-new replaces only the new ones (never
  installed: an answer lost) and keeps the old ones. --revoke-old turns the old ones away
  at once instead (a leaked credential).
  """

  @known ~w(machine workers for build source git bus-host bus-port releases)
  @name_text "a lower-case name of at most 24 letters, digits or -, e.g. mac-mini"

  def usage, do: @usage

  @doc "The options of `atlas runtime install ARGS`: `{:ok, options}` or `{:error, why}`."
  def options(args) do
    {switches, args} = switches(args)

    with :ok <- as_supervisor(),
         :ok <- combination(switches) do
      if switches.retire, do: retire_options(args), else: install_options(args, switches)
    end
  end

  @switches [
    renew: "--new-credential",
    revoke: "--revoke-old",
    replace: "--replace-new",
    retire: "--retire-old"
  ]

  defp switches(args) do
    Enum.reduce(@switches, {%{}, args}, fn {name, switch}, {switches, args} ->
      {Map.put(switches, name, switch in args), List.delete(args, switch)}
    end)
  end

  defp combination(%{retire: true} = s) when s.renew or s.revoke or s.replace,
    do: {:error, "--retire-old goes alone, with --machine only"}

  defp combination(%{revoke: true, renew: false}),
    do: {:error, "--revoke-old goes only with --new-credential"}

  defp combination(%{replace: true, renew: false}),
    do: {:error, "--replace-new goes only with --new-credential"}

  defp combination(%{replace: true, revoke: true}),
    do: {:error, "--replace-new and --revoke-old do not go together"}

  defp combination(_switches), do: :ok

  defp retire_options(args) do
    with {:ok, flags} <- flags(args, %{}),
         [] <- Map.keys(flags) -- ["machine"],
         {:ok, machine} <- want(flags, "machine", &Regex.match?(@name, &1), @name_text) do
      {:ok, %{machine: machine, retire: true}}
    else
      unknown when is_list(unknown) ->
        {:error, "--retire-old takes only --machine, not --#{hd(unknown)}\n" <> @usage}

      error ->
        error
    end
  end

  defp install_options(args, switches) do
    with {:ok, flags} <- flags(args, %{}),
         [] <- Map.keys(flags) -- @known,
         {:ok, machine} <- want(flags, "machine", &Regex.match?(@name, &1), @name_text),
         {:ok, workers} <-
           want(
             flags,
             "workers",
             &workers?/1,
             "a comma-separated list of worker IDs, e.g. dev1,dev2"
           ),
         {:ok, holder} <-
           want(flags, "for", &Regex.match?(@holder, &1), "your own key: the supervisor"),
         {:ok, build} <-
           want(
             flags,
             "build",
             &Regex.match?(@build, &1),
             "a released build, e.g. master-0123456789ab"
           ),
         {:ok, source} <- want(flags, "source", &https?/1, "the work source's https:// URL"),
         {:ok, git} <- optional(flags["git"], &https?/1, "--git must be Code's Git https:// URL"),
         {:ok, bus} <- bus(flags["bus-host"], flags["bus-port"]),
         {:ok, releases} <- releases(flags["releases"]) do
      {:ok,
       %{
         machine: machine,
         workers: String.split(workers, ","),
         for: holder,
         build: build,
         source: source,
         git: git,
         bus: bus,
         releases: releases,
         renew: switches.renew,
         revoke: switches.revoke,
         replace: switches.replace
       }}
    else
      unknown when is_list(unknown) ->
        {:error, "unknown option --#{hd(unknown)}\n" <> @usage}

      error ->
        error
    end
  end

  # Only its supervisor registers a Runtime's credential, as themselves: an agent cannot.
  defp as_supervisor do
    if System.get_env("ATLAS_AS") in [nil, ""],
      do: :ok,
      else:
        {:error,
         "atlas runtime install is the supervisor's own: run it without ATLAS_AS, as yourself"}
  end

  @doc "A new credential: 32 random bytes, base64url without padding (a bearer token68)."
  def credential, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  @doc "Its sha256 as Flow keeps it: 64 lowercase hex."
  def sha256(credential), do: Base.encode16(:crypto.hash(:sha256, credential), case: :lower)

  @doc """
  The install command for `options` in environment `env`: the release's `install-macos.sh`,
  downloaded, then run by zsh with its arguments and `--ask-tokens`. It holds no credential:
  the installer asks for them on the terminal.
  """
  def command(options, env) do
    installer = "#{options.releases}/atlas-runtime-#{options.build}/install-macos.sh"
    {host, port} = options.bus

    args =
      [
        "--build",
        options.build,
        "--environment",
        env,
        "--machine",
        options.machine,
        "--workers",
        Enum.join(options.workers, ","),
        "--source-url",
        options.source
      ] ++
        if(options.git, do: ["--git-url", options.git], else: []) ++
        ["--bus-host", host, "--bus-port", port] ++
        if(options.releases == @releases, do: [], else: ["--releases", options.releases]) ++
        ["--ask-tokens"]

    "curl -fsSLO #{sh_quote(installer)} && zsh install-macos.sh " <>
      Enum.map_join(args, " ", &sh_quote/1)
  end

  @doc """
  Makes (or, with `renew`, gives new credentials to) the machinery through `client`, then
  `{:runtime_install, %{"machinery", "for", "command", "tokens", "renew", "revoke",
  "replace"}}` (`tokens`: the work source's `"work_source"` and the Bus link's `"bus"`,
  which the command asks for); with `retire`, clears its previous digests, then
  `{:runtime_install, %{"machinery", "retired" => true}}`. A refusal as Control gave it, or
  `{:error, why}`, which says whether anything may have been written. The machinery is made
  with its name only; then the link to its supervisor and the digests (`AtlasAgent.set/5`:
  the link first, then the fields; a new link clears old digests in Facts), on a plain
  install only over empty digests; a renewal or retirement over exactly the four digests it
  read. A renewal keeps the current ones as the previous ones (refused while previous ones
  are kept); with `replace` it keeps the previous ones, with `revoke` it clears them.
  """
  def run(options, client, api \\ AtlasAgent)

  def run(%{retire: true, machine: machine}, client, api) do
    case api.exists(client, "machinery", machine) do
      :there -> retire(machine, client, api)
      :missing -> {:refused, ["#{machine} is not there: it keeps no old credentials to retire"]}
      {:error, why} -> {:error, "cannot read #{machine}, nothing written: #{why}"}
    end
  end

  def run(options, client, api) do
    credential = credential()
    bus = credential()

    register = %{
      "runs_for" => options.for,
      "credential_sha256" => sha256(credential),
      "bus_credential_sha256" => sha256(bus)
    }

    cause = "atlas runtime install: #{options.machine} for #{options.for}"

    answer =
      case api.exists(client, "machinery", options.machine) do
        :missing ->
          with {:ok, key} <-
                 sent(api.put(client, "machinery", %{"name" => options.machine}, nil, cause)) do
            # Only over no digests: never credentials stored meanwhile.
            api.set(client, key, register, cause, Map.new(@digests, &{&1, ""}))
            |> sent()
            |> made(key, options.for)
          end

        :there when options.renew ->
          renew(options, client, api, register, cause)

        :there ->
          {:refused,
           [
             "#{options.machine} is there already; its credentials cannot be shown again. " <>
               "Give it new ones with --new-credential"
           ]}

        {:error, why} ->
          {:error, "cannot read #{options.machine}, nothing written: #{why}"}
      end

    case answer do
      {:ok, key} ->
        {:runtime_install,
         %{
           "machinery" => key,
           "for" => options.for,
           "command" => command(options, client.env),
           "tokens" => %{"work_source" => credential, "bus" => bus},
           "renew" => options.renew,
           "revoke" => options.revoke,
           "replace" => options.replace
         }}

      {:lost, why} ->
        {:error,
         "the answer about #{options.machine} was lost (#{why}): its credentials may or may " <>
           "not have been registered, and these are not shown again. Look with `atlas get " <>
           "#{options.machine}`, and give it new ones with --new-credential (with " <>
           "--replace-new when it shows old ones kept, previous_credential_sha256)"}

      other ->
        other
    end
  end

  # The previous digests cleared, over exactly the four digests read.
  defp retire(machine, client, api) do
    with {:ok, read} <- guards(machine, client, api),
         :ok <- kept(machine, read) do
      cause = "atlas runtime install --retire-old: #{machine}"

      case client |> api.set(machine, cleared(), cause, read) |> sent() do
        {:ok, key} ->
          {:runtime_install, %{"machinery" => key, "retired" => true}}

        {:lost, why} ->
          {:error,
           "the answer about #{machine} was lost (#{why}): its old credentials may or may " <>
             "not be retired. Look with `atlas get #{machine}`, and while it still shows " <>
             "previous_credential_sha256, run --retire-old again"}

        other ->
          other
      end
    end
  end

  defp kept(machine, read) do
    if kept?(read),
      do: :ok,
      else: {:refused, ["#{machine} keeps no old credentials: there are none to retire"]}
  end

  defp kept?(read), do: Enum.any?(@previous, &(read[&1] != ""))

  defp cleared, do: Map.new(@previous, &{&1, ""})

  # New credentials over exactly the four digests read (Control's change form shows them,
  # and Facts refuses the write when any changed meanwhile).
  defp renew(options, client, api, register, cause) do
    with {:ok, read} <- guards(options.machine, client, api),
         {:ok, previous} <- previous(read, options) do
      values = Map.merge(register, previous)
      client |> api.set(options.machine, values, cause, read) |> sent()
    end
  end

  # The four digests as the change form shows them. A field it does not show is not known
  # to be empty: never decided on.
  defp guards(machine, client, api) do
    case api.change_form(client, machine) do
      {:ok, form} ->
        shown =
          for input <- form["inputs"] || [],
              into: %{},
              do: {input["name"], input["value"] || ""}

        case @guards -- Map.keys(shown) do
          [] ->
            {:ok, Map.take(shown, @guards)}

          missing ->
            {:error,
             "cannot read #{machine}, nothing written: its change form does not show " <>
               "#{Enum.join(missing, ", ")} (Control is older than this command)"}
        end

      {:error, why} ->
        {:error, "cannot read #{machine}, nothing written: #{why}"}

      other ->
        other
    end
  end

  # The previous digests a renewal writes: the current ones, which the running Runtime
  # uses; none with `revoke` or without current ones. While previous ones are kept they are
  # not retired yet: refused, unless `replace` (the current ones never installed) keeps them.
  defp previous(read, options) do
    cond do
      options.revoke -> {:ok, cleared()}
      options.replace and kept?(read) -> {:ok, %{}}
      options.replace -> {:refused, [no_old(options.machine)]}
      kept?(read) -> {:refused, [not_retired(options.machine)]}
      read["credential_sha256"] == "" -> {:ok, cleared()}
      true -> {:ok, Map.new(@digests, &{"previous_" <> &1, read[&1]})}
    end
  end

  defp not_retired(machine),
    do:
      "#{machine}: the old credentials are not retired: once the Runtime runs on the new " <>
        "ones, `atlas runtime install --machine #{machine} --retire-old`; if the new ones " <>
        "were never installed (an answer lost), `--new-credential --replace-new`"

  defp no_old(machine),
    do:
      "#{machine} keeps no old credentials: --replace-new would turn away the ones its " <>
        "Runtime runs on. Give it new ones with --new-credential alone"

  # A write was sent: no answer leaves it open whether it was stored.
  defp sent({:error, why}), do: {:lost, why}
  defp sent(answer), do: answer

  defp made({:refused, reasons}, key, holder),
    do:
      {:refused,
       ["this attempt did not register its credentials on #{key} for #{holder}" | reasons]}

  defp made(answer, _key, _holder), do: answer

  @doc "What `atlas runtime install` prints."
  def text(%{"machinery" => key, "retired" => true}) do
    """
    The old credentials of #{key} are retired: Flow, Code's Git endpoint and the Bus refuse
    them from now on (within 10 s, a Bus link they admitted within 15 s). Only its current
    credentials are admitted.
    """
  end

  def text(
        %{"machinery" => key, "for" => holder, "command" => command, "tokens" => tokens} = made
      ) do
    """
    Machinery #{key} is #{if made["renew"], do: "given new credentials", else: "made"} for #{holder}. Control keeps only the sha256
    of its credentials, the two tokens below, shown only now.

    On the Mac, logged in as the user that runs the Runtime, run:

      #{command}

    It asks for each token on the terminal, without showing it: paste it there, never on a
    command line (a shell's history keeps that, where workers can read it).

      work source token:  #{tokens["work_source"]}
      Bus token:          #{tokens["bus"]}

    #{next(key, made)}
    """
  end

  defp next(key, %{"renew" => true, "revoke" => true}) do
    """
    The old credentials are refused from now on (within 10 s, the Bus link within 15 s),
    whatever the running Runtime holds: it cannot be renewed or reported until it restarts
    on the new ones. On that Mac, run the command above with the build it runs, pasting
    these tokens at its prompts, then restart the Runtime at once:

      atlas-runtime service stop
      launchctl kickstart -k gui/$(id -u)/com.mimbre.atlas-runtime

    It is admitted with the new credentials once `atlas get #{key}` shows the
    runtime_incarnation that `atlas-runtime service status` shows.
    """
  end

  defp next(key, %{"renew" => true} = made) do
    """
    #{replaced(made)}The old credentials stay valid, next to the new ones, until you retire them (or revoke
    them): nothing ends them on its own. Meanwhile the running Runtime renews, uploads and
    reports what it holds with them, and is granted no new work. Rotation is not
    revocation: until then both act as this machine; for a leaked credential use
    --new-credential --revoke-old instead.

    1. On that Mac, run the command above with the build it runs, pasting these tokens at
       its prompts.
    2. Restart the Runtime on the new credentials:

         atlas-runtime service stop
         launchctl kickstart -k gui/$(id -u)/com.mimbre.atlas-runtime

    3. Confirm that `atlas get #{key}` shows the new runtime_incarnation, the one
       `atlas-runtime service status` shows, and that this status shows no work held from
       before the restart.
    4. Then retire the old credentials:

         atlas runtime install --machine #{key} --retire-old
    """
  end

  defp next(key, _made) do
    """
    It installs the released Runtime and Code and loads their launch agents; running it
    again (with empty answers) changes nothing. Then give the Runtime its configuration
    through Control:

      atlas set #{key} configuration=@policy.json
    """
  end

  defp replaced(%{"replace" => true}),
    do: """
    The new credentials it had before (never installed) are no longer admitted; the old
    ones it kept are unchanged.

    """

  defp replaced(_made), do: ""

  defp flags(["--" <> name, value | rest], flags) when name != "",
    do: flags(rest, Map.put(flags, name, value))

  defp flags([], flags), do: {:ok, flags}
  defp flags(args, _flags), do: {:error, "unexpected #{Enum.join(args, " ")}\n" <> @usage}

  defp want(flags, name, check, what) do
    case flags[name] do
      nil -> {:error, "runtime install needs --#{name}: #{what}\n" <> @usage}
      value -> if check.(value), do: {:ok, value}, else: {:error, "--#{name} must be #{what}"}
    end
  end

  defp optional(nil, _check, _error), do: {:ok, nil}

  defp optional(value, check, error),
    do: if(check.(value), do: {:ok, value}, else: {:error, error})

  # The Bus link's route from the Mac: the core's TLS edge, its tailnet name and Bus port,
  # verified by name before the token is sent. Never the Mac's loopback: whatever listens
  # there first would get the token.
  defp bus(nil, nil),
    do:
      {:error,
       "runtime install needs --bus-host and --bus-port: the core's TLS edge (its tailnet name)\n" <>
         @usage}

  defp bus(host, port) when is_binary(host) and is_binary(port) do
    cond do
      host in ["127.0.0.1", "::1", "localhost"] ->
        {:error,
         "--bus-host is the core's TLS edge (its tailnet name), never this Mac's loopback"}

      Regex.match?(~r/\A[A-Za-z0-9.-]{1,253}\z/, host) and port?(port) ->
        {:ok, {host, port}}

      true ->
        {:error, "--bus-host must be a host name and --bus-port a port number"}
    end
  end

  defp bus(_host, _port), do: {:error, "--bus-host and --bus-port go together"}

  defp port?(port),
    do: Regex.match?(~r/\A[1-9][0-9]{0,4}\z/, port) and String.to_integer(port) <= 65_535

  defp releases(nil), do: {:ok, @releases}

  defp releases(url),
    do:
      if(https?(url),
        do: {:ok, String.trim_trailing(url, "/")},
        else: {:error, "--releases must be an https:// URL"}
      )

  defp workers?(text) do
    names = String.split(text, ",")
    Enum.all?(names, &Regex.match?(@worker, &1)) and Enum.uniq(names) == names
  end

  # As install-macos.sh checks it, so a command it would refuse is never printed.
  defp https?(url),
    do: Regex.match?(~r{\Ahttps://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?\z}, url)

  # Single quotes for zsh; every value is checked to hold none.
  defp sh_quote(text), do: "'" <> text <> "'"
end
