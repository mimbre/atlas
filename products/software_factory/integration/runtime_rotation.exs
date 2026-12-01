# `atlas runtime install --new-credential` and `--retire-old` on the real path
# (IS-Atlas-116): the command's own code (platform/clients/agent, loaded here from its
# source) through a Control session over its Gateway, Facts on its in-memory rela, the
# product's model (Model.AtlasEyra). What is admitted is what Flow's registered credentials
# (`AtlasFlow.WorkSource.Registered`) read from Facts over the Bus.
# From products/software_factory/: MIX_ENV=test mix run integration/runtime_rotation.exs
ExUnit.start(seed: 0)

root = Path.expand("../../..", __DIR__)

for file <-
      ~w(transport/lib/atlas_control_transport.ex agent/lib/atlas_agent/protocol.ex
         agent/lib/atlas_agent/client.ex agent/lib/atlas_agent.ex
         agent/lib/atlas_agent/runtime_install.ex),
    do: Code.require_file(file, Path.join(root, "platform/clients"))

defmodule RuntimeRotation.Api do
  @moduledoc """
  `AtlasAgent` as the command calls it, with `after_read` (this process's dictionary):
  what happens once between the command's read of the change form and its write.
  """
  defdelegate exists(client, kind, key), to: AtlasAgent
  defdelegate put(client, kind, values, parent, cause), to: AtlasAgent
  defdelegate set(client, key, values, cause, expect), to: AtlasAgent

  def change_form(client, key) do
    read = AtlasAgent.change_form(client, key)

    case Process.delete(:after_read) do
      nil -> :ok
      meanwhile -> meanwhile.()
    end

    read
  end
end

defmodule RuntimeRotationTest do
  use ExUnit.Case, async: false

  alias AtlasAgent.RuntimeInstall
  alias AtlasFacts.FakeRela
  alias AtlasFlow.WorkSource.Registered

  @moduletag :tmp_dir
  # No Flow runs here, so Control never hears it settled: it shows the stored page at once.
  @moduletag capture_log: true
  @model Model.AtlasEyra
  @machine "new-mac"
  @holder "ada"

  setup %{tmp_dir: dir} do
    Application.put_env(:atlas_bus, :store, "rotation-#{System.unique_integer([:positive])}")
    Application.put_env(:atlas_control, :tui_user, @holder)
    Application.put_env(:atlas_control, :settle_ms, 0)
    rela = FakeRela.start(@model)
    {:ok, []} = FakeRela.create(rela, "people", @holder, %{"name" => "Ada"}, %{})

    start_supervised!({AtlasFacts.Server, rela: {FakeRela, rela}, data_dir: dir, model: @model})

    start_supervised!(
      {AtlasControl.Gateway,
       port: 0, name: :rotation_gateway, model: @model, actors: %{"decider" => @holder}}
    )

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(AtlasControl.Sessions),
          do: DynamicSupervisor.terminate_child(AtlasControl.Sessions, pid)
    end)

    settings = %{
      "control" => %{
        "host" => "127.0.0.1",
        "port" => AtlasControl.Gateway.port(:rotation_gateway)
      }
    }

    {:ok, client} = AtlasAgent.Client.connect("test", settings, "tui")
    on_exit(fn -> AtlasAgent.Client.close(client) end)

    {:ok, options} =
      RuntimeInstall.options(
        ~w(--machine #{@machine} --workers dev1 --for #{@holder} --build master-0123456789ab
           --source https://flow.example.ts.net:7596 --bus-host core.example.ts.net --bus-port 7594)
      )

    # Flow's registered credentials, read from this Facts over the Bus (`flow/registered`);
    # no core secret. Refreshed by the test only.
    start_supervised!({Registered, ttl: 3_600_000, exclude: []})

    %{rela: rela, client: client, settings: settings, options: options}
  end

  # The machinery's fields as rela holds them.
  defp stored(c) do
    {values, _version} = FakeRela.facts(c.rela)[@machine]
    values
  end

  # `atlas runtime install` with `extra` switches: its answer, as the command gives it.
  defp install(c, extra \\ []) do
    switches = %{
      renew: "--new-credential" in extra,
      replace: "--replace-new" in extra,
      revoke: "--revoke-old" in extra
    }

    RuntimeInstall.run(Map.merge(c.options, switches), c.client, RuntimeRotation.Api)
  end

  defp retire(c) do
    {:ok, options} = RuntimeInstall.options(~w(--machine #{@machine} --retire-old))
    RuntimeInstall.run(options, c.client, RuntimeRotation.Api)
  end

  defp token(made), do: made["tokens"]["work_source"]
  defp bus_raw(made), do: :crypto.hash(:sha256, made["tokens"]["bus"])

  # Who Flow, Code and the Bus admit, as Flow's registered credentials read Facts now.
  defp admitted(made) do
    :ok = Registered.refresh()

    Registered.lookup(token(made)) == {:ok, {@machine, @holder}} and
      :crypto.hash(:sha256, token(made)) in Registered.runtime_digests()[@machine] and
      bus_raw(made) in Registered.bus_digests()[@machine]
  end

  defp refused(made) do
    :ok = Registered.refresh()

    Registered.lookup(token(made)) == :unauthenticated and
      :crypto.hash(:sha256, token(made)) not in Registered.runtime_digests()[@machine] and
      bus_raw(made) not in Registered.bus_digests()[@machine]
  end

  # A installed, then rotated to B: both admitted, A kept as the previous one, no deadline.
  defp a_to_b(c) do
    assert {:runtime_install, a} = install(c)
    assert {:runtime_install, b} = install(c, ["--new-credential"])
    values = stored(c)
    assert values["previous_credential_sha256"] == RuntimeInstall.sha256(token(a))
    assert values["previous_bus_credential_sha256"] == RuntimeInstall.sha256(a["tokens"]["bus"])
    refute Map.has_key?(values, "previous_until")
    assert admitted(a) and admitted(b)
    {a, b}
  end

  test "rotated: A and B admitted until A is retired, over exactly what was read", c do
    {a, b} = a_to_b(c)

    # A second rotation while A is kept: refused, nothing written.
    before = stored(c)
    assert {:refused, [why]} = install(c, ["--new-credential"])
    assert why =~ "the old credentials are not retired"
    assert stored(c) == before

    assert {:runtime_install, %{"retired" => true}} = retire(c)
    assert stored(c)["previous_credential_sha256"] in [nil, ""]
    assert stored(c)["previous_bus_credential_sha256"] in [nil, ""]
    assert refused(a) and admitted(b)

    # Nothing left to retire; a new rotation goes again.
    assert {:refused, [why]} = retire(c)
    assert why =~ "keeps no old credentials"
    assert {:runtime_install, next} = install(c, ["--new-credential"])
    assert admitted(b) and admitted(next) and refused(a)
  end

  test "--replace-new replaces only the new credentials: A stays the previous one", c do
    {a, b} = a_to_b(c)

    assert {:runtime_install, c2} = install(c, ["--new-credential", "--replace-new"])
    assert stored(c)["previous_credential_sha256"] == RuntimeInstall.sha256(token(a))
    assert admitted(a) and admitted(c2) and refused(b)
  end

  test "a change between the command's read and its write: refused, nothing written", c do
    {a, b} = a_to_b(c)

    # Replaced meanwhile (another --replace-new): this one, read before it, is refused; the
    # other one stands, A still kept.
    Process.put(:after_read, fn ->
      assert {:runtime_install, _} = install(c, ~w(--new-credential --replace-new))
    end)

    assert {:refused, [why]} = install(c, ~w(--new-credential --replace-new))
    assert why =~ "changed meanwhile"
    assert admitted(a) and refused(b)
    replaced = stored(c)

    # Retired meanwhile: the retirement read before it is refused, nothing more written.
    Process.put(:after_read, fn -> assert {:runtime_install, _} = retire(c) end)
    assert {:refused, [why]} = retire(c)
    assert why =~ "changed meanwhile"
    assert stored(c)["credential_sha256"] == replaced["credential_sha256"]
    assert refused(a)
  end

  test "a retirement between Control's form and the write it sends: Facts refuses it", c do
    {_a, _b} = a_to_b(c)
    {:ok, form} = AtlasAgent.change_form(c.client, @machine)
    # From another session: this one keeps the form it read.
    {:ok, other} = AtlasAgent.Client.connect("test", c.settings, "tui")
    on_exit(fn -> AtlasAgent.Client.close(other) end)
    assert {:runtime_install, _} = retire(%{c | client: other})
    before = stored(c)

    # What a pending rotation would send: new digests only, A kept as the previous one.
    assert {:refused, _} =
             AtlasAgent.Client.submit(
               c.client,
               form["submit_to"],
               %{"credential_sha256" => String.duplicate("c", 64)},
               "rotation"
             )

    assert stored(c) == before
  end
end
