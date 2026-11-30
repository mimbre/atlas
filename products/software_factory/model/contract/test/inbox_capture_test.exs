defmodule Model.InboxCaptureTest do
  @moduledoc """
  The real Facts capture and Control membership predicates over an isolated in-memory
  Rela and the compiled model. No Console session is started. A Bus sender performs the
  ordinary writes; the read endpoint only inspects the resulting stored occurrences.
  """
  use ExUnit.Case, async: false

  alias AtlasBus.Envelope
  alias AtlasFacts.FakeRela
  alias AtlasFlow.{Engine, ManualClock}

  @moduletag :tmp_dir
  @model Model.AtlasEyra

  setup %{tmp_dir: dir} do
    old =
      for {app, key} <- [
            {:atlas_bus, :store},
            {:atlas_bus, :environment},
            {:atlas_facts, :inbox_membership}
          ],
          do: {app, key, Application.fetch_env(app, key)}

    Application.put_env(:atlas_bus, :environment, "test")
    Application.put_env(:atlas_bus, :store, "inbox-capture-#{System.unique_integer([:positive])}")
    Application.put_env(:atlas_facts, :inbox_membership, AtlasControl.InboxMembership)

    on_exit(fn ->
      for {app, key, value} <- old do
        case value do
          {:ok, value} -> Application.put_env(app, key, value)
          :error -> Application.delete_env(app, key)
        end
      end
    end)

    {:ok, _} = Application.ensure_all_started(:atlas_bus)
    rela = FakeRela.start(@model)
    for person <- ~w(ada bea), do: {:ok, _} = FakeRela.create(rela, "people", person, %{}, %{})

    facts =
      start_supervised!({AtlasFacts.Server, rela: {FakeRela, rela}, data_dir: dir, model: @model})

    send(facts, :inbox_baseline)
    :sys.get_state(facts)
    :ok = AtlasBus.attach("control/session-inbox-capture-#{System.unique_integer([:positive])}")
    :ok = AtlasBus.listen("_inbox")

    clock = start_supervised!({ManualClock, ~U[2026-11-18 09:00:00Z]})

    engine =
      start_supervised!(
        {Engine,
         every: 3_600_000,
         clock: {ManualClock, clock},
         model: @model,
         environment: :test,
         actors: %{"decider" => "someone"}}
      )

    %{facts: facts, engine: engine, rela: rela, dir: dir}
  end

  defp request(class, kind, content) do
    envelope = Envelope.new(class, kind)
    :ok = AtlasBus.send(envelope, content)
    id = envelope.id
    assert_receive {:atlas_bus, %Envelope{id: ^id} = reply, answer}, 5_000
    {reply.class, answer}
  end

  defp put(kind, content) do
    assert {"stored", _} = request("fact", kind, content)
  end

  defp open_entries(person) do
    assert {"answer", %{"entries" => entries}} = request("read", "_inbox", %{"by" => person})

    for %{"scope" => "open", "subject_kind" => "issue"} = entry <- entries,
        into: %{},
        do: {entry["subject_key"], entry}
  end

  defp await_open(expected) do
    entries = open_entries("ada")

    if Enum.sort(Map.keys(entries)) == Enum.sort(expected) do
      entries
    else
      assert_receive {:atlas_bus, %Envelope{class: "stored", kind: "_inbox"}, _}, 5_000
      await_open(expected)
    end
  end

  test "a waiting sibling unblocks and a later re-entry creates a fresh shared occurrence", c do
    put("use_case", %{
      "op" => "create",
      "key" => "UC-Atlas-01",
      "by" => "ada",
      "values" => %{"title" => "Use case"},
      "links" => %{"produced_by" => ["ada"]}
    })

    for {key, order} <- [{"IS-Atlas-01", 2}, {"IS-Atlas-02", 1}] do
      put("issue", %{
        "op" => "create",
        "key" => key,
        "by" => "ada",
        "values" => %{"title" => key, "order" => order},
        "links" => %{"in_use_case" => ["UC-Atlas-01"], "produced_by" => ["ada"]}
      })
    end

    Engine.round(c.engine)
    first = await_open(["IS-Atlas-02"])["IS-Atlas-02"]
    assert first["origin"] == "transition"
    assert open_entries("bea")["IS-Atlas-02"]["key"] == first["key"]

    assert {"stored", _} =
             request("fact", "_inbox", %{
               "op" => "mark",
               "by" => "ada",
               "kind" => "issue",
               "key" => "IS-Atlas-02",
               "occurrences" => [first["key"]]
             })

    assert open_entries("ada")["IS-Atlas-02"]["read"]
    refute open_entries("bea")["IS-Atlas-02"]["read"]

    put("issue", %{
      "op" => "change",
      "key" => "IS-Atlas-01",
      "by" => "ada",
      "values" => %{"order" => 0}
    })

    unblocked = await_open(["IS-Atlas-01"])["IS-Atlas-01"]
    assert unblocked["origin"] == "transition"

    put("issue", %{
      "op" => "change",
      "key" => "IS-Atlas-01",
      "by" => "ada",
      "values" => %{"order" => 2}
    })

    reopened = await_open(["IS-Atlas-02"])["IS-Atlas-02"]
    refute reopened["key"] == first["key"]
    refute reopened["read"]
    assert open_entries("bea")["IS-Atlas-02"]["key"] == reopened["key"]
    :sys.get_state(c.facts)

    stop_supervised!(Engine)
    stop_supervised!(AtlasFacts.Server)

    facts =
      start_supervised!(
        {AtlasFacts.Server, rela: {FakeRela, c.rela}, data_dir: c.dir, model: @model}
      )

    send(facts, :inbox_baseline)
    :sys.get_state(facts)
    assert open_entries("ada")["IS-Atlas-02"]["key"] == reopened["key"]
  end
end
