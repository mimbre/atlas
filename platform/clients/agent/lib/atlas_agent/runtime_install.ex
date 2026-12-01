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
  within 10 s) and prints the command with the new one. A running Runtime keeps the
  credential it started with until it is restarted: quiesce it first (`atlas-runtime
  service drain` on the Mac, until `service status` shows no busy slot), then run the new
  command there and restart it (`atlas-runtime service stop`, then `launchctl kickstart
  gui/$(id -u)/com.mimbre.atlas-runtime`).

  It first reads whether the machinery exists. Control or Facts not answering stops it
  with nothing written. A plain install never replaces a stored credential: it makes the
  machinery, then registers the digest only while the change form still shows none
  (Control sends what the form read, and Facts refuses the write when the digest changed
  meanwhile). Only `--new-credential` replaces one.

  Nothing is kept on disk. When an answer is lost after a write was sent, the command says
  so: the credential it made may or may not be registered and is not shown again. Look
  with `atlas get <machine>`, and give it a new one with `--new-credential`; that is the
  way to recover. Two `--new-credential` runs that overlap: the one whose form is older is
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
  `{:runtime_install, %{"machinery", "for", "command"}}`; a refusal as Control gave it, or
  `{:error, why}`, which says whether anything may have been written. The machinery is
  made with its name only; then the link to its supervisor and the digest
  (`AtlasAgent.set/5`: the link first, then the field; a new link clears an old digest in
  Facts), on a plain install only over an empty digest.
  """
  def run(options, client, api \\ AtlasAgent) do
    credential = credential()
    register = %{"runs_for" => options.for, "credential_sha256" => sha256(credential)}
    cause = "atlas runtime install: #{options.machine} for #{options.for}"

    answer =
      case api.exists(client, "machinery", options.machine) do
        :missing ->
          with {:ok, key} <-
                 sent(api.put(client, "machinery", %{"name" => options.machine}, nil, cause)) do
            # Only over no digest: never a credential stored meanwhile.
            api.set(client, key, register, cause, %{"credential_sha256" => ""})
            |> sent()
            |> made(key, options.for)
          end

        :there when options.renew ->
          client |> api.set(options.machine, register, cause) |> sent()

        :there ->
          {:refused,
           [
             "#{options.machine} is there already; its credential cannot be shown again. " <>
               "Give it a new one with --new-credential"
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
           "command" => command(options, client.env, credential)
         }}

      {:lost, why} ->
        {:error,
         "the answer about #{options.machine} was lost (#{why}): its credential may or may " <>
           "not have been registered, and this one is not shown again. Look with `atlas get " <>
           "#{options.machine}`; give it a new one with --new-credential"}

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
    out of its history.

    A new credential (--new-credential) for a Mac whose Runtime runs already: the old one is
    refused from now on, and the running Runtime keeps using it until it is restarted. Its
    work should have been quiesced before (atlas-runtime service drain, until service status
    shows no busy slot). On that Mac, run the command above with the build it runs (only the
    newest command: an older one holds a revoked credential), then restart the Runtime:

      atlas-runtime service stop
      launchctl kickstart gui/$(id -u)/com.mimbre.atlas-runtime

    Then give the Runtime its configuration through Control:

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
