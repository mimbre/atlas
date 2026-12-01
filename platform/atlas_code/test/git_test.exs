defmodule AtlasCode.GitTest do
  # Code's Git endpoint (AtlasCode.Git): a Runtime with its work source token fetches a base's
  # ref over Git's smart HTTP; without a valid token it gets nothing. It pushes only the
  # result ref of a lease it holds live, as Flow answers (`leases`), and only as it answers:
  # created once (`:create`), or created and moved (`:update`, a legacy ref).
  use ExUnit.Case, async: false

  alias AtlasCode.Boundary
  alias AtlasCode.Boundary.Outcome

  setup {AtlasCode.TestDir, :tmp_dir}

  @client {"test:flow", [:snapshot]}
  @token "runtime-work-source-token"
  @other "other-runtime-work-source-token"
  @env "ATLAS_CODE_GIT_TEST_CREDENTIALS"

  defmodule Leases do
    @moduledoc """
    The live leases a test granted, as Flow's `leases` answers: {runtime, base, ref} and how
    it may write it, with the capability the push must present when granted with one. A
    lease granted `ending` ends right after it was asked about: the push it allowed still
    runs.
    """
    use Agent

    def start_link(_), do: Agent.start_link(fn -> %{} end, name: __MODULE__)
    def grant(lease, mode \\ :create), do: Agent.update(__MODULE__, &Map.put(&1, lease, mode))

    def grant_capable(lease, capability),
      do: Agent.update(__MODULE__, &Map.put(&1, lease, {:create, capability}))

    def revoke(lease), do: Agent.update(__MODULE__, &Map.delete(&1, lease))

    def ending(lease, mode \\ :create),
      do: Agent.update(__MODULE__, &Map.put(&1, {:ending, lease}, mode))

    def write(runtime, base_id, ref, capability) do
      lease = {runtime, base_id, ref}

      granted =
        Agent.get_and_update(__MODULE__, fn leases ->
          case Map.pop(leases, {:ending, lease}) do
            {nil, leases} -> {leases[lease], leases}
            {mode, leases} -> {mode, leases}
          end
        end)

      case granted do
        {mode, ^capability} -> mode
        {_mode, _other} -> nil
        mode -> mode
      end
    end
  end

  setup %{tmp_dir: dir} do
    source = Path.join(dir, "app-source")
    git(dir, ["init", "-q", "-b", "develop", source])
    File.mkdir_p!(Path.join(source, "lib"))
    File.write!(Path.join(source, "README.md"), "hello\n")
    File.write!(Path.join(source, "lib/app.ex"), "defmodule App, do: nil\n")
    # A package lockfile whose one dependency is a folder of the repository: npm ci, offline.
    File.mkdir_p!(Path.join(source, "dep"))
    File.mkdir_p!(Path.join(source, "web"))
    File.write!(Path.join(source, "dep/package.json"), ~s({"name":"dep","version":"1.0.0"}))
    File.write!(Path.join(source, "web/.gitignore"), "node_modules/\n")

    File.write!(
      Path.join(source, "web/package.json"),
      ~s({"name":"web","private":true,"dependencies":{"dep":"file:../dep"}})
    )

    File.write!(Path.join(source, "web/package-lock.json"), """
    {"name": "web", "lockfileVersion": 3, "requires": true, "packages": {
      "": {"name": "web", "dependencies": {"dep": "file:../dep"}},
      "../dep": {"version": "1.0.0"},
      "node_modules/dep": {"resolved": "../dep", "link": true}}}
    """)

    git(source, ["add", "-A"])
    git(source, ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "app"])
    remote = Path.join(dir, "app.git")
    git(dir, ["clone", "-q", "--bare", source, remote])

    home = Path.join(dir, "home")
    File.mkdir!(home)
    File.write!(Path.join(home, "runtime.token"), "code-token\n")
    File.chmod!(Path.join(home, "runtime.token"), 0o600)
    config = %{"port" => 0, "repositories" => %{"github.com/test/app" => "file://" <> remote}}
    File.write!(Path.join(home, "config.json"), JSON.encode!(config))
    {:ok, pid, _port} = AtlasCode.start(home, register: true)
    on_exit(fn -> AtlasCode.stop(pid) end)
    sha = &Base.encode16(:crypto.hash(:sha256, &1), case: :lower)

    credentials = %{
      "mini" => %{"holder" => "m", "token_sha256" => sha.(@token)},
      "other" => %{"holder" => "o", "token_sha256" => sha.(@other)}
    }

    System.put_env(@env, JSON.encode!(credentials))
    on_exit(fn -> System.delete_env(@env) end)
    start_supervised!(Leases)
    settings = %{"port" => 0, "credentials_env" => @env, "leases" => {Leases, :write}}
    git = start_supervised!({AtlasCode.Git, settings})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(git)

    %{url: "http://127.0.0.1:#{port}", dir: dir, settings: settings}
  end

  test "a Runtime fetches a base's ref, its dependencies prepared, with its token and only with it",
       %{url: url, dir: dir} do
    base_id = "code-" <> snapshot()
    ref = "refs/atlas/bases/" <> base_id
    cache = Path.join(dir, "runtime.git")
    git(dir, ["init", "-q", "--bare", cache])
    fetch = ["--git-dir", cache, "fetch", "-q", "#{url}/bases/#{base_id}", "+#{ref}:#{ref}"]

    {_, 0} = System.cmd("git", fetch, env: header(@token), stderr_to_stdout: true)

    # The base's commit, and on it one commit that adds what npm ci installed.
    assert git(dir, ["--git-dir", cache, "rev-parse", ref <> "^"]) ==
             git(dir, ["-C", Path.join(dir, "app-source"), "rev-parse", "develop"])

    assert git(dir, ["--git-dir", cache, "diff", "--name-only", ref <> "^", ref]) ==
             "web/node_modules/.package-lock.json\nweb/node_modules/dep\n"

    assert git(dir, ["--git-dir", cache, "show", ref <> ":README.md"]) == "hello\n"

    for env <- [header("another-token"), [{"GIT_TERMINAL_PROMPT", "0"}]] do
      other = Path.join(dir, "other-#{System.unique_integer([:positive])}.git")
      git(dir, ["init", "-q", "--bare", other])
      args = ["--git-dir", other | Enum.drop(fetch, 2)]
      assert {_, status} = System.cmd("git", args, env: env, stderr_to_stdout: true)
      assert status != 0
    end
  end

  defmodule Registered do
    @moduledoc "The digests a test registered, as the work source's registered digests answer them."
    def runtime_digests, do: :persistent_term.get({__MODULE__, :digests}, %{})
  end

  test "a Runtime installed through Control fetches and pushes with its registered token (IS-Atlas-116)",
       %{dir: dir, settings: settings} do
    registered = %{
      "new-mac" => [:crypto.hash(:sha256, "registered-token")],
      # The core secret names `mini`: a digest registered for it is never `mini`'s.
      "mini" => [:crypto.hash(:sha256, "registered-mini")]
    }

    :persistent_term.put({Registered, :digests}, registered)
    on_exit(fn -> :persistent_term.erase({Registered, :digests}) end)

    git =
      start_supervised!(
        {AtlasCode.Git, Map.put(settings, "registered", {Registered, :runtime_digests})},
        id: :registered_git
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(git)
    base_id = "code-" <> snapshot()
    url = "http://127.0.0.1:#{port}/bases/#{base_id}"
    ls = fn env -> System.cmd("git", ["ls-remote", url], env: env, stderr_to_stdout: true) end

    assert {refs, 0} = ls.(header("registered-token"))
    assert refs =~ "refs/atlas/bases/" <> base_id
    # The secret's token still works next to it; an unknown one does not, nor one registered
    # for a Runtime the secret names.
    assert {_, 0} = ls.(header(@token))
    assert {_, status} = ls.(header("another-token"))
    assert status != 0
    assert {_, status} = ls.(header("registered-mini"))
    assert status != 0

    # It pushes the result of the lease it holds, as itself: `mini` may not.
    cache = fetched(dir, url, base_id, "registered-token")
    commit = result_commit(cache, dir, "refs/atlas/bases/" <> base_id, "registered\n")
    ref = lease_ref("TK-5")
    Leases.grant({"new-mac", base_id, ref})
    assert {_, status} = push(cache, url, "#{commit}:#{ref}", @token)
    assert status != 0
    assert {_, 0} = push(cache, url, "#{commit}:#{ref}", "registered-token")

    assert {:ok, %{"commit" => ^commit}} =
             AtlasCode.Service.result(AtlasCode.settings(), "github.com/test/app", ref)

    # Unregistered: turned away.
    :persistent_term.put({Registered, :digests}, %{})
    assert {_, status} = ls.(header("registered-token"))
    assert status != 0
  end

  test "only the Runtime holding a task's live lease writes its result, and only that ref (IS-Atlas-116)",
       %{url: url, dir: dir} do
    base_id = "code-" <> snapshot()
    base = "refs/atlas/bases/" <> base_id
    url = "#{url}/bases/#{base_id}"
    cache = fetched(dir, url, base_id, @token)
    mine = result_commit(cache, dir, base, "mine\n")
    poison = result_commit(cache, dir, base, "poisoned\n")
    ref = lease_ref("TK-1")
    Leases.grant({"mini", base_id, ref})
    assert {_, 0} = push(cache, url, "#{mine}:#{ref}", @token)

    {:ok, code} = AtlasCode.Service.base_repository(AtlasCode.settings(), base_id)
    refs = fn -> git(dir, ["--git-dir", code, "for-each-ref"]) end
    before = refs.()
    assert before =~ mine <> " commit\t" <> ref

    # What Code publishes for the task (`AtlasCode.Effects`) and resolves for a review or fix
    # on it (`AtlasCode.Service`): another Runtime's force push there must not change it.
    # Git's pre-receive hook refuses it.
    result = fn -> AtlasCode.Service.result(AtlasCode.settings(), "github.com/test/app", ref) end
    assert {out, status} = push(cache, url, "+#{poison}:#{ref}", @other)
    assert {:ok, %{"commit" => ^mine}} = result.()
    assert status != 0
    assert out =~ "atlas: #{ref}: not the result of a live lease this Runtime holds"

    # Nor the base, nor any other ref, for another Runtime; nor for the holder itself, but its
    # result: never the base, another task's result, a branch, a delete; nor its result next
    # to any of them (the push is one).
    refused = [
      {@other, ["+#{poison}:#{base}"]},
      {@other, ["#{poison}:refs/atlas/results/TK-9"]},
      {@other, ["#{poison}:refs/heads/poisoned"]},
      {@other, [":#{ref}"]},
      {@token, ["+#{poison}:#{base}"]},
      {@token, ["#{poison}:refs/atlas/results/TK-9"]},
      {@token, ["#{poison}:refs/heads/poisoned"]},
      {@token, [":#{ref}"]},
      {@token, ["+#{poison}:#{ref}", "+#{poison}:#{base}"]}
    ]

    pushed =
      for {token, refspecs} <- refused,
          {out, status} = push(cache, url, refspecs, token),
          status == 0 or not (out =~ "remote: atlas: "),
          do: {token, refspecs, out}

    assert pushed == []
    assert refs.() == before
    assert {out, _} = push(cache, url, ":#{ref}", @token)
    assert out =~ "atlas: #{ref}: a Runtime deletes no ref"

    # An unknown token is turned away before Git.
    assert {_, status} = push(cache, url, "+#{poison}:#{ref}", "unknown-token")
    assert status != 0

    # Flow no longer answers that it holds the lease (ended, expired, lost): refused too.
    Leases.revoke({"mini", base_id, ref})
    assert {_, status} = push(cache, url, "+#{poison}:#{ref}", @token)
    assert status != 0
    assert refs.() == before
    assert {:ok, %{"commit" => ^mine}} = result.()
  end

  test "a lease's own ref is created once: a repeated upload puts there only the same result re-dated, never another (IS-Atlas-116)",
       %{url: url, dir: dir} do
    base_id = "code-" <> snapshot()
    base = "refs/atlas/bases/" <> base_id
    url = "#{url}/bases/#{base_id}"
    cache = fetched(dir, url, base_id, @token)
    first = lease_ref("TK-7", 1)
    second = lease_ref("TK-7", 2)
    late = result_commit(cache, dir, base, "late\n")
    {:ok, code} = AtlasCode.Service.base_repository(AtlasCode.settings(), base_id)
    tip = &tip(code, &1)
    upload = &runtime_upload(%{cache: cache, dir: dir, url: url, base: base, ref: second}, &1)

    # Lease 1, the other Runtime's, is asked about while live and ends while its push runs:
    # that push still lands, on lease 1's own ref.
    Leases.ending({"other", base_id, first})
    assert {_, 0} = push(cache, url, "#{late}:#{first}", @other)
    assert tip.(first) == late

    # Lease 2, the mini's, has a ref of its own, which lease 1 cannot write.
    assert {_, status} = push(cache, url, "#{late}:#{second}", @other)
    assert status != 0
    assert tip.(second) == nil
    Leases.grant({"mini", base_id, second})
    assert {good, {_, 0}} = upload.(readme: "good\n", at: 1_000, token: @token)
    assert tip.(second) == good

    # This Runtime's upload again, its result dated by its attempt: the same commit, no push.
    assert {^good, {_, 0}} = upload.(readme: "good\n", at: 1_000, token: @token)

    # An older Runtime's upload again after a lost answer: its result committed again, now,
    # so only its dates differ. It holds the same result, so it is taken.
    assert {redated, {_, 0}} = upload.(readme: "good\n", at: 2_000, token: @token)
    assert redated != good
    assert tip.(second) == redated

    assert git(dir, ["--git-dir", code, "rev-parse", second <> "^{tree}"]) ==
             git(dir, ["--git-dir", code, "rev-parse", good <> "^{tree}"])

    # Never another result, nor the same tree under another message, nor a delete, by its
    # own Runtime with its lease live.
    for {attempt, refspec} <- [
          {"another result", fn -> upload.(readme: "again\n", at: 3_000, token: @token) end},
          {"another message",
           fn ->
             upload.(readme: "good\n", at: 2_000, token: @token, message: "Atlas result of x")
           end}
        ] do
      assert {_, {out, status}} = refspec.()
      assert status != 0, attempt
      assert out =~ "atlas: #{second}: a result is pushed once, never moved"
    end

    assert {out, status} = push(cache, url, ":#{second}", @token)
    assert status != 0
    assert out =~ "atlas: #{second}: a Runtime deletes no ref"
    assert tip.(second) == redated

    # Code publishes, and resolves for a later task, each lease's own (`Service.result/3`).
    result = &AtlasCode.Service.result(AtlasCode.settings(), "github.com/test/app", &1)
    assert {:ok, %{"commit" => ^redated}} = result.(second)
    assert {:ok, %{"commit" => ^late}} = result.(first)
  end

  test "a legacy ref (a lease granted before leases had refs of their own): its live lease moves it, an older Runtime's retry too; nothing else writes it, none deletes it (IS-Atlas-116)",
       %{url: url, dir: dir} do
    base_id = "code-" <> snapshot()
    base = "refs/atlas/bases/" <> base_id
    url = "#{url}/bases/#{base_id}"
    cache = fetched(dir, url, base_id, @token)
    legacy = "refs/atlas/results/TK-8"
    {:ok, code} = AtlasCode.Service.base_repository(AtlasCode.settings(), base_id)
    tip = &tip(code, &1)
    upload = &runtime_upload(%{cache: cache, dir: dir, url: url, base: base, ref: legacy}, &1)

    # Attempt 1, the other Runtime's, pushed the task's one ref, then was lost before its
    # ended was recorded.
    Leases.grant({"other", base_id, legacy}, :update)
    assert {first, {_, 0}} = upload.(readme: "first\n", at: 1_000, token: @other)
    Leases.revoke({"other", base_id, legacy})
    assert tip.(legacy) == first

    # Attempt 2, the mini's, granted before the deploy with the same ref, live across it:
    # its own result moves it.
    Leases.grant({"mini", base_id, legacy}, :update)
    assert {second, {_, 0}} = upload.(readme: "second\n", at: 2_000, token: @token)
    assert tip.(legacy) == second

    # An older Runtime's retry of that upload commits it again, now: taken too.
    assert {retried, {_, 0}} = upload.(readme: "second\n", at: 3_000, token: @token)
    assert retried != second
    assert tip.(legacy) == retried

    # Never by the lost attempt, another Runtime, a lease Flow granted since (it names its
    # own ref, never this one), nor by any once Flow no longer answers: never deleted.
    Leases.grant({"mini", base_id, lease_ref("TK-8", 3)})
    poison = result_commit(cache, dir, base, "poisoned\n")

    for {token, refspec} <- [{@other, "+#{poison}:#{legacy}"}, {@token, ":#{legacy}"}] do
      assert {out, status} = push(cache, url, refspec, token)
      assert status != 0
      assert out =~ "remote: atlas: #{legacy}: "
    end

    Leases.revoke({"mini", base_id, legacy})
    assert {_, status} = push(cache, url, "+#{poison}:#{legacy}", @token)
    assert status != 0
    assert tip.(legacy) == retried

    assert {:ok, %{"commit" => ^retried}} =
             AtlasCode.Service.result(AtlasCode.settings(), "github.com/test/app", legacy)
  end

  test "a lease with a capability is written only with it; its settled result stays what it was (PR #580 review)",
       %{url: url, dir: dir} do
    base_id = "code-" <> snapshot()
    base = "refs/atlas/bases/" <> base_id
    url = "#{url}/bases/#{base_id}"
    cache = fetched(dir, url, base_id, @token)
    {:ok, code} = AtlasCode.Service.base_repository(AtlasCode.settings(), base_id)
    mine = result_commit(cache, dir, base, "mine\n")
    poison = result_commit(cache, dir, base, "poisoned\n")
    settled = &String.replace(&1, ~r"\Arefs/atlas/(attempts|results)/", "refs/atlas/settled/")
    result = &AtlasCode.Service.result(AtlasCode.settings(), "github.com/test/app", &1)

    # The Runtime's bearer token alone (a stale process's) writes nothing of such a lease.
    ref = lease_ref("TK-5")
    Leases.grant_capable({"mini", base_id, ref}, "cap-of-5")

    for capability <- [nil, "not-it"] do
      assert {out, status} = push(cache, url, "#{poison}:#{ref}", @token, capability)
      assert status != 0
      assert out =~ "atlas: #{ref}: not the result of a live lease this Runtime holds"
    end

    assert {_, 0} = push(cache, url, "#{mine}:#{ref}", @token, "cap-of-5")

    # Its ended names its commit: settled only when the ref holds it, then never moved.
    assert AtlasCode.Git.settle(base_id, ref, settled.(ref), poison) == :mismatch
    assert tip(code, settled.(ref)) == nil
    assert AtlasCode.Git.settle(base_id, ref, settled.(ref), mine) == {:ok, mine}
    assert AtlasCode.Git.settle(base_id, ref, settled.(ref), nil) == {:ok, mine}
    assert AtlasCode.Git.settle(base_id, ref, settled.(ref), poison) == :mismatch
    assert {:ok, %{"commit" => ^mine}} = result.(settled.(ref))

    # No push writes a settled ref, whatever Flow answers for it.
    Leases.grant({"mini", base_id, settled.(ref)})
    assert {out, status} = push(cache, url, "+#{poison}:#{settled.(ref)}", @token)
    assert status != 0 and out =~ "not the result of a live lease"
    assert tip(code, settled.(ref)) == mine

    # A legacy ref moved after its ended was settled (a push allowed while the lease was
    # live, applied late) changes nothing that is read.
    legacy = "refs/atlas/results/TK-6"
    Leases.grant({"mini", base_id, legacy}, :update)
    assert {_, 0} = push(cache, url, "#{mine}:#{legacy}", @token)
    pin = "refs/atlas/settled/TK-6/1-" <> String.duplicate("a", 22)
    assert AtlasCode.Git.settle(base_id, legacy, pin, nil) == {:ok, mine}
    assert {_, 0} = push(cache, url, "+#{poison}:#{legacy}", @token)
    assert tip(code, legacy) == poison
    assert AtlasCode.Git.settle(base_id, legacy, pin, nil) == {:ok, mine}
    assert {:ok, %{"commit" => ^mine}} = result.(pin)

    # Nothing pushed: nothing to pin; not a result ref or settled name: refused.
    none = lease_ref("TK-9")
    assert AtlasCode.Git.settle(base_id, none, settled.(none), nil) == :none
    assert AtlasCode.Git.settle(base_id, "refs/heads/develop", settled.(ref), nil) == :error
    assert AtlasCode.Git.settle(base_id, ref, "refs/heads/pinned", nil) == :error
  end

  test "a Runtime pushes a result commit on the base under the ref Flow named", %{
    url: url,
    dir: dir
  } do
    base_id = "code-" <> snapshot()
    base = "refs/atlas/bases/" <> base_id
    cache = Path.join(dir, "runtime.git")
    git(dir, ["init", "-q", "--bare", cache])
    fetch = ["--git-dir", cache, "fetch", "-q", "--depth", "1", "#{url}/bases/#{base_id}"]
    {_, 0} = System.cmd("git", fetch ++ ["+#{base}:#{base}"], env: header(@token))

    blob = cache |> git_in(["hash-object", "-w", "--stdin"], "changed\n") |> String.trim()
    index = [{"GIT_INDEX_FILE", Path.join(dir, "index")}]
    git_in(cache, ["read-tree", base], "", index)
    git_in(cache, ["update-index", "--add", "--cacheinfo", "100644,#{blob},README.md"], "", index)
    tree = cache |> git_in(["write-tree"], "", index) |> String.trim()

    commit =
      cache |> git_in(["commit-tree", tree, "-p", base, "-m", "result"], "") |> String.trim()

    push = ["--git-dir", cache, "push", "-q", "#{url}/bases/#{base_id}"]
    result = lease_ref("TK-1")
    Leases.grant({"mini", base_id, result})
    {_, 0} = System.cmd("git", push ++ ["#{commit}:#{result}"], env: header(@token))

    {:ok, code} = AtlasCode.Service.base_repository(AtlasCode.settings(), base_id)
    assert git(dir, ["--git-dir", code, "rev-parse", result]) == commit <> "\n"
    assert git(dir, ["--git-dir", code, "show", result <> ":README.md"]) == "changed\n"

    # The result resolves like a branch, so a review gets it as its base: its commit, and on
    # it the dependencies.
    reviewed = "code-" <> snapshot(result)
    ref = "refs/atlas/bases/" <> reviewed
    fetch = ["--git-dir", cache, "fetch", "-q", "#{url}/bases/#{reviewed}", "+#{ref}:#{ref}"]
    {_, 0} = System.cmd("git", fetch, env: header(@token), stderr_to_stdout: true)
    assert git(dir, ["--git-dir", cache, "rev-parse", ref <> "^"]) == commit <> "\n"
    assert git(dir, ["--git-dir", cache, "show", ref <> ":README.md"]) == "changed\n"
  end

  test "an update of a pull: develop merged into its head, conflicts marked; the result on it folds into one merge",
       %{url: url, dir: dir} do
    # The pull's head and develop change the README each their own way.
    source = Path.join(dir, "app-source")
    remote = Path.join(dir, "app.git")
    commit = ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qam"]
    git(source, ["checkout", "-q", "-b", "feature"])
    File.write!(Path.join(source, "README.md"), "pull\n")
    git(source, commit ++ ["pull"])
    git(source, ["checkout", "-q", "develop"])
    File.write!(Path.join(source, "README.md"), "develop\n")
    git(source, commit ++ ["develop"])
    git(source, ["push", "-q", remote, "develop", "feature:refs/pull/7/head"])
    head = source |> git(["rev-parse", "feature"]) |> String.trim()
    develop = source |> git(["rev-parse", "develop"]) |> String.trim()

    update = "refs/atlas/updates/7/develop"
    base_id = "code-" <> snapshot(update)
    base = "refs/atlas/bases/" <> base_id
    cache = Path.join(dir, "runtime.git")
    git(dir, ["init", "-q", "--bare", cache])
    fetch = ["--git-dir", cache, "fetch", "-q", "#{url}/bases/#{base_id}", "+#{base}:#{base}"]
    {_, 0} = System.cmd("git", fetch, env: header(@token), stderr_to_stdout: true)

    # The base's commit is the merge: the pull's head and develop, the conflict marked.
    merge = cache |> git_in(["rev-parse", base <> "^"], "") |> String.trim()
    assert git_in(cache, ["rev-parse", merge <> "^@"], "") == head <> "\n" <> develop <> "\n"
    readme = git_in(cache, ["show", merge <> ":README.md"], "")
    assert readme =~ "<<<<<<<" and readme =~ "pull" and readme =~ "develop"

    assert git_in(cache, ["log", "-1", "--format=%B", merge], "") =~
             ~r/\AAtlas: merge develop into pull #7\n\nConflicts:\n\tREADME.md/

    # Its agent resolves it; the Runtime pushes its result on the merge.
    blob = cache |> git_in(["hash-object", "-w", "--stdin"], "both\n") |> String.trim()
    index = [{"GIT_INDEX_FILE", Path.join(dir, "index")}]
    git_in(cache, ["read-tree", merge], "", index)
    git_in(cache, ["update-index", "--add", "--cacheinfo", "100644,#{blob},README.md"], "", index)
    tree = cache |> git_in(["write-tree"], "", index) |> String.trim()

    result =
      cache |> git_in(["commit-tree", tree, "-p", merge, "-m", "result"], "") |> String.trim()

    ref = lease_ref("TK-2")
    Leases.grant({"mini", base_id, ref})
    push = ["--git-dir", cache, "push", "-q", "#{url}/bases/#{base_id}"]
    {_, 0} = System.cmd("git", push ++ ["#{result}:#{ref}"], env: header(@token))

    # Published onto the pull: one merge commit, the result's tree on the pull's head and
    # develop, no commit with conflict markers; the result's ref names it, and it folds once.
    {:ok, code} = AtlasCode.Service.base_repository(AtlasCode.settings(), base_id)
    folded = AtlasCode.Effects.fold(code, result, ref)
    assert folded != result
    assert git_in(code, ["rev-parse", folded <> "^@"], "") == head <> "\n" <> develop <> "\n"
    assert git_in(code, ["show", folded <> ":README.md"], "") == "both\n"

    assert git_in(code, ["log", "-1", "--format=%s", folded], "") =~
             "Merge develop into pull #7"

    assert git_in(code, ["rev-parse", ref], "") == folded <> "\n"
    assert AtlasCode.Effects.fold(code, folded, ref) == folded
    assert AtlasCode.Effects.fold(code, result, ref) == folded
  end

  test "an update that conflicts in mix.lock prepares its dependencies from develop's mix.lock (IS-Atlas-132)",
       %{url: url, dir: dir} do
    # `mix` is a stand-in on PATH: like `mix deps.get` it refuses a lockfile with conflict
    # markers; otherwise it fetches a dependency that records the lockfile it was given.
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)

    File.write!(Path.join(bin, "mix"), """
    #!/bin/sh
    [ "$1" = deps.get ] || exit 2
    grep -q '^<<<<<<<' mix.lock && exit 1
    mkdir -p deps/pkg && cp mix.lock deps/pkg/locked
    """)

    File.chmod!(Path.join(bin, "mix"), 0o755)
    path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> path)
    on_exit(fn -> System.put_env("PATH", path) end)

    # The pull's head and develop each lock another version of the package.
    source = Path.join(dir, "app-source")
    remote = Path.join(dir, "app.git")
    commit = ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm"]

    lock = fn version ->
      File.write!(Path.join(source, "mix.lock"), ~s(%{\n  "pkg" => #{version},\n}\n))
      git(source, ["add", "mix.lock"])
    end

    lock.("1")
    git(source, commit ++ ["locked"])
    git(source, ["checkout", "-q", "-b", "feature"])
    lock.("2")
    git(source, commit ++ ["pull"])
    git(source, ["checkout", "-q", "develop"])
    lock.("3")
    git(source, commit ++ ["develop"])
    git(source, ["push", "-q", remote, "develop", "feature:refs/pull/7/head"])
    head = source |> git(["rev-parse", "feature"]) |> String.trim()
    develop = source |> git(["rev-parse", "develop"]) |> String.trim()

    update = "refs/atlas/updates/7/develop"
    base_id = "code-" <> snapshot(update)
    base = "refs/atlas/bases/" <> base_id
    cache = Path.join(dir, "runtime.git")
    git(dir, ["init", "-q", "--bare", cache])
    fetch = ["--git-dir", cache, "fetch", "-q", "#{url}/bases/#{base_id}", "+#{base}:#{base}"]
    {_, 0} = System.cmd("git", fetch, env: header(@token), stderr_to_stdout: true)

    # The update task's checkout: the merge, its mix.lock conflict marked and listed ...
    merge = cache |> git_in(["rev-parse", base <> "^"], "") |> String.trim()
    assert git_in(cache, ["rev-parse", merge <> "^@"], "") == head <> "\n" <> develop <> "\n"
    assert git_in(cache, ["show", merge <> ":mix.lock"], "") =~ ~r/^<<<<<<< /m

    assert git_in(cache, ["log", "-1", "--format=%B", merge], "") =~
             ~r/\AAtlas: merge develop into pull #7\n\nConflicts:\n\tmix.lock\n/

    # ... and on it the dependencies, prepared from develop's mix.lock; the conflicted one
    # stays for its agent to regenerate.
    assert git_in(cache, ["show", base <> ":deps/pkg/locked"], "") =~ ~s("pkg" => 3)
    assert git_in(cache, ["show", base <> ":mix.lock"], "") =~ ~r/^<<<<<<< /m

    # Exactly the dependencies develop itself gets, from the same kept tree.
    {:ok, code} = AtlasCode.Service.base_repository(AtlasCode.settings(), base_id)
    prepared = AtlasCode.Dependencies.prepared(code, develop)

    assert git_in(code, ["diff", "--name-only", develop, prepared], "") ==
             git_in(cache, ["diff", "--name-only", merge, base], "")

    assert git_in(code, ["rev-parse", prepared <> ":deps"], "") ==
             git_in(cache, ["rev-parse", base <> ":deps"], "")
  end

  test "a CI fix of a pull someone else pushed onto starts from its head, and Code pushes it as a fast-forward (IS-Atlas-131)",
       %{url: url, dir: dir} do
    # The pull Code opened from the published result, and on it a commit someone else
    # pushed; develop has not moved, so the pull's head holds it.
    source = Path.join(dir, "app-source")
    remote = Path.join(dir, "app.git")
    commit = ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qam"]
    app = source |> git(["rev-parse", "develop"]) |> String.trim()
    git(source, ["checkout", "-q", "-b", "feature"])
    File.write!(Path.join(source, "README.md"), "published\n")
    git(source, commit ++ ["published"])
    published = source |> git(["rev-parse", "HEAD"]) |> String.trim()
    File.write!(Path.join(source, "lib/app.ex"), "defmodule App, do: :theirs\n")
    git(source, commit ++ ["theirs"])
    theirs = source |> git(["rev-parse", "HEAD"]) |> String.trim()
    git(source, ["push", "-q", remote, "feature:refs/pull/7/head"])

    # The CI fix's base: the pull's head itself, no merge (it holds develop already), with
    # the base's dependencies on it.
    update = "refs/atlas/updates/7/develop"
    base_id = "code-" <> snapshot(update)
    base = "refs/atlas/bases/" <> base_id
    cache = Path.join(dir, "runtime.git")
    git(dir, ["init", "-q", "--bare", cache])
    fetch = ["--git-dir", cache, "fetch", "-q", "#{url}/bases/#{base_id}", "+#{base}:#{base}"]
    {_, 0} = System.cmd("git", fetch, env: header(@token), stderr_to_stdout: true)
    assert git_in(cache, ["rev-parse", base <> "^"], "") == theirs <> "\n"
    assert git_in(cache, ["show", base <> "^:lib/app.ex"], "") =~ ":theirs"

    # Its agent fixes the README on it; the Runtime pushes its result on the pull's head.
    fix = fn on, task ->
      blob = cache |> git_in(["hash-object", "-w", "--stdin"], "fixed\n") |> String.trim()
      index = [{"GIT_INDEX_FILE", Path.join(dir, "index-" <> task)}]
      git_in(cache, ["read-tree", on], "", index)

      git_in(
        cache,
        ["update-index", "--add", "--cacheinfo", "100644,#{blob},README.md"],
        "",
        index
      )

      tree = cache |> git_in(["write-tree"], "", index) |> String.trim()
      result = cache |> git_in(["commit-tree", tree, "-p", on, "-m", task], "") |> String.trim()
      push = ["--git-dir", cache, "push", "-q", "#{url}/bases/#{base_id}"]
      Leases.grant({"mini", base_id, lease_ref(task)})

      {_, 0} =
        System.cmd("git", push ++ ["#{result}:#{lease_ref(task)}"], env: header(@token))

      result
    end

    fixed = fix.(theirs, "TK-3")

    # GitHub holds the pull's branch at their commit.
    gh = start_supervised!(AtlasCode.FakeGitHub)

    for {sha, parents} <- [
          {app, []},
          {published, [app]},
          {theirs, [published]},
          {fixed, [theirs]}
        ],
        do: AtlasCode.FakeGitHub.commit(gh, sha, parents)

    AtlasCode.FakeGitHub.branch(gh, "develop", app)
    AtlasCode.FakeGitHub.branch(gh, "atlas/TK-1", theirs)

    AtlasCode.FakeGitHub.put_pull(gh, 7, %{
      "head" => theirs,
      "head_ref" => "atlas/TK-1",
      "base" => "develop"
    })

    effects =
      AtlasCode.Effects.new(
        dir: Path.join(dir, "effects"),
        github: {AtlasCode.FakeGitHub, AtlasCode.FakeGitHub.config(gh)},
        repositories: ["test/app"]
      )

    push = fn id, task ->
      r = %{
        "version" => 1,
        "id" => String.duplicate(id, 64),
        "run" => "run-1",
        "entry" => 9,
        "name" => "push",
        "subject" => "IS-1",
        "service" => "code",
        "operation" => "publish",
        "fingerprint_definition" => %{"fields" => ["title"], "relations" => []},
        "fingerprint" => "f",
        "payload" => %{"title" => "Fix the README"},
        "input" => %{
          "repository" => "github.com/test/app",
          "base" => "develop",
          "result" => lease_ref(task),
          "pull" => "https://github.com/test/app/pull/7"
        }
      }

      AtlasCode.Effects.handle(effects, %{
        "operation" => "submit",
        "request" => r,
        "digest" => AtlasBus.Digest.of_term(r)
      })
    end

    # Pushed as it is, a fast-forward of the branch: no branch_taken, their commit kept.
    assert %{"status" => "done", "outputs" => %{"head" => ^fixed}} = push.("a", "TK-3")
    assert AtlasCode.FakeGitHub.get_pull(gh, 7)["head"] == fixed
    assert [{:push, "atlas/TK-1", ^fixed}] = AtlasCode.FakeGitHub.writes(gh)
    assert git_in(remote, ["rev-parse", "refs/pull/7/head"], "") == theirs <> "\n"

    # A fix made on the run's latest result instead (the published one, under their commit)
    # is what Code refused before (IS-Atlas-121): never forced onto the branch.
    {_, 0} =
      System.cmd("git", ["--git-dir", cache, "fetch", "-q", remote, published],
        stderr_to_stdout: true
      )

    stale = fix.(published, "TK-4")
    AtlasCode.FakeGitHub.commit(gh, stale, [published])
    assert %{"status" => "refused", "reason" => "branch_taken"} = push.("b", "TK-4")
    assert AtlasCode.FakeGitHub.get_pull(gh, 7)["head"] == fixed
  end

  # A lease's own result ref (`refs/atlas/attempts/<task>/<n>-<random>`), its random part
  # made of the task and `n` here.
  defp lease_ref(task, n \\ 1) do
    random = Base.url_encode64(:crypto.hash(:md5, "#{task}~#{n}"), padding: false)
    "refs/atlas/attempts/#{task}/#{n}-#{random}"
  end

  # The commit `ref` names in Code's repository `code`, or nil.
  defp tip(code, ref) do
    case System.cmd("git", ["--git-dir", code, "rev-parse", "--verify", "-q", ref]) do
      {out, 0} -> String.trim(out)
      _ -> nil
    end
  end

  # A Runtime's upload of its result, as `AtlasRuntime.Sources.Upload` makes it: its
  # folder's tree (here the base's with `readme`) committed on the base's commit as the
  # Atlas Runtime, `at` (unix seconds) its dates, and force-pushed to `ref`. This Runtime
  # dates it by its attempt; an older one by the clock at each upload, so a repeat makes
  # another commit of the same result. `{commit, push's {output, status}}`.
  defp runtime_upload(%{cache: cache, dir: dir, url: url, base: base, ref: ref}, opts) do
    blob = cache |> git_in(["hash-object", "-w", "--stdin"], opts[:readme]) |> String.trim()
    index = [{"GIT_INDEX_FILE", Path.join(dir, "index-#{System.unique_integer([:positive])}")}]
    git_in(cache, ["read-tree", base], "", index)
    git_in(cache, ["update-index", "--add", "--cacheinfo", "100644,#{blob},README.md"], "", index)
    tree = cache |> git_in(["write-tree"], "", index) |> String.trim()
    date = "@#{opts[:at]} +0000"
    message = Keyword.get(opts, :message, "Atlas result of w-1")

    env = [
      {"GIT_AUTHOR_NAME", "Atlas Runtime"},
      {"GIT_AUTHOR_EMAIL", "runtime@atlas"},
      {"GIT_AUTHOR_DATE", date},
      {"GIT_COMMITTER_NAME", "Atlas Runtime"},
      {"GIT_COMMITTER_EMAIL", "runtime@atlas"},
      {"GIT_COMMITTER_DATE", date}
    ]

    {commit, 0} =
      System.cmd(
        "git",
        ["--git-dir", cache, "-c", "commit.gpgsign=false", "commit-tree", tree] ++
          ["-p", base <> "^", "-m", message],
        env: env
      )

    commit = String.trim(commit)
    {commit, push(cache, url, "+#{commit}:#{ref}", opts[:token])}
  end

  # A Runtime's Git cache holding the base `base_id`, fetched from `url` with `token`.
  defp fetched(dir, url, base_id, token) do
    base = "refs/atlas/bases/" <> base_id
    cache = Path.join(dir, "runtime-#{System.unique_integer([:positive])}.git")
    git(dir, ["init", "-q", "--bare", cache])
    fetch = ["--git-dir", cache, "fetch", "-q", url, "+#{base}:#{base}"]
    {_, 0} = System.cmd("git", fetch, env: header(token), stderr_to_stdout: true)
    cache
  end

  # A commit on `base` in `cache` whose README.md is `readme`.
  defp result_commit(cache, dir, base, readme) do
    blob = cache |> git_in(["hash-object", "-w", "--stdin"], readme) |> String.trim()
    index = [{"GIT_INDEX_FILE", Path.join(dir, "index-#{System.unique_integer([:positive])}")}]
    git_in(cache, ["read-tree", base], "", index)
    git_in(cache, ["update-index", "--add", "--cacheinfo", "100644,#{blob},README.md"], "", index)
    tree = cache |> git_in(["write-tree"], "", index) |> String.trim()
    cache |> git_in(["commit-tree", tree, "-p", base, "-m", readme], "") |> String.trim()
  end

  defp push(cache, url, refspecs, token, capability \\ nil) do
    args = ["--git-dir", cache, "push", "-q", url | List.wrap(refspecs)]
    System.cmd("git", args, env: header(token, capability), stderr_to_stdout: true)
  end

  defp git_in(git_dir, args, input, env \\ []) do
    file = Path.join(System.tmp_dir!(), "git-in-#{System.unique_integer([:positive])}")
    File.write!(file, input)
    script = ~s(exec git --git-dir "$0" "$@" < "$GIT_IN")
    config = ["-c", "user.name=t", "-c", "user.email=t@t"]

    {output, 0} =
      System.cmd("sh", ["-c", script, git_dir | config ++ args], env: [{"GIT_IN", file} | env])

    output
  end

  defp header(token, capability \\ nil) do
    headers =
      ["Authorization: Bearer " <> token] ++
        if(capability, do: ["Lease-Capability: " <> capability], else: [])

    [{"GIT_TERMINAL_PROMPT", "0"}, {"GIT_CONFIG_COUNT", "#{length(headers)}"}] ++
      for {value, n} <- Enum.with_index(headers),
          pair <- [{"GIT_CONFIG_KEY_#{n}", "http.extraHeader"}, {"GIT_CONFIG_VALUE_#{n}", value}],
          do: pair
  end

  # The hex of a snapshot of the repository's `reference` (develop, at `app`).
  defp snapshot(reference \\ "develop") do
    %Outcome.Resolved{revision: revision} =
      Boundary.resolve_reference(@client, %{
        "repository" => "github.com/test/app",
        "reference" => reference
      })

    repositories = [
      %{"repository" => "github.com/test/app", "revision" => revision, "path" => "app"}
    ]

    %Outcome.Created{snapshot_id: "sha256:" <> hex} =
      Boundary.create_snapshot(@client, %{"repositories" => repositories})

    hex
  end

  defp git(dir, args) do
    {output, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    output
  end
end
