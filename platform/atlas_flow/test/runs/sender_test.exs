defmodule AtlasFlow.Runs.SenderTest do
  @moduledoc """
  Who sent the work to its holder (`AtlasFlow.Runs.Projection`, a projection's
  `sender_relation`), on the selected two-state sort (`AtlasFlow.Sorts.Handover`: bob packs
  a box, ada checks it): written in the same change as every owner link, as the previous
  holder of a sender kind, else whom the box links through its `sender` relation, else
  nobody; and not at all without a `sender_relation`.
  """
  use ExUnit.Case, async: false
  @moduletag :capture_log

  alias AtlasFlow.{Engine, FakeFacts, Talk}

  defmodule Sending do
    use AtlasFlow.TestModel,
      subflows: [AtlasFlow.Sorts.Handover],
      selection: %{
        "sort" => %{
          "subject" => "box",
          "projection" => %{
            "field" => "todo",
            "owner_relation" => "owned_by",
            "sender_relation" => "sent_by",
            "sender" => "packed_for"
          },
          "admission" => %{},
          "imports" => []
        }
      },
      relations:
        AtlasFlow.Depot.relations()
        |> Map.put("sent_by", %{"from" => ["box"], "to" => ["clerk"], "max_outgoing" => 1})
        |> Map.put("packed_for", %{"from" => ["box"], "to" => ["clerk", "crate"]})
  end

  defmodule Silent do
    use AtlasFlow.TestModel,
      subflows: [AtlasFlow.Sorts.Handover],
      selection: %{
        "sort" => %{
          "subject" => "box",
          "projection" => %{"field" => "todo", "owner_relation" => "owned_by"},
          "admission" => %{},
          "imports" => []
        }
      },
      relations:
        AtlasFlow.Depot.relations()
        |> Map.put("sent_by", %{"from" => ["box"], "to" => ["clerk"], "max_outgoing" => 1})
  end

  setup do
    Application.put_env(:atlas_bus, :store, "sender-#{System.unique_integer([:positive])}")
    start_supervised!(FakeFacts)
    for key <- ["ada", "bob", "cy"], do: FakeFacts.put("clerk", %{"key" => key})
    :ok = AtlasBus.attach("tester-#{System.unique_integer([:positive])}")
    :ok
  end

  defp engine(model), do: start_supervised!({Engine, every: 3_600_000, model: model}, id: Engine)

  defp moves(key),
    do: for(%{"key" => ^key, "links" => %{"owned_by" => _} = l} <- FakeFacts.sent(), do: l)

  defp box(key, links, values \\ %{}) do
    FakeFacts.put("box", %{
      "key" => key,
      "values" => values,
      "links" => links,
      "origins" => %{"owned_by" => %{"by" => "flow"}}
    })
  end

  test "the previous holder sends it on, in the same change as the owner; at first, nobody" do
    box("B-1", %{})
    server = engine(Sending)
    Engine.round(server)
    assert moves("B-1") == [%{"owned_by" => ["bob"], "sent_by" => []}]

    {:stored, _} =
      Talk.put("box", %{"op" => "change", "key" => "B-1", "values" => %{"stage" => "check"}})

    :sys.get_state(server)

    assert List.last(moves("B-1")) == %{"owned_by" => ["ada"], "sent_by" => ["bob"]}
  end

  test "a previous holder of no sender kind gives way to whom the subject's sender relation names" do
    FakeFacts.put("crate", %{"key" => "C-1"})
    box("B-1", %{"owned_by" => ["C-1"], "packed_for" => ["C-1", "cy"]})
    Engine.round(engine(Sending))
    assert moves("B-1") == [%{"owned_by" => ["bob"], "sent_by" => ["cy"]}]
  end

  test "neither a holder nor the subject of a sender kind, or only the new holder: nobody" do
    box("B-1", %{"owned_by" => ["gone"], "packed_for" => ["bob"]})
    Engine.round(engine(Sending))
    assert moves("B-1") == [%{"owned_by" => ["bob"], "sent_by" => []}]
  end

  test "Facts does not say whether a candidate is a sender: nothing is written" do
    GenServer.call(FakeFacts, {:busy, "clerk", "cy"})
    box("B-1", %{"owned_by" => ["cy"]})
    Engine.round(engine(Sending))
    assert moves("B-1") == []
  end

  test "without a sender_relation no sender is written" do
    box("B-1", %{"owned_by" => ["cy"]})
    Engine.round(engine(Silent))
    assert moves("B-1") == [%{"owned_by" => ["bob"]}]
  end
end
