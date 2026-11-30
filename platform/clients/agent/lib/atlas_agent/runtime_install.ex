defmodule AtlasAgent.RuntimeInstall do
  @moduledoc """
  `atlas runtime install` (IS-Atlas-116, UC-Atlas-50): a supervisor gets, from Control,
  the one command that installs a Runtime on a Mac.

      atlas runtime install --machine <name> --workers <w1,w2> --for <you> \\
        --build <released build> --source <work source URL> --infisical-project-id <id> \\
        [--git <Code Git URL>] [--fly-app <app> --fly-remote-port <port>] \\
        [--releases <URL>] [--new-credential] [--env test|prod]

  It runs as the user at this Control client (Control's `tui_user`), never as an agent
  (`ATLAS_AS` set is refused): it makes the machinery `<name>` through Control, links that
  user as its supervisor (`runs_for`) and registers the sha256 of a credential it makes
  here, 32 random bytes that never reach Control, rela or a log. Facts stores the link and
  the digest only from that supervisor, for themselves (the model's write rules), so
  `--for` must name you. Flow's work source and Code's Git endpoint admit the Runtime by
  it (the credentials registered in Facts), without a core secret.

  Then it prints the install command: the release's `install-macos.sh`
  (`platform/atlas_runtime/host/macos/bootstrap.sh`), with the credential in its
  environment (`ATLAS_WORK_SOURCE_TOKEN=…`), never in a process's arguments. The Mac's
  Infisical identity is not Control's: the supervisor exports
  `INFISICAL_UNIVERSAL_AUTH_CLIENT_ID`/`_SECRET` before running it, unless that Mac's
  keychain holds them already.

  The credential is shown once. For a machinery that is there already the command is
  refused, unless `--new-credential` replaces its credential (the old one is turned away
  within 10 s) and prints the command with the new one.

  A lost answer loses no credential: before it writes anything, the command keeps the
  credential it made in `<state>/atlas/runtime-install/<env>-<machine>.credential`
  (`$XDG_STATE_HOME`, else `~/.local/state`; the folder 700, the file 600), and removes
  it only once the command is printed. Run again, it takes that credential instead of
  making one: when Facts holds its digest already (the write was stored, its answer
  lost) it prints the command again without writing; otherwise it finishes the same
  registration, also on a machinery an earlier run made.
  """

  @releases "https://github.com/mimbre/atlas/releases/download"
  @name ~r/\A[a-z][a-z0-9-]{0,23}\z/
  @worker ~r/\A[A-Za-z0-9._-]{1,64}\z/
  @build ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/
  @holder ~r/\A[A-Za-z0-9._-]{1,64}\z/
  @plain ~r/\A[A-Za-z0-9._\/:-]{1,128}\z/

  @usage """
  atlas runtime install --machine <name> --workers <w1,w2> --for <you> --build <build>
                        --source <work source https URL> --infisical-project-id <id>
                        [--git <Code Git https URL>] [--fly-app <app> --fly-remote-port <port>]
                        [--releases <URL>] [--new-credential]
  """

  @known ~w(machine workers for build source git infisical-project-id fly-app fly-remote-port releases)

  def usage, do: @usage

  @doc "The options of `atlas runtime install ARGS`: `{:ok, options}` or `{:error, why}`."
  def options(args) do
    {renew?, args} = {"--new-credential" in args, List.delete(args, "--new-credential")}

    with :ok <- as_supervisor(),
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
           want(
             flags,
             "infisical-project-id",
             &Regex.match?(@plain, &1),
             "the Infisical project of the machine's secrets"
           ),
         {:ok, git} <- optional(flags["git"], &https?/1, "--git must be Code's Git https:// URL"),
         {:ok, fly} <- fly(flags["fly-app"], flags["fly-remote-port"]),
         {:ok, releases} <- releases(flags["releases"]) do
      {:ok,
       %{
         machine: machine,
         workers: String.split(workers, ","),
         for: holder,
         build: build,
         source: source,
         git: git,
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
  The install command for `options` in environment `env` with `credential`: the
  release's `install-macos.sh`, downloaded, then run by zsh with its arguments, the
  credential in its environment only.
  """
  def command(options, env, credential) do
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
        options.source,
        "--infisical-project-id",
        options.infisical_project_id
      ] ++
        if(options.git, do: ["--git-url", options.git], else: []) ++
        case options.fly do
          {app, port} -> ["--fly-app", app, "--fly-remote-port", port]
          nil -> []
        end ++
        if(options.releases == @releases, do: [], else: ["--releases", options.releases])

    "curl -fsSLO #{sh_quote(installer)} && ATLAS_WORK_SOURCE_TOKEN=#{sh_quote(credential)} zsh install-macos.sh " <>
      Enum.map_join(args, " ", &sh_quote/1)
  end

  @doc """
  Makes (or, with `renew`, gives a new credential to) the machinery through `client`, then
  `{:runtime_install, %{"machinery", "for", "command", "pending"}}`; a refusal as Control
  gave it. The machinery is made with its name only; then the link to its supervisor and
  the digest (`AtlasAgent.set/4`: the link first, then the field; a new link clears an
  old digest in Facts). The credential comes from `dir`'s pending file when an earlier
  run left one (see the module doc), else it is made and kept there first.
  """
  def run(options, client, api \\ AtlasAgent, dir \\ pending_dir()) do
    file = Path.join(dir, "#{client.env}-#{options.machine}.credential")

    {credential, earlier?} =
      case pending(file) do
        {:ok, credential} -> {credential, true}
        :none -> {keep!(dir, file, credential()), false}
      end

    case register(options, client, api, sha256(credential), earlier?, file) do
      {:ok, key} ->
        {:runtime_install,
         %{
           "machinery" => key,
           "for" => options.for,
           "command" => command(options, client.env, credential),
           "pending" => file
         }}

      other ->
        other
    end
  end

  defp register(options, client, api, sha, earlier?, file) do
    register = %{"runs_for" => options.for, "credential_sha256" => sha}
    cause = "atlas runtime install: #{options.machine} for #{options.for}"

    case api.get(client, options.machine) do
      {:ok, item} ->
        cond do
          # Stored already, its answer lost: show the same command, write nothing.
          get_in(item, ["values", "credential_sha256"]) == sha ->
            {:ok, options.machine}

          earlier? or options.renew ->
            api.set(client, options.machine, register, cause)

          true ->
            File.rm(file)

            {:refused,
             [
               "#{options.machine} is there already; its credential cannot be shown again. " <>
                 "Give it a new one with --new-credential"
             ]}
        end

      _none ->
        with {:ok, key} <-
               api.put(client, "machinery", %{"name" => options.machine}, nil, cause),
             do: made(api.set(client, key, register, cause), key, options.for)
    end
  end

  defp made({:refused, reasons}, key, holder),
    do: {:refused, ["#{key} is made, but has no credential of #{holder}" | reasons]}

  defp made(answer, _key, _holder), do: answer

  @doc "The command reached the supervisor: its kept credential goes."
  def delivered(%{"pending" => file}) do
    _ = File.rm(file)
    :ok
  end

  def delivered(_made), do: :ok

  @doc "Where a credential waits until its command is shown."
  def pending_dir do
    state = System.get_env("XDG_STATE_HOME") || Path.join(System.user_home!(), ".local/state")
    Path.join(state, "atlas/runtime-install")
  end

  defp pending(file) do
    with {:ok, text} <- File.read(file),
         true <- Regex.match?(~r/\A[A-Za-z0-9_-]{43}\z/, text) do
      {:ok, text}
    else
      _ -> :none
    end
  end

  # In a folder only its owner reads, then 600, then in place.
  defp keep!(dir, file, credential) do
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    tmp = file <> ".tmp"
    File.rm(tmp)
    File.write!(tmp, credential, [:exclusive])
    File.chmod!(tmp, 0o600)
    File.rename!(tmp, file)
    credential
  end

  @doc "What `atlas runtime install` prints."
  def text(%{"machinery" => key, "for" => holder, "command" => command}) do
    """
    Machinery #{key} is made for #{holder}. Control keeps only the sha256 of its credential,
    which is in the command below and shown only now.

    On the Mac, logged in as the user that runs the Runtime, with the Mac's Infisical
    identity exported (INFISICAL_UNIVERSAL_AUTH_CLIENT_ID and _SECRET; not needed once its
    login keychain holds them), run:

     #{command}

    It installs the released Runtime and Code and loads their launch agents; running it again
    changes nothing. The credential is in the installer's environment, never in a process's
    arguments; the command starts with a space, so a shell with HIST_IGNORE_SPACE keeps it
    out of its history. Then give the Runtime its configuration through Control:

      atlas set #{key} configuration=@policy.json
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

  defp fly(nil, nil), do: {:ok, nil}

  defp fly(app, port) when is_binary(app) and is_binary(port) do
    if Regex.match?(~r/\A[a-z0-9][a-z0-9-]{0,62}\z/, app) and
         Regex.match?(~r/\A[1-9][0-9]{0,4}\z/, port) and String.to_integer(port) <= 65_535,
       do: {:ok, {app, port}},
       else: {:error, "--fly-app must be a Fly app name and --fly-remote-port a port number"}
  end

  defp fly(_app, _port), do: {:error, "--fly-app and --fly-remote-port go together"}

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
