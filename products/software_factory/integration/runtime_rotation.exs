# `atlas runtime install --new-credential` on the real path (IS-Atlas-116): the command's
# own code (platform/clients/agent, loaded here from its source) through a Control session
# over its Gateway, Facts on its in-memory rela, the product's model (Model.AtlasEyra). Flow's
# handoff is the write `flow/registered` makes (`AtlasFlow.WorkSource.Registered`), sent
# from that endpoint. No time passes but the command's clock.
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
  alias AtlasBus.Envelope
  alias AtlasFacts.FakeRela

  @moduletag :tmp_dir
  # No Flow runs here, so Control never hears it settled: it shows the stored page at once.
  @moduletag capture_log: true
  @model Model.AtlasEyra
  @machine "new-mac"
  @holder "ada"
  @t0 ~U[2026-12-01 12:00:00Z]
  # How long a message may take to arrive: a bound for delivery, never a wait under test.
  @arrives 5_000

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

    %{rela: rela, client: client, options: options}
  end

  # The machinery's fields as rela holds them.
  defp stored(c) do
    {values, _version} = FakeRela.facts(c.rela)[@machine]
    values
  end

  defp install(c, at, extra \\ []) do
    options = %{c.options | renew: "--new-credential" in extra}
    RuntimeInstall.run(options, c.client, RuntimeRotation.Api, fn -> at end)
  end

  # Flow's handoff of the current credential, as `flow/registered` writes it.
  defp hand_off(sha) do
    Task.async(fn ->
      :ok = AtlasBus.attach("flow/registered")
      envelope = Envelope.new("fact", "machinery")

      :ok =
        AtlasBus.send(envelope, %{
          "op" => "change",
          "key" => @machine,
          "values" => %{"handed_off_sha256" => sha},
          "version" => nil,
          "by" => "flow",
          "cause" => "the Runtime used its new credential"
        })

      id = envelope.id
      assert_receive {:atlas_bus, %Envelope{id: ^id, class: "stored"}, _}, @arrives
    end)
    |> Task.await(@arrives)
  end

  defp at(hours), do: DateTime.add(@t0, hours * 3600)
  defp iso(at), do: at |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  # A installed, then rotated to B at t0: `{a, b}`, their digests.
  defp a_to_b(c) do
    assert {:runtime_install, _} = install(c, @t0)
    a = stored(c)["credential_sha256"]
    assert {:runtime_install, _} = install(c, @t0, ["--new-credential"])
    b = stored(c)["credential_sha256"]
    assert stored(c)["previous_credential_sha256"] == a
    assert stored(c)["previous_until"] == iso(at(24))
    {a, b}
  end

  test "B used, then rotated to C: B is the previous one, A is admitted nowhere", c do
    {a, b} = a_to_b(c)
    hand_off(b)

    assert {:runtime_install, _} = install(c, at(1), ["--new-credential"])
    after_c = stored(c)

    # Named, so a failure says which credential it found.
    named = %{a => "A", b => "B"}
    assert named[after_c["previous_credential_sha256"]] == "B"
    assert after_c["previous_until"] == iso(at(25))
    refute after_c["credential_sha256"] in [a, b]
    refute a in Map.values(after_c)
  end

  test "rotated again before the handoff: A stays the previous one, with its deadline", c do
    {a, b} = a_to_b(c)

    assert {:runtime_install, _} = install(c, at(1), ["--new-credential"])
    after_c = stored(c)

    assert after_c["previous_credential_sha256"] == a
    assert after_c["previous_until"] == iso(at(24))
    refute after_c["credential_sha256"] in [a, b]
  end

  test "the handoff between the command's read and its write: refused, nothing written", c do
    {_a, b} = a_to_b(c)
    Process.put(:after_read, fn -> hand_off(b) end)
    before = stored(c)

    assert {:refused, [why]} = install(c, at(1), ["--new-credential"])
    assert why =~ "changed meanwhile"
    assert stored(c) == Map.put(before, "handed_off_sha256", b)
  end

  test "the handoff between Control's form and the write it sends: Facts refuses it", c do
    {_a, b} = a_to_b(c)
    {:ok, form} = AtlasAgent.change_form(c.client, @machine)
    hand_off(b)
    before = stored(c)

    # What the pending rotation would send: new digests only, A kept as the previous one.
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
