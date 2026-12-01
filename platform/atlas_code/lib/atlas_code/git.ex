defmodule AtlasCode.Git do
  @moduledoc """
  Code's Git endpoint for Runtimes: Git's smart HTTP protocol (`git http-backend`), on
  127.0.0.1 behind the core's tailnet ingress (TLS ends there).

  A base is a repository URL of its own, `/bases/<base_id>`, which advertises the ref
  `refs/atlas/bases/<base_id>` on the base's prepared commit, the base's commit plus its
  dependencies (`AtlasCode.Service.base_repository/2`): a Runtime fetches that ref and never
  names a commit. A Runtime pushes a subject's result commit to the same URL, under the ref
  Flow named for its lease (`refs/atlas/attempts/<task>/<n>-<random>`, the lease's own; a
  lease Flow granted before leases had refs of their own names `refs/atlas/results/<task>`).

  **Who.** Every request needs `Authorization: Bearer <token>` with a Runtime's work source
  token, which names the Runtime: the credentials secret Flow's work source reads
  (`{runtime_id: {holder, token_sha256}}`, in the environment variable `credentials_env`
  names), read once when the endpoint starts; and, with `"registered" => {module,
  function}`, what that function answers at each request, `%{runtime_id => [raw sha256]}`:
  the digests registered in Facts for Runtimes installed through Control (IS-Atlas-116).
  Such a function caches its own reads. The secret wins: a digest registered for a Runtime
  it names is never admitted, and a token two registered Runtimes share admits neither.

  **Writes (IS-Atlas-116).** A Runtime writes only the result ref of the lease it holds
  live, on that lease's base: never another Runtime's or another lease's result, a base, any
  other ref; it never deletes a ref, nor writes once its lease ended, expired or was lost.
  Once the push's request is read whole, and before Git runs it (`git-receive-pack`), Code
  asks `"leases" => {module, function}` about each ref the push's commands name,
  `function.(runtime_id, base_id, ref, capability)`, from the lease as it is then;
  `capability` is the push's `Lease-Capability` header (nil without one): a lease Flow
  granted with a capability is written only with it, so the Runtime's bearer token alone
  (a stale process's, say) writes no such lease's result. It answers how:

  - `:create`: the lease's own ref. It is created once and holds that commit: a later push
    may only put the same commit there again, re-dated (an older Runtime's repeated upload
    commits its result again at another time: the same tree, parents, author, committer and
    message, other dates), never another result;
  - `:update`: a legacy ref (`refs/atlas/results/<task>`) of a lease Flow granted before
    leases had refs of their own: created or moved while that lease is live, as then. No
    lease granted since names one, so these end with those leases.

  Anything else answers no write, and a settled ref (`refs/atlas/settled/…`) is never asked
  about. Git's `pre-receive` hook (`core.hooksPath`, `<Code home>/git-hooks`, written before
  each run) then refuses the whole push when any command writes a ref not so answered, or
  one answered `:create` that exists already with another result, or deletes one. So what
  Git applies is checked, not what Code read of the request; and Git applies a command only
  while the ref still holds what the pushing client read, so a slow push never overwrites a
  later one.

  That answer is taken before Git runs: a lease can end while a push it allowed runs, and
  Facts says a lease expired only once Flow's sweep wrote it. Neither lets anything else be
  read as the task's result: when Flow records a lease's `ended` it first has Code pin the
  commit the lease's result ref holds then (`settle/3`) into
  `refs/atlas/settled/<task>/<n>-<random>`, created once, which no push writes; the task
  names that ref, and every later task and publication reads it. A push applied after
  (a legacy ref moved by one allowed while the lease was live, say) changes no settled ref.
  Without `leases` nothing is written.

  **Reads.** A fetch is bound to no lease: an admitted Runtime reads every base it names and
  every ref of that base's repository copy, other tasks' results too. A read changes
  nothing a later task or publication takes; what it reads is the work source's own
  repositories.

  The core's settings name the work source's functions for `registered` and `leases`, so
  Code names no other layer. `config :atlas_code, git: %{"port" => port, "credentials_env"
  => name, "registered" => mfa, "leases" => mfa}` starts it (`AtlasCode.Application`); it
  serves the registered Code (`AtlasCode.settings/0`).
  """
  @behaviour Plug
  import Plug.Conn

  alias AtlasCode.Service

  @hook """
  #!/bin/sh
  # AtlasCode.Git: a push writes only the refs Code found this Runtime's live lease may write:
  # each of ATLAS_GIT_CREATE (one per line) once, holding that commit, which it may only put
  # there again re-dated; each of ATLAS_GIT_UPDATE created or moved. It deletes none. Any
  # other command refuses it all.
  listed() { printf '%s\\n' "$1" | grep -qxF -e "$2"; }
  # A commit without its author's and committer's dates.
  undated() {
    git cat-file commit "$1" |
      awk 'body == 0 && $0 == "" { body = 1 }
           body == 0 && /^(author|committer) / { sub(/ [0-9]+ [-+][0-9]+$/, "") }
           { print }'
  }
  refused=0
  while read -r old new ref; do
    case "$new" in
      *[!0]*) ;;
      *) echo "atlas: $ref: a Runtime deletes no ref" >&2; refused=1; continue ;;
    esac
    if listed "$ATLAS_GIT_UPDATE" "$ref"; then continue; fi
    if ! listed "$ATLAS_GIT_CREATE" "$ref"; then
      echo "atlas: $ref: not the result of a live lease this Runtime holds" >&2
      refused=1
      continue
    fi
    case "$old" in
      *[!0]*) ;;
      *) continue ;;
    esac
    if [ "$(git cat-file -t "$new")" != commit ] || [ "$(undated "$old")" != "$(undated "$new")" ]; then
      echo "atlas: $ref: a result is pushed once, never moved" >&2
      refused=1
    fi
  done
  exit $refused
  """

  def child_spec(%{"port" => port, "credentials_env" => env} = settings) do
    secret =
      for {runtime, %{"token_sha256" => sha}} <- JSON.decode!(System.fetch_env!(env)),
          digest = Base.decode16!(sha, case: :lower),
          byte_size(digest) == 32,
          do: {runtime, digest}

    endpoint = %{secret: secret, registered: settings["registered"], leases: settings["leases"]}

    Bandit.child_spec(
      plug: {__MODULE__, endpoint},
      ip: {127, 0, 0, 1},
      port: port,
      startup_log: false
    )
  end

  @impl true
  def init(endpoint), do: endpoint

  @impl true
  def call(conn, endpoint) do
    case runtime(conn, endpoint) do
      nil -> send_resp(conn, 401, "")
      runtime -> serve(conn, runtime, endpoint.leases)
    end
  end

  @doc """
  Flow's settlement of a lease's result (the work source's `settle` setting): in
  base `base_id`'s repository, `expected` (the commit the lease's `ended` names), or without
  one the commit `ref` holds now, pinned into `settled`
  (`AtlasCode.Service.settle_result/5` on the registered Code).
  """
  def settle(base_id, ref, settled, expected),
    do: Service.settle_result(AtlasCode.settings(), base_id, ref, settled, expected)

  defp runtime(conn, %{secret: secret, registered: registered}) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] ->
        hash = :crypto.hash(:sha256, token)
        named(secret, hash) || named(registered(registered, secret), hash)

      _ ->
        nil
    end
  end

  defp named(digests, hash) do
    runtimes =
      for {runtime, digest} <- digests,
          :crypto.hash_equals(digest, hash),
          uniq: true,
          do: runtime

    case runtimes do
      [runtime] -> runtime
      _none_or_shared -> nil
    end
  end

  defp registered({module, function}, secret) when is_atom(module) and is_atom(function) do
    case apply(module, function, []) do
      %{} = digests -> registered_digests(digests, Map.new(secret))
      _ -> []
    end
  catch
    _, _ -> []
  end

  defp registered(_none, _secret), do: []

  defp registered_digests(digests, secret) do
    for {runtime, list} when is_binary(runtime) and is_list(list) <- digests,
        not is_map_key(secret, runtime),
        digest <- list,
        is_binary(digest) and byte_size(digest) == 32,
        do: {runtime, digest}
  end

  defp serve(%{path_info: ["bases", base_id | rest]} = conn, runtime, leases) do
    settings = AtlasCode.settings()
    {:ok, dir} = Service.base_repository(settings, base_id)
    capability = conn |> get_req_header("lease-capability") |> List.first()
    {body, conn} = body(conn, [])

    {create, update} =
      writable(conn, rest, body, &write(leases, runtime, base_id, &1, capability))

    input = Path.join(System.tmp_dir!(), "atlas-git-#{System.unique_integer([:positive])}")
    File.write!(input, body)

    env = [
      {"GIT_PROJECT_ROOT", Path.dirname(dir)},
      {"GIT_HTTP_EXPORT_ALL", "1"},
      {"PATH_INFO", Enum.join(["", Path.basename(dir) | rest], "/")},
      {"REQUEST_METHOD", conn.method},
      {"QUERY_STRING", conn.query_string},
      {"CONTENT_LENGTH", Integer.to_string(byte_size(body))},
      {"CONTENT_TYPE", header(conn, "content-type")},
      {"HTTP_CONTENT_ENCODING", header(conn, "content-encoding")},
      {"GIT_PROTOCOL", header(conn, "git-protocol")},
      # Git's reflog names the Runtime that pushed.
      {"REMOTE_USER", runtime},
      # A Runtime pushes its result commit (its lease's result ref) with receive-pack, which
      # writes only the refs of `create` and `update` (the pre-receive hook).
      {"ATLAS_GIT_CREATE", Enum.join(create, "\n")},
      {"ATLAS_GIT_UPDATE", Enum.join(update, "\n")},
      {"GIT_CONFIG_COUNT", "2"},
      {"GIT_CONFIG_KEY_0", "http.receivepack"},
      {"GIT_CONFIG_VALUE_0", "true"},
      {"GIT_CONFIG_KEY_1", "core.hooksPath"},
      {"GIT_CONFIG_VALUE_1", hooks(settings.home)}
    ]

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        env: for({key, value} <- env, do: {~c"#{key}", ~c"#{value}"}),
        args: ["-c", ~s(exec git http-backend < "$1"), "sh", input]
      ])

    try do
      respond(conn, port, "")
    after
      File.rm(input)
    end
  end

  # The refs a push's commands name that `write` answers `:create` and `:update` for; none
  # for any other request. Only which refs to ask about: the hook checks what Git applies.
  # Git never compresses a push's request; one that is compressed names none here, so
  # writes nothing.
  defp writable(%{method: "POST"}, ["git-receive-pack"], body, write) do
    modes = for ref <- body |> commands() |> Enum.uniq(), do: {ref, write.(ref)}
    {for({ref, :create} <- modes, do: ref), for({ref, :update} <- modes, do: ref)}
  end

  defp writable(_conn, _rest, _body, _write), do: {[], []}

  # The refs of a receive-pack request's commands: its pkt-lines up to the first flush,
  # each `<old> <new> <ref>` (the first one's capabilities after a NUL); a `shallow` line
  # names none.
  defp commands(<<"0000", _::binary>>), do: []

  defp commands(<<size::binary-size(4), rest::binary>>) do
    with {length, ""} when length > 4 <- Integer.parse(size, 16),
         <<line::binary-size(length - 4), rest::binary>> <- rest do
      command(line) ++ commands(rest)
    else
      _ -> []
    end
  end

  defp commands(_end), do: []

  defp command(line) do
    case Regex.run(~r/\A[0-9a-f]{40,64} [0-9a-f]{40,64} ([^\0\n ]+)/, line) do
      [_, ref] -> [ref]
      nil -> []
    end
  end

  # A settled ref is Code's own (`settle/3`): never a Runtime's, whatever `leases` answers.
  defp write(_leases, _runtime, _base_id, "refs/atlas/settled/" <> _, _capability), do: nil

  defp write({module, function}, runtime, base_id, ref, capability)
       when is_atom(module) and is_atom(function) do
    apply(module, function, [runtime, base_id, ref, capability])
  catch
    _, _ -> nil
  end

  defp write(_none, _runtime, _base_id, _ref, _capability), do: nil

  # Code's pre-receive hook, in `<home>/git-hooks`: written and made executable, then put in
  # place whole, before each run of Git, so a push never runs without it or with half of it.
  defp hooks(home) do
    dir = Path.join(home, "git-hooks")
    File.mkdir_p!(dir)
    partial = Path.join(dir, ".pre-receive-#{System.unique_integer([:positive])}")
    File.write!(partial, @hook)
    File.chmod!(partial, 0o755)
    File.rename!(partial, Path.join(dir, "pre-receive"))
    dir
  end

  defp header(conn, name), do: conn |> get_req_header(name) |> List.first("")

  defp body(conn, acc) do
    case read_body(conn) do
      {:ok, data, conn} -> {IO.iodata_to_binary([acc, data]), conn}
      {:more, data, conn} -> body(conn, [acc, data])
    end
  end

  # The CGI answer: its headers up to the blank line, then the body as it comes.
  defp respond(conn, port, buffer) do
    receive do
      {^port, {:data, data}} ->
        case :binary.split(buffer <> data, "\r\n\r\n") do
          [head, rest] -> stream(cgi_headers(conn, head), port, rest)
          [buffer] -> respond(conn, port, buffer)
        end
    end
  end

  defp cgi_headers(conn, head) do
    {status, conn} =
      head
      |> String.split("\r\n")
      |> Enum.reduce({200, conn}, fn line, {status, conn} ->
        [name, value] = String.split(line, ": ", parts: 2)

        case String.downcase(name) do
          "status" -> {value |> String.split(" ") |> hd() |> String.to_integer(), conn}
          name -> {status, put_resp_header(conn, name, value)}
        end
      end)

    send_chunked(conn, status)
  end

  defp stream(conn, port, data) do
    {:ok, conn} = if data == "", do: {:ok, conn}, else: chunk(conn, data)

    receive do
      {^port, {:data, data}} -> stream(conn, port, data)
      {^port, {:exit_status, _}} -> conn
    end
  end
end
