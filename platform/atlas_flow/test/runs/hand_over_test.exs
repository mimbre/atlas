defmodule AtlasFlow.Runs.HandOverTest do
  @moduledoc """
  A checked hand-over (work acquisition decision 2026-11-17, decision 4) clears the run's
  supervisor and keeps whom it is handed to, and who handed it over, on the run until
  someone picks it up or the run leaves the span; Flow writes nothing else for it (the
  projection moves the subject's Assignment, `AtlasFlow.SupervisedOwnerTest`). On the
  neutral watch model (`AtlasFlow.TestModel.Watch`) and `FakeFacts`. Asserted on the
  run's fields and the write log, never on wording.
  """
  use ExUnit.Case, async: false

  alias AtlasFlow.{FakeFacts, Talk}
  alias AtlasFlow.Runs.{Run, Store}

  @now ~U[2026-11-17 09:00:00Z]
  @relation "watched_by"

  setup do
    Application.put_env(:atlas_bus, :store, "hand-over-#{System.unique_integer([:positive])}")
    start_supervised!(FakeFacts)
    :ok = AtlasBus.attach("flow")

    for clerk <- ~w(ada bea cid), do: FakeFacts.put("clerk", %{"key" => clerk})
    FakeFacts.put("robot", %{"key" => "rob"})

    loaded = AtlasFlow.Model.load(AtlasFlow.TestModel.Watch, :prod)
    assert loaded.refusal == nil
    %{config: loaded.config, flows: loaded.flows}
  end

  defp key, do: Run.key("watch", "bin", "B-1", 1)
  defp reconcile(c), do: Store.reconcile(c.config, c.flows, @now)

  defp run(c) do
    {:ok, run} = Store.decode(c.config, FakeFacts.get("cursor", key()))
    run
  end

  defp slip(c, n, operation, actor, extra) do
    r = run(c)

    FakeFacts.put_input(
      Map.merge(
        %{
          "key" => "S-#{n}",
          "run" => r["key"],
          "entry" => r["entry"],
          "generation" => r["generation"],
          "status" => "applied",
          "actor" => actor,
          "operation" => operation,
          "roles" => [],
          "changed_fields" => %{},
          "links" => %{},
          "position" => n,
          "prepared_at" => "2026-11-17T08:59:00Z"
        },
        extra
      )
    )
  end

  defp status(input_key) do
    %{"inputs" => inputs} = Talk.read("slip", %{"run" => key()})
    Enum.find(inputs, &(&1["key"] == input_key))["status"]
  end

  # A bin's run in `packing` (span pack), supervised by `who`.
  defp supervised(c, who \\ "ada") do
    FakeFacts.put("bin", %{"key" => "B-1", "values" => %{"phase" => "first", "step" => "pack"}})
    assert {:ok, [_]} = reconcile(c)
    slip(c, 10, "pickup", who, %{})
    assert {:ok, _} = reconcile(c)
    assert run(c)["supervised_by"] == who
    run(c)
  end

  defp hand_over(c, n, from, to), do: slip(c, n, "hand_over", from, %{"hand_to" => to})

  defp step(c, step) do
    bin = FakeFacts.get("bin", "B-1")
    FakeFacts.put("bin", put_in(bin, ["values", "step"], step))
    assert {:ok, _} = reconcile(c)
  end

  # Every write Flow sent that is neither its run's own nor an input's consumption.
  defp other_writes,
    do: Enum.reject(FakeFacts.sent(), &(&1["key"] == key() or &1["op"] == "consume"))

  test "a hand-over clears the supervisor and keeps the holder and who handed it over", c do
    supervised(c)
    before = other_writes()
    hand_over(c, 11, "ada", "bea")
    assert {:ok, _} = reconcile(c)

    r = run(c)
    refute Map.has_key?(r, "supervised_by")
    assert FakeFacts.get("cursor", key())["links"][@relation] == []

    assert r["pending"]["hand_over"] == %{
             "to" => "bea",
             "from" => "ada",
             "input" => "S-11",
             "position" => 11
           }

    assert %{"supervision" => "hand_over", "input" => "S-11"} = r["last_input"]
    assert r["pending"]["writes"] == []
    assert status("S-11") == "consumed"

    # Flow writes nothing else for it: no fact is made, nothing is linked to the holder.
    assert other_writes() == before
  end

  test "the holder's pickup makes them the supervisor and ends the hand-over", c do
    supervised(c)
    hand_over(c, 11, "ada", "bea")
    assert {:ok, _} = reconcile(c)

    slip(c, 12, "pickup", "bea", %{})
    assert {:ok, _} = reconcile(c)
    r = run(c)
    assert r["supervised_by"] == "bea"
    assert FakeFacts.get("cursor", key())["links"][@relation] == ["bea"]
    refute Map.has_key?(r["pending"], "hand_over")
  end

  test "another clerk's pickup ends the hand-over too", c do
    supervised(c)
    hand_over(c, 11, "ada", "bea")
    assert {:ok, _} = reconcile(c)

    slip(c, 12, "pickup", "cid", %{})
    assert {:ok, _} = reconcile(c)
    assert run(c)["supervised_by"] == "cid"
    refute Map.has_key?(run(c)["pending"], "hand_over")
  end

  test "the hand-over stays while the run moves within its span", c do
    supervised(c)
    hand_over(c, 11, "ada", "bea")
    assert {:ok, _} = reconcile(c)

    step(c, "load")
    assert run(c)["state"] == "loading"
    assert run(c)["pending"]["hand_over"]["to"] == "bea"
  end

  test "the hand-over ends when the run leaves its span", c do
    supervised(c)
    hand_over(c, 11, "ada", "bea")
    assert {:ok, _} = reconcile(c)

    slip(c, 12, "choice", "cid", %{"roles" => ["clerk"], "changed_fields" => %{"choice" => "yes"}})

    assert {:ok, _} = reconcile(c)
    assert run(c)["state"] == "checking"
    refute Map.has_key?(run(c)["pending"], "hand_over")
  end

  test "two hand-overs in a row, with a pickup between: the latest holder is kept", c do
    supervised(c)
    hand_over(c, 11, "ada", "bea")
    assert {:ok, _} = reconcile(c)
    slip(c, 12, "pickup", "bea", %{})
    assert {:ok, _} = reconcile(c)
    hand_over(c, 13, "bea", "cid")
    assert {:ok, _} = reconcile(c)

    assert run(c)["pending"]["hand_over"] == %{
             "to" => "cid",
             "from" => "bea",
             "input" => "S-13",
             "position" => 13
           }
  end

  test "a refused hand-over changes nothing: the supervisor keeps it", c do
    supervised(c)
    hand_over(c, 11, "bea", "cid")
    assert {:ok, _} = reconcile(c)
    r = run(c)
    assert %{"supervision" => "not_supervisor", "refused" => true} = r["last_input"]
    assert r["supervised_by"] == "ada"
    refute Map.has_key?(r["pending"], "hand_over")
  end
end
