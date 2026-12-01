defmodule AtlasRuntime.Sources.CredentialHomeTest do
  # IS-Atlas-116: where a Runtime reads its credentials. On a Mac whose machine.json says
  # `"credentials": "root"` (every install from Control), only the registered Runtime, and
  # only from the credential root, which every worker profile denies by path before it
  # exists: never from a Runtime home, which a worker started before that home was
  # registered does not deny. On a Mac without the mark (installed before, not migrated:
  # `atlas-runtime credentials migrate`), as before: the default or registered home only, its
  # Bus token only as server.token. The work source credential and the Bus token alike.
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias AtlasRuntime.Integrations.AtlasServer.Lifecycle
  alias AtlasRuntime.Sources.Credential

  @name "flow"

  setup do
    base = Path.join(System.tmp_dir!(), "cred-home-#{System.unique_integer([:positive])}")
    root = Path.join(base, "user/.config/atlas-runtime")
    default = Path.join(base, "user/.local/state/atlas-runtime")
    custom = Path.join(base, "elsewhere/rt")
    late = Path.join(base, "user/late-rt")

    for dir <- [root, default, custom, late], do: File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(base) end)

    for {key, value} <- [credential_root: root, default_home: default, unprotected_homes: false] do
      old = Application.get_env(:atlas_runtime, key)
      Application.put_env(:atlas_runtime, key, value)

      on_exit(fn ->
        if old == nil,
          do: Application.delete_env(:atlas_runtime, key),
          else: Application.put_env(:atlas_runtime, key, old)
      end)
    end

    %{root: root, default: default, custom: custom, late: late}
  end

  defp put(base, file, token) do
    path = Path.join(base, file)
    File.mkdir_p!(Path.dirname(path))
    for dir <- [base, Path.dirname(path)], do: File.chmod!(dir, 0o700)
    File.write!(path, token)
    File.chmod!(path, 0o600)
    path
  end

  defp source(base, token), do: put(base, "sources/#{@name}/token", token)

  defp machine(root, home, marked?) do
    machine = %{"runtime_home" => home, "machine" => "m1"}
    machine = if marked?, do: Map.put(machine, "credentials", "root"), else: machine
    File.write!(Path.join(root, "machine.json"), JSON.encode!(machine))
  end

  defp header({:ok, secret}), do: secret.()
  defp header(other), do: other

  # The Bus token as Lifecycle loads it from server.json (`token_file`).
  defp bus(home, token_file) do
    File.write!(
      Path.join(home, "server.json"),
      JSON.encode!(%{
        "environment" => "test",
        "machine" => "m1",
        "host" => "127.0.0.1",
        "port" => 7594,
        "token_file" => token_file,
        "workers" => ["w1"]
      })
    )

    try do
      {:ok, Lifecycle.load!(home).token}
    rescue
      error -> {:error, Exception.message(error)}
    end
  end

  describe "a Mac installed from Control (machine.json keeps credentials in the root)" do
    test "the registered Runtime reads both tokens from the root, never from its home", ctx do
      machine(ctx.root, ctx.custom, true)
      source(ctx.custom, "in-the-home")
      assert Credential.load(ctx.custom, @name) == {:error, {:credential, :missing}}

      source(ctx.root, "in-the-root")
      assert header(Credential.load(ctx.custom, @name)) == "Bearer in-the-root"

      put(ctx.custom, "server.token", "bus-in-the-home")
      assert {:error, why} = bus(ctx.custom, "server.token")
      assert why =~ "must lie inside #{ctx.root}:"

      file = put(ctx.root, "bus.token", "bus-in-the-root")
      assert bus(ctx.custom, file) == {:ok, "bus-in-the-root"}
    end

    test "no other Runtime reads one: not the default home, not another custom home", ctx do
      machine(ctx.root, ctx.custom, true)
      source(ctx.root, "in-the-root")

      for home <- [ctx.default, ctx.late] do
        source(home, "its-own")
        assert Credential.load(home, @name) == {:error, {:credential, :unprotected}}
        put(home, "server.token", "its-own-bus")
        assert {:error, _} = bus(home, "server.token")
      end
    end

    test "a home registered late, with a token already in it, still reads only the root", ctx do
      # A worker started while machine.json named another home never denied this one: what
      # lies in it is not used, whatever machine.json says later.
      machine(ctx.root, ctx.custom, true)
      source(ctx.late, "planted-before-registration")
      put(ctx.late, "server.token", "planted-bus")
      machine(ctx.root, ctx.late, true)

      assert Credential.load(ctx.late, @name) == {:error, {:credential, :missing}}
      assert {:error, _} = bus(ctx.late, "server.token")
    end

    test "the root's token is checked as strictly as a home's was", ctx do
      machine(ctx.root, ctx.custom, true)
      File.chmod!(source(ctx.root, "enrolled"), 0o644)
      assert Credential.load(ctx.custom, @name) == {:error, {:credential, :mode}}
    end
  end

  describe "a Mac installed before (no mark in machine.json): as before, until it migrates" do
    test "the default and the registered home read their own tokens, the Bus token with a warning",
         ctx do
      source(ctx.default, "static-default")
      assert header(Credential.load(ctx.default, @name)) == "Bearer static-default"

      machine(ctx.root, ctx.custom, false)
      source(ctx.custom, "static-registered")
      put(ctx.custom, "server.token", "core-secret-bus")
      assert header(Credential.load(ctx.custom, @name)) == "Bearer static-registered"

      log =
        capture_log(fn -> assert bus(ctx.custom, "server.token") == {:ok, "core-secret-bus"} end)

      assert log =~ "atlas-runtime credentials migrate"
      refute log =~ "core-secret-bus"
    end

    test "the home keeps only server.token: no other file of it is a Bus token", ctx do
      # A worker launched before the home was registered could have planted or read any file.
      machine(ctx.root, ctx.custom, false)
      put(ctx.custom, "notes/anything.txt", "planted-bus")
      put(ctx.custom, "server.token.tmp", "half-written-bus")

      for file <- [
            "notes/anything.txt",
            "server.token.tmp",
            Path.join(ctx.custom, "notes/anything.txt")
          ] do
        assert {:error, why} = bus(ctx.custom, file)
        assert why =~ "as server.token"
        refute why =~ "planted-bus"
      end
    end

    test "a home neither default nor registered reads none", ctx do
      machine(ctx.root, ctx.default, false)
      source(ctx.custom, "in-a-custom-home")
      put(ctx.custom, "server.token", "bus-in-a-custom-home")
      assert Credential.load(ctx.custom, @name) == {:error, {:credential, :unprotected}}
      assert {:error, why} = bus(ctx.custom, "server.token")
      assert why =~ "must lie inside #{ctx.root}:"
    end
  end

  describe "registered?/0: the credentials registered through Control (bus.registered)" do
    test "only machine.json's bus.registered true says so", ctx do
      path = Path.join(ctx.root, "machine.json")
      refute Credential.registered?()

      for {machine, expected} <- [
            {%{"credentials" => "root", "bus" => %{"registered" => true}}, true},
            {%{"credentials" => "root", "bus" => %{"host" => "core"}}, false},
            {%{"credentials" => "root", "bus" => %{"registered" => "true"}}, false},
            {%{"credentials" => "root"}, false}
          ] do
        File.write!(path, JSON.encode!(machine))
        assert Credential.registered?() == expected, inspect(machine)
      end

      File.write!(path, "{not json")
      refute Credential.registered?()
    end
  end
end
