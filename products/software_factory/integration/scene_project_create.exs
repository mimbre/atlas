# From products/software_factory/: MIX_ENV=test mix run integration/scene_project_create.exs
ExUnit.start(seed: 0)

root = Path.expand("../../..", __DIR__)

for file <- ~w(transport/lib/atlas_control_transport.ex agent/lib/atlas_agent/protocol.ex
               agent/lib/atlas_agent/client.ex agent/lib/atlas_agent.ex),
    do: Code.require_file(file, Path.join(root, "platform/clients"))

defmodule SceneProjectCreateTest do
  use ExUnit.Case, async: false
  alias AtlasFacts.FakeRela
  @moduletag :tmp_dir
  @moduletag capture_log: true

  test "AtlasAgent and Control create under a project while old scenes remain readable and editable",
       %{tmp_dir: dir} do
    Application.put_env(:atlas_bus, :store, "scene-project-#{System.unique_integer([:positive])}")
    Application.put_env(:atlas_control, :tui_user, "ada")
    Application.put_env(:atlas_control, :settle_ms, 0)
    rela = FakeRela.start(Model.AtlasEyra)
    {:ok, []} = FakeRela.create(rela, "people", "ada", %{"name" => "Ada"}, %{})
    {:ok, []} = FakeRela.create(rela, "products", "PD-01", %{"name" => "Product"}, %{})

    {:ok, []} =
      FakeRela.create(
        rela,
        "projects",
        "PJ-01",
        %{"name" => "Project", "maturity" => "explore"},
        %{}
      )

    {:ok, []} = FakeRela.create(rela, "scenes", "SC-90", %{"title" => "Old"}, %{})

    start_supervised!(
      {AtlasFacts.Server, rela: {FakeRela, rela}, data_dir: dir, model: Model.AtlasEyra}
    )

    start_supervised!(
      {AtlasControl.Gateway,
       port: 0,
       name: :scene_project_gateway,
       model: Model.AtlasEyra,
       actors: %{"decider" => "ada"}}
    )

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(AtlasControl.Sessions),
          do: DynamicSupervisor.terminate_child(AtlasControl.Sessions, pid)
    end)

    settings = %{
      "control" => %{
        "host" => "127.0.0.1",
        "port" => AtlasControl.Gateway.port(:scene_project_gateway)
      }
    }

    {:ok, client} = AtlasAgent.Client.connect("test", settings, "tui")
    on_exit(fn -> AtlasAgent.Client.close(client) end)

    # The CLI delegates put to AtlasAgent, including the --in parent route.
    assert {:ok, cli_scene} = AtlasAgent.put(client, "scene", %{"title" => "CLI"}, "PJ-01")
    assert {:ok, page} = AtlasAgent.Client.open(client, "/k/scene/new")
    [form] = AtlasAgent.Client.blocks(page, "form")

    assert {:stored, created} =
             AtlasAgent.Client.submit(client, form["submit_to"], %{
               "title" => "Control",
               "in_project" => "PJ-01"
             })

    control_scene = AtlasAgent.Client.key_of(created["path"])

    for key <- [cli_scene, control_scene] do
      {:ok, fact} = FakeRela.get(rela, "scenes", key)
      assert fact.links["in_project"] == ["PJ-01"]
      assert fact.links["produced_by"] == ["ada"]
    end

    assert {:ok, %{"fact" => %{"links" => links}}} =
             AtlasAgent.Client.facts(client, "scene", "SC-90")

    assert links["in_project"] in [nil, []]

    assert {:ok, repository} =
             AtlasAgent.put(client, "repository", %{"name" => "Source"}, "PD-01")

    assert {:refused, reasons} =
             AtlasAgent.put(client, "release", %{"trigger" => "manual"}, repository)

    assert Enum.any?(reasons, &String.contains?(&1, "version"))

    assert {:ok, release} =
             AtlasAgent.put(
               client,
               "release",
               %{"version" => "1.2.3", "trigger" => "manual"},
               repository
             )

    assert {:ok, repo_fact} = FakeRela.get(rela, "repositories", repository)
    assert repo_fact.links["repository_of"] == ["PD-01"]
    assert {:ok, release_fact} = FakeRela.get(rela, "releases", release)
    assert release_fact.links["release_of"] == [repository]
    assert release_fact.properties["version"] == "1.2.3"
    assert release_fact.properties["trigger"] == "manual"

    :ok = AtlasBus.attach("control/relation-test-#{System.unique_integer([:positive])}")

    for {kind, key, values, relation} <- [
          {"repository", "REPO-missing", %{"name" => "Missing"}, "repository_of"},
          {"release", "REL-missing", %{"version" => "2.0", "trigger" => "manual"}, "release_of"}
        ] do
      envelope = AtlasBus.Envelope.new("fact", kind)

      :ok =
        AtlasBus.send(envelope, %{
          "op" => "create",
          "key" => key,
          "values" => values,
          "links" => %{},
          "by" => "ada"
        })

      id = envelope.id

      assert_receive {:atlas_bus, %AtlasBus.Envelope{id: ^id, class: "refused"},
                      %{"reasons" => reasons}},
                     2_000

      assert Enum.any?(reasons, &String.contains?(&1, relation))
    end

    assert {:ok, "SC-90"} = AtlasAgent.set(client, "SC-90", %{"title" => "Still works"})
  end
end
