defmodule AtlasRuntime.Sources.CredentialHomeTest do
  # IS-Atlas-116: a work source credential is read only where no worker of any Runtime home
  # on the Mac can read it: the credential root for the installed Runtime, else the default
  # or registered home; never another home.
  use ExUnit.Case, async: false

  alias AtlasRuntime.Sources.Credential

  @name "flow"

  setup do
    base = Path.join(System.tmp_dir!(), "cred-home-#{System.unique_integer([:positive])}")
    root = Path.join(base, "user/.config/atlas-runtime")
    default = Path.join(base, "user/.local/state/atlas-runtime")
    custom = Path.join(base, "elsewhere/rt")

    for dir <- [root, default, custom], do: File.mkdir_p!(dir)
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

    %{root: root, default: default, custom: custom}
  end

  defp put(base, token) do
    dir = Path.join([base, "sources", @name])
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    path = Path.join(dir, "token")
    File.write!(path, token)
    File.chmod!(path, 0o600)
  end

  defp register(root, home),
    do: File.write!(Path.join(root, "machine.json"), JSON.encode!(%{"runtime_home" => home}))

  defp header({:ok, secret}), do: secret.()
  defp header(other), do: other

  test "a home that is neither default nor registered reads no credential", ctx do
    put(ctx.custom, "token-in-a-custom-home")
    assert Credential.load(ctx.custom, @name) == {:error, {:credential, :unprotected}}

    # Registering another home does not make this one protected.
    register(ctx.root, ctx.default)
    assert Credential.load(ctx.custom, @name) == {:error, {:credential, :unprotected}}
  end

  test "the installed Runtime reads its credential from the credential root", ctx do
    register(ctx.root, ctx.custom)
    put(ctx.custom, "stale-one-in-the-home")
    put(ctx.root, "enrolled-one-in-the-root")
    assert header(Credential.load(ctx.custom, @name)) == "Bearer enrolled-one-in-the-root"
  end

  test "the default home, and the registered one without a root credential, read their own",
       ctx do
    put(ctx.default, "static-in-the-default-home")
    assert header(Credential.load(ctx.default, @name)) == "Bearer static-in-the-default-home"

    register(ctx.root, ctx.custom)
    put(ctx.custom, "static-in-the-registered-home")
    assert header(Credential.load(ctx.custom, @name)) == "Bearer static-in-the-registered-home"
  end

  test "the root credential is checked as strictly as a home's", ctx do
    register(ctx.root, ctx.custom)
    put(ctx.root, "enrolled")
    File.chmod!(Path.join([ctx.root, "sources", @name, "token"]), 0o644)
    assert Credential.load(ctx.custom, @name) == {:error, {:credential, :mode}}
  end
end
