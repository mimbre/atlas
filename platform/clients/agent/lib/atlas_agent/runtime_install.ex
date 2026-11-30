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

  A lost answer loses no credential, and a retry never rotates one it was not asked to:

  - It first reads the machinery: absent (Control says it does not exist) or there.
    Anything else (Control or Facts not answering) stops it before it keeps or writes
    anything.
  - Then, before any write, it keeps the operation in the Runtime home, below `sources/`,
    which every worker sandbox profile denies (`sources/_install/<env>-<machine>.json`,
    folder 700, file 600): the credential, the supervisor, the intent (`create` when the
    machinery was absent, `rotate` with `--new-credential`) and the digest it saw then
    (`observed`). The Runtime home is `ATLAS_RUNTIME_HOME`, else `runtime_home` of
    `~/.config/atlas-runtime/machine.json`, else `~/.local/state/atlas-runtime`; when the
    first two differ it refuses. The record goes once the command is printed, or when
    Control refuses the write.
  - Run again with one kept, it continues only that operation, and only while what Facts
    holds is what it left or what it saw: its own digest stored already (the answer was
    lost) prints the command again without a write; a `create` finishes on an absent
    machinery or one without a digest; a `rotate` (run again with `--new-credential`)
    finishes while the digest is still the one it saw. Anything else (the digest changed
    meanwhile, the machinery gone, another supervisor, a record older than a day) is
    stale: refused, and the record removed, so the next run starts afresh.
  """

  @releases "https://github.com/mimbre/atlas/releases/download"
  # How long a kept install may wait to be finished or shown: then it is stale.
  @pending_seconds 86_400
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
  gave it, or `{:error, why}`. The machinery is made with its name only; then the link to
  its supervisor and the digest (`AtlasAgent.set/4`: the link first, then the field; a new
  link clears an old digest in Facts). The operation is kept in `dir` (default: the
  Runtime home's, `pending_dir/0`) as the module doc describes.
  """
  def run(options, client, api \\ AtlasAgent, dir \\ nil) do
    with {:ok, dir} <- if(dir, do: {:ok, dir}, else: pending_dir()),
         file = Path.join(dir, "#{client.env}-#{options.machine}.json"),
         {:ok, seen} <- machinery(api, client, options.machine),
         {:ok, operation} <- operation(pending(file), seen, options, dir, file),
         {:ok, key} <- register(operation, seen, options, client, api, file) do
      {:runtime_install,
       %{
         "machinery" => key,
         "for" => options.for,
         "command" => command(options, client.env, operation["credential"]),
         "pending" => file
       }}
    end
  end

  # The machinery as Control shows it: {:ok, nil} when it does not exist; any other failure
  # to read it stops the command.
  defp machinery(api, client, key) do
    with :there <- api.exists(client, "machinery", key),
         {:ok, item} <- api.get(client, key) do
      {:ok, item}
    else
      :missing -> {:ok, nil}
      {:error, why} -> {:error, "cannot read #{key}, nothing written: #{why}"}
      other -> {:error, "cannot read #{key}, nothing written: #{inspect(other)}"}
    end
  end

  defp digest(nil), do: nil
  defp digest(item), do: get_in(item, ["values", "credential_sha256"])

  # A new operation (kept before any write), or the kept one when it still holds.
  defp operation(:none, seen, options, dir, file) do
    cond do
      seen == nil ->
        {:ok, keep!(dir, file, new_operation("create", nil, options))}

      options.renew ->
        {:ok, keep!(dir, file, new_operation("rotate", digest(seen), options))}

      true ->
        {:refused,
         [
           "#{options.machine} is there already; its credential cannot be shown again. " <>
             "Give it a new one with --new-credential"
         ]}
    end
  end

  defp operation({:ok, kept}, seen, options, _dir, file) do
    stale =
      cond do
        System.os_time(:second) - kept["at"] > @pending_seconds -> "it is older than a day"
        kept["for"] != options.for -> "it was for #{kept["for"]}"
        digest(seen) == sha256(kept["credential"]) -> nil
        true -> stale(kept["intent"], seen, kept, options)
      end

    case stale do
      nil ->
        {:ok, kept}

      :ask_renew ->
        {:refused,
         [
           "an interrupted --new-credential of #{options.machine} is kept; run it again " <>
             "with --new-credential to finish it"
         ]}

      why ->
        _ = File.rm(file)
        {:refused, ["the interrupted install of #{options.machine} is stale (#{why}); run again"]}
    end
  end

  defp operation({:error, why}, _seen, _options, _dir, file),
    do: {:error, "cannot read the kept install #{file}, nothing written: #{why}"}

  # Whether what Facts holds still lets the kept operation finish: nil when it does. A create
  # finishes on an absent machinery or one without a digest; a rotate (asked again with
  # --new-credential) only while the digest is still the one it saw.
  defp stale("rotate", _seen, _kept, %{renew: false}), do: :ask_renew
  defp stale("create", nil, _kept, _options), do: nil
  defp stale(_intent, nil, _kept, options), do: "#{options.machine} is gone meanwhile"

  defp stale(intent, seen, kept, options) do
    stored = digest(seen)

    if (intent == "create" and stored in [nil, ""]) or
         (intent == "rotate" and stored == kept["observed"]),
       do: nil,
       else: "the credential of #{options.machine} changed meanwhile"
  end

  defp new_operation(intent, observed, options) do
    %{
      "credential" => credential(),
      "for" => options.for,
      "intent" => intent,
      "observed" => observed,
      "at" => System.os_time(:second)
    }
  end

  defp register(operation, seen, options, client, api, file) do
    sha = sha256(operation["credential"])
    register = %{"runs_for" => options.for, "credential_sha256" => sha}
    cause = "atlas runtime install: #{options.machine} for #{options.for}"

    answer =
      cond do
        # Stored already, its answer lost: show the same command, write nothing.
        digest(seen) == sha ->
          {:ok, options.machine}

        seen != nil ->
          made(api.set(client, options.machine, register, cause), options.machine, options.for)

        true ->
          with {:ok, key} <-
                 api.put(client, "machinery", %{"name" => options.machine}, nil, cause),
               do: made(api.set(client, key, register, cause), key, options.for)
      end

    # Control's refusal is an answer: nothing of this credential was stored.
    with {:refused, _} <- answer, do: File.rm(file)
    answer
  end

  defp made({:refused, reasons}, key, holder),
    do: {:refused, ["#{key} has no credential of #{holder}" | reasons]}

  defp made(answer, _key, _holder), do: answer

  @doc "The command reached the supervisor: its kept operation goes."
  def delivered(%{"pending" => file}) do
    _ = File.rm(file)
    :ok
  end

  def delivered(_made), do: :ok

  @doc """
  Where an operation waits until its command is shown: below the Runtime home's `sources/`,
  which every worker sandbox profile denies (the Runtime denies its home's `sources`
  to every worker). `{:ok, dir}` or `{:error, why}`.
  """
  def pending_dir do
    with {:ok, home} <- runtime_home(), do: {:ok, Path.join([home, "sources", "_install"])}
  end

  @doc false
  def runtime_home(user \\ System.user_home!()) do
    case System.get_env("ATLAS_RUNTIME_HOME") do
      env when env in [nil, ""] ->
        {:ok, Path.expand(configured_home(user) || Path.join(user, ".local/state/atlas-runtime"))}

      env ->
        configured = configured_home(user)

        cond do
          Path.type(env) != :absolute ->
            {:error, "ATLAS_RUNTIME_HOME must be an absolute path"}

          configured && Path.expand(configured) != Path.expand(env) ->
            {:error,
             "ATLAS_RUNTIME_HOME (#{env}) and machine.json's runtime_home (#{configured}) " <>
               "differ; set them alike"}

          true ->
            {:ok, Path.expand(env)}
        end
    end
  end

  defp configured_home(user) do
    with {:ok, text} <- File.read(Path.join(user, ".config/atlas-runtime/machine.json")),
         {:ok, %{"runtime_home" => home}} when is_binary(home) <- JSON.decode(text),
         do: home,
         else: (_ -> nil)
  end

  defp pending(file) do
    case File.read(file) do
      {:ok, text} -> kept(JSON.decode(text))
      {:error, :enoent} -> :none
      {:error, reason} -> {:error, :file.format_error(reason)}
    end
  end

  defp kept({:ok, %{"credential" => c, "for" => for, "intent" => i, "at" => at} = kept})
       when is_binary(c) and is_binary(for) and i in ["create", "rotate"] and is_integer(at) do
    if Regex.match?(~r/\A[A-Za-z0-9_-]{43}\z/, c),
      do: {:ok, kept},
      else: {:error, "not a kept install"}
  end

  defp kept(_decoded), do: {:error, "not a kept install"}

  # Each folder it makes 700, the record 600, then in place.
  defp keep!(dir, file, operation) do
    for path <- Enum.reverse([dir, Path.dirname(dir), Path.dirname(Path.dirname(dir))]),
        not File.exists?(path) do
      File.mkdir!(path)
      File.chmod!(path, 0o700)
    end

    File.chmod!(dir, 0o700)
    tmp = file <> ".tmp"
    _ = File.rm(tmp)
    File.write!(tmp, JSON.encode!(operation), [:exclusive])
    File.chmod!(tmp, 0o600)
    File.rename!(tmp, file)
    operation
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
