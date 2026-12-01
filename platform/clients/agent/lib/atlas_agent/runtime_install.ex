defmodule AtlasAgent.RuntimeInstall do
  @moduledoc """
  `atlas runtime install` (IS-Atlas-116, UC-Atlas-50): a supervisor gets, from Control,
  the one command that installs a Runtime on a Mac.

      atlas runtime install --machine <name> --workers <w1,w2> --for <you> \\
        --build <released build> --source <work source URL> [--git <Code Git URL>] \\
        [--bus-host <host> --bus-port <port>] \\
        [--infisical-project-id <id> [--fly-app <app> --fly-remote-port <port>]] \\
        [--releases <URL>] [--new-credential --quiesced] [--env test|prod]

  It runs as the user at this Control client (Control's `tui_user`), never as an agent
  (`ATLAS_AS` set is refused): it makes the machinery `<name>` through Control, links that
  user as its supervisor (`runs_for`) and registers the sha256 of two credentials it makes
  here, 32 random bytes each that never reach Control, rela or a log: the work source's
  (`credential_sha256`) and the Bus link's (`bus_credential_sha256`). Facts stores the
  link and the digests only from that supervisor, for themselves (the model's write
  rules), so `--for` must name you. Flow's work source and Code's Git endpoint admit the
  Runtime by the first, the core's Bus link by the second, as `runtime@<name>` only: no
  core secret; a machine either core secret names is refused (Facts keeps its digests
  empty), since its install would only replace the Mac's working tokens. The Bus is
  reached by exactly one route: the core's TLS edge (`--bus-host`/`--bus-port`, its
  tailnet name and Bus port), verified by name before the token is sent; or a Fly proxy on
  the Mac's loopback (`--fly-app`), whose token comes from Infisical
  (`--infisical-project-id`). Without a Fly proxy the Mac needs no Infisical identity.

  Then it prints the install command: the release's `install-macos.sh`
  (`platform/atlas_runtime/host/macos/bootstrap.sh`), with the credentials in its
  environment (`ATLAS_WORK_SOURCE_TOKEN=…`, `ATLAS_BUS_TOKEN=…`), never in a process's
  arguments. A Mac's Infisical identity, when it has one, is not Control's: the supervisor
  exports `INFISICAL_UNIVERSAL_AUTH_CLIENT_ID`/`_SECRET` before running it, unless that
  Mac's keychain holds them already.

  The credential is shown once. For a machinery that is there already the command is
  refused, unless `--new-credential` replaces its credential (the old one is turned away
  within 10 s) and prints the command with the new one. That revokes the running
  Runtime's credential, and only its supervisor can tell whether it holds work (its slots
  are on the Mac), so `--new-credential` is refused, before anything is read or written,
  unless `--quiesced` says the Runtime was quiesced first (`atlas-runtime service drain`
  when it was open, until `service status` shows no busy slot). The running Runtime keeps
  the old credential until it is restarted: run the new command on the Mac, restart it
  (`atlas-runtime service stop`, then `launchctl kickstart
  gui/$(id -u)/com.mimbre.atlas-runtime`), check that Control's `runtime_incarnation` is
  the one `service status` shows (only an admitted poll records it), and resume it when it
  was drained for this (a drain lasts across a restart).

  It first reads whether the machinery exists. Control or Facts not answering stops it
  with nothing written. A plain install never replaces a stored credential: it makes the
  machinery, then registers the digest only while the change form still shows none
  (Control sends what the form read, and Facts refuses the write when the digest changed
  meanwhile). Only `--new-credential` replaces one.

  Nothing is kept on disk. When an answer is lost after a write was sent, the command says
  so: the credential it made may or may not be registered and is not shown again. Look
  with `atlas get <machine>`, and give it a new one with `--new-credential`; that is the
  way to recover (after quiescing its Runtime, if one runs). Two `--new-credential` runs that overlap: the one whose form is older is
  refused ("changed meanwhile"); one after another, the last one wins.
  """

  @releases "https://github.com/mimbre/atlas/releases/download"
  @name ~r/\A[a-z][a-z0-9-]{0,23}\z/
  @worker ~r/\A[A-Za-z0-9._-]{1,64}\z/
  @build ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/
  @holder ~r/\A[A-Za-z0-9._-]{1,64}\z/
  @plain ~r/\A[A-Za-z0-9._\/:-]{1,128}\z/

  @usage """
  atlas runtime install --machine <name> --workers <w1,w2> --for <you> --build <build>
                        --source <work source https URL> [--git <Code Git https URL>]
                        [--bus-host <host> --bus-port <port>]
                        [--infisical-project-id <id> [--fly-app <app> --fly-remote-port <port>]]
                        [--releases <URL>] [--new-credential --quiesced]

  --new-credential turns the running Runtime's credential away within 10 s, so it goes only
  with --quiesced, after quiescing that Runtime on the Mac: `atlas-runtime service drain`
  when its mode is open, until `atlas-runtime service status` shows no busy slot.
  """

  @quiesce """
  A new credential turns the running Runtime's credential away within 10 s: a lease it
  holds then can no longer be renewed or reported. So first quiesce that Runtime. On the
  Mac:

    atlas-runtime service status   # note its mode
    atlas-runtime service drain    # only when the mode is open; you then resume it later
    atlas-runtime service status   # again, until no slot is busy

  Then run this again with --new-credential --quiesced. Without a Runtime on that Mac yet
  (the first install's answer was lost), there is nothing to quiesce.
  """

  @known ~w(machine workers for build source git bus-host bus-port infisical-project-id fly-app
             fly-remote-port releases)

  def usage, do: @usage

  @doc "The options of `atlas runtime install ARGS`: `{:ok, options}` or `{:error, why}`."
  def options(args) do
    {renew?, args} = {"--new-credential" in args, List.delete(args, "--new-credential")}
    {quiesced?, args} = {"--quiesced" in args, List.delete(args, "--quiesced")}

    with :ok <- as_supervisor(),
         :ok <- quiesced(renew?, quiesced?),
         {:ok, flags} <- flags(args, %{}),
         [] <- Map.keys(flags) -- @known,
         {:ok, machine} <-
           want(
             flags,
             "machine",
             &Regex.match?(@name, &1),
             "a lower-case name of at most 24 letters, digits or -, e.g. mac-mini"
           ),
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
         {:ok, infisical} <-
           optional(
             flags["infisical-project-id"],
             &Regex.match?(@plain, &1),
             "--infisical-project-id must be the Infisical project of the machine's secrets"
           ),
         {:ok, git} <- optional(flags["git"], &https?/1, "--git must be Code's Git https:// URL"),
         {:ok, bus} <- bus(flags["bus-host"], flags["bus-port"]),
         {:ok, fly} <- fly(flags["fly-app"], flags["fly-remote-port"], infisical),
         :ok <- route(bus, fly),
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
         infisical_project_id: infisical,
         fly: fly,
         releases: releases,
         renew: renew?
       }}
    else
      unknown when is_list(unknown) ->
        {:error, "unknown option --#{hd(unknown)}\n" <> @usage}

      error ->
        error
    end
  end

  # A new credential only for a Runtime its supervisor quiesced first: the CLI cannot see
  # the Runtime's slots (they are on the Mac), so it asks before anything is read or written.
  defp quiesced(true, true), do: :ok
  defp quiesced(false, false), do: :ok

  defp quiesced(true, false),
    do: {:error, "--new-credential needs --quiesced; nothing read or written.\n\n" <> @quiesce}

  defp quiesced(false, true), do: {:error, "--quiesced goes only with --new-credential"}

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
  The install command for `options` in environment `env` with the work source's
  `credential` and the Bus link's `bus`: the release's `install-macos.sh`, downloaded,
  then run by zsh with its arguments, the credentials in its environment only.
  """
  def command(options, env, credential, bus) do
    installer = "#{options.releases}/atlas-runtime-#{options.build}/install-macos.sh"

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
        case options.bus do
          {host, port} -> ["--bus-host", host, "--bus-port", port]
          nil -> []
        end ++
        if(options.infisical_project_id,
          do: ["--infisical-project-id", options.infisical_project_id],
          else: []
        ) ++
        case options.fly do
          {app, port} -> ["--fly-app", app, "--fly-remote-port", port]
          nil -> []
        end ++
        if(options.releases == @releases, do: [], else: ["--releases", options.releases])

    "curl -fsSLO #{sh_quote(installer)} && ATLAS_WORK_SOURCE_TOKEN=#{sh_quote(credential)} " <>
      "ATLAS_BUS_TOKEN=#{sh_quote(bus)} zsh install-macos.sh " <>
      Enum.map_join(args, " ", &sh_quote/1)
  end

  @doc """
  Makes (or, with `renew`, gives a new credential to) the machinery through `client`, then
  `{:runtime_install, %{"machinery", "for", "command"}}`; a refusal as Control gave it, or
  `{:error, why}`, which says whether anything may have been written. The machinery is
  made with its name only; then the link to its supervisor and the digest
  (`AtlasAgent.set/5`: the link first, then the field; a new link clears an old digest in
  Facts), on a plain install only over an empty digest.
  """
  def run(options, client, api \\ AtlasAgent) do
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
            # Only over no digest: never a credential stored meanwhile.
            api.set(client, key, register, cause, %{
              "credential_sha256" => "",
              "bus_credential_sha256" => ""
            })
            |> sent()
            |> made(key, options.for)
          end

        :there when options.renew ->
          client |> api.set(options.machine, register, cause) |> sent()

        :there ->
          {:refused,
           [
             "#{options.machine} is there already; its credential cannot be shown again. " <>
               "Give it a new one with --new-credential --quiesced, after quiescing its " <>
               "Runtime:\n\n" <> @quiesce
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
           "command" => command(options, client.env, credential, bus),
           "renew" => options.renew,
           "infisical" => options.infisical_project_id != nil
         }}

      {:lost, why} ->
        {:error,
         "the answer about #{options.machine} was lost (#{why}): its credential may or may " <>
           "not have been registered, and this one is not shown again. Look with `atlas get " <>
           "#{options.machine}`, and give it a new one with --new-credential --quiesced, " <>
           "after quiescing its Runtime if one runs.\n\n" <> @quiesce}

      other ->
        other
    end
  end

  # A write was sent: no answer leaves it open whether it was stored.
  defp sent({:error, why}), do: {:lost, why}
  defp sent(answer), do: answer

  defp made({:refused, reasons}, key, holder),
    do:
      {:refused,
       ["this attempt did not register its credential on #{key} for #{holder}" | reasons]}

  defp made(answer, _key, _holder), do: answer

  @doc "What `atlas runtime install` prints."
  def text(%{"machinery" => key, "for" => holder, "command" => command} = made) do
    """
    Machinery #{key} is #{if made["renew"], do: "given a new credential", else: "made"} for #{holder}. Control keeps only the sha256
    of its credential, which is in the command below and shown only now.

    On the Mac, logged in as the user that runs the Runtime#{if made["infisical"], do: infisical(), else: ""}, run:

     #{command}

    The credentials (the work source's and the Bus link's) are in the installer's
    environment, never in a process's arguments; the command starts with a space, so a shell
    with HIST_IGNORE_SPACE keeps them out of its history. #{if made["renew"], do: renewed(key), else: installed(key)}
    """
  end

  defp infisical,
    do: """
    , with the Mac's Infisical
    identity exported (INFISICAL_UNIVERSAL_AUTH_CLIENT_ID and _SECRET; not needed once its
    login keychain holds them)\
    """

  defp installed(key) do
    """
    It installs the released Runtime and Code and loads their launch agents; running it
    again changes nothing. Then give the Runtime its configuration through Control:

      atlas set #{key} configuration=@policy.json
    """
  end

  # After a new credential: the running Runtime still holds the old one, refused from now on.
  defp renewed(key) do
    """
    Its old credential is refused from now on; the running Runtime keeps it until it is
    restarted. On that Mac, run the command above with the build it runs (only the newest
    command: an older one holds a revoked credential), then restart the Runtime:

      atlas-runtime service stop
      launchctl kickstart gui/$(id -u)/com.mimbre.atlas-runtime

    It is admitted with the new credential once Control shows the incarnation the Runtime
    has now: compare `atlas get #{key}` (runtime_incarnation) with `atlas-runtime service
    status` (incarnation). A drain lasts across the restart: when you drained it for this,
    resume it then (`atlas-runtime service resume`); one that was drained before stays so.
    """
  end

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

  # The Bus link's route from the Mac: the core's TLS edge (its tailnet name and Bus port),
  # verified by name before the token is sent; or, without it, a Fly proxy on the Mac's
  # loopback (`--fly-app`). A loopback host here would be a route to nothing.
  defp bus(nil, nil), do: {:ok, nil}

  defp bus(host, port) when is_binary(host) and is_binary(port) do
    cond do
      host in ["127.0.0.1", "::1", "localhost"] ->
        {:error, "--bus-host is the core's TLS edge; for a Fly proxy on loopback give --fly-app"}

      Regex.match?(~r/\A[A-Za-z0-9.-]{1,253}\z/, host) and port?(port) ->
        {:ok, {host, port}}

      true ->
        {:error, "--bus-host must be a host name and --bus-port a port number"}
    end
  end

  defp bus(_host, _port), do: {:error, "--bus-host and --bus-port go together"}

  # Exactly one route to the Bus.
  defp route(nil, nil),
    do:
      {:error,
       "the Bus needs a route: --bus-host/--bus-port (the core's TLS edge, its tailnet name), " <>
         "or --fly-app/--fly-remote-port (a Fly proxy, with --infisical-project-id)"}

  defp route(bus, fly) when bus != nil and fly != nil,
    do: {:error, "one Bus route: --bus-host/--bus-port or --fly-app/--fly-remote-port"}

  defp route(_bus, _fly), do: :ok

  defp port?(port),
    do: Regex.match?(~r/\A[1-9][0-9]{0,4}\z/, port) and String.to_integer(port) <= 65_535

  defp fly(nil, nil, _infisical), do: {:ok, nil}

  # The Fly proxy's token comes from Infisical: a Fly proxy needs its project.
  defp fly(_app, _port, nil),
    do: {:error, "--fly-app needs --infisical-project-id: its Fly token comes from Infisical"}

  defp fly(app, port, _infisical) when is_binary(app) and is_binary(port) do
    if Regex.match?(~r/\A[a-z0-9][a-z0-9-]{0,62}\z/, app) and port?(port),
      do: {:ok, {app, port}},
      else: {:error, "--fly-app must be a Fly app name and --fly-remote-port a port number"}
  end

  defp fly(_app, _port, _infisical),
    do: {:error, "--fly-app and --fly-remote-port go together"}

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
