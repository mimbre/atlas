defmodule AtlasFacts.InboxTest do
  use ExUnit.Case, async: false
  alias AtlasBus.Envelope
  alias AtlasFacts.{GuidanceStore, Inbox, Rela}
  @moduletag :tmp_dir

  defmodule Model do
    use AtlasFacts.TestModel,
      description: %{
        "entities" => %{
          "inbox_occurrence" => %{"plural" => "inbox_occurrences", "properties" => %{}},
          "inbox_receipt" => %{"plural" => "inbox_receipts", "properties" => %{}},
          "widget" => %{
            "plural" => "widgets",
            "id_type" => "manual",
            "properties" => %{"title" => %{"type" => "string", "required" => true}}
          }
        },
        "relations" => %{}
      }
  end

  defmodule Membership do
    def catalog(_model), do: :widgets

    def snapshot(:widgets, reader) do
      if watcher = Process.whereis(AtlasFacts.InboxTest.Snapshots), do: send(watcher, :snapshot)

      with {:ok, [%{"facts" => facts}]} <- reader.([{"widget", %{}}]) do
        {:ok, for(%{"key" => key} <- facts, do: {"open", "widget", key, nil})}
      end
    end
  end

  setup %{tmp_dir: dir} do
    Application.put_env(:atlas_bus, :store, "inbox-#{System.unique_integer([:positive])}")
    path = Path.join(dir, "facts.json")
    {:ok, store} = GuidanceStore.start(path, Model.rela_schema())
    %{rela: {GuidanceStore, store}, store: store, path: path, dir: dir}
  end

  test "shared open and individual membership are fenced on re-entry and survive restart", c do
    members = [
      {"open", "widget", "I-1", nil},
      {"assigned", "widget", "I-1", "alice"},
      {"supervised", "widget", "I-2", "bob"}
    ]

    assert {:ok, :changed} = Inbox.reconcile(c.rela, members, "baseline")
    assert {:ok, alice} = Inbox.active(c.rela, "alice")
    assert {:ok, bob} = Inbox.active(c.rela, "bob")
    open = Enum.find(alice, &(&1["scope"] == "open"))
    assigned = Enum.find(alice, &(&1["scope"] == "assigned"))
    assert Enum.find(bob, &(&1["scope"] == "open"))["key"] == open["key"]
    assert open["origin"] == "baseline"
    refute open["read"]
    assert {:error, :forbidden} = Inbox.mark(c.rela, "bob", assigned["key"])
    assert {:ok, first} = Inbox.mark(c.rela, "alice", open["key"])
    assert {:ok, ^first} = Inbox.mark(c.rela, "alice", open["key"])
    assert {:ok, alice} = Inbox.active(c.rela, "alice")
    assert Enum.find(alice, &(&1["key"] == open["key"]))["read"]
    assert {:ok, bob} = Inbox.active(c.rela, "bob")
    refute Enum.find(bob, &(&1["key"] == open["key"]))["read"]
    assert {:ok, :unchanged} = Inbox.reconcile(c.rela, members, "transition")
    assert {:ok, alice} = Inbox.active(c.rela, "alice")
    assert Enum.find(alice, &(&1["scope"] == "open"))["key"] == open["key"]

    assert {:ok, :changed} = Inbox.reconcile(c.rela, tl(members), "transition")
    assert {:ok, ^first} = Inbox.mark(c.rela, "alice", open["key"])
    assert {:error, :stale_occurrence} = Inbox.mark(c.rela, "bob", open["key"])
    assert {:ok, :changed} = Inbox.reconcile(c.rela, members, "transition")
    assert {:ok, alice} = Inbox.active(c.rela, "alice")
    replacement = Enum.find(alice, &(&1["scope"] == "open"))
    refute replacement["key"] == open["key"]
    assert replacement["origin"] == "transition"
    refute replacement["read"]

    Agent.stop(c.store)
    {:ok, store} = GuidanceStore.start(c.path, Model.rela_schema())
    fresh = {GuidanceStore, store}
    assert {:ok, restored} = Inbox.active(fresh, "alice")
    assert Enum.find(restored, &(&1["scope"] == "open")) == replacement
    assert {:ok, ^first} = Inbox.mark(fresh, "alice", open["key"])
    Agent.stop(store)
  end

  test "invalid snapshot leaves stored membership untouched", c do
    assert {:ok, :changed} = Inbox.reconcile(c.rela, [{"open", "widget", "I-1", nil}], "baseline")
    assert {:ok, before} = Inbox.active(c.rela, "alice")

    assert {:error, :invalid_snapshot} =
             Inbox.reconcile(c.rela, [{"open", "widget", "I-2", "alice"}], "transition")

    assert {:ok, ^before} = Inbox.active(c.rela, "alice")
    assert {:ok, facts} = Rela.list(c.rela, "inbox_occurrences")
    assert length(facts) == 1
  end

  test "generic fact, direct read and page routes cannot access private kinds", c do
    start_supervised!({AtlasFacts.Server, rela: c.rela, data_dir: c.dir, model: Model})
    :ok = AtlasBus.attach("control/session-inbox-test")

    for kind <- ["inbox_occurrence", "inbox_receipt"] do
      assert {"refused", %{"code" => "forbidden"}} =
               request("fact", kind, %{"op" => "create", "key" => "forged", "values" => %{}})

      assert {"answer", %{"code" => "forbidden"}} = request("read", kind, %{})

      assert {"answer", %{"answers" => [%{"code" => "forbidden"}]}} =
               request("read", "_page", %{"reads" => [[kind, %{}]]})
    end
  end

  test "inbox Bus operations require Control and fence marks to the viewer's current subject",
       c do
    members = [
      {"open", "widget", "I-1", nil},
      {"assigned", "widget", "I-1", "alice"},
      {"supervised", "widget", "I-2", "bob"}
    ]

    assert {:ok, :changed} = Inbox.reconcile(c.rela, members, "baseline")
    server = start_supervised!({AtlasFacts.Server, rela: c.rela, data_dir: c.dir, model: Model})
    :ok = AtlasBus.attach("control/session-inbox-bus")

    assert {"answer", %{"entries" => alice}} = request("read", "_inbox", %{"by" => "alice"})
    open = Enum.find(alice, &(&1["scope"] == "open"))
    assigned = Enum.find(alice, &(&1["scope"] == "assigned"))
    assert {"answer", %{"entries" => bob}} = request("read", "_inbox", %{"by" => "bob"})
    supervised = Enum.find(bob, &(&1["scope"] == "supervised"))
    assert Enum.find(bob, &(&1["scope"] == "open"))["key"] == open["key"]

    mark = %{
      "op" => "mark",
      "by" => "alice",
      "kind" => "widget",
      "key" => "I-1",
      "occurrences" => [open["key"], assigned["key"]]
    }

    assert {"answer", %{"error" => ":forbidden"}} =
             as("runtime@machine", "read", %{"by" => "alice"})

    assert {"refused", %{"error" => ":forbidden"}} = as("runtime@machine", "fact", mark)

    assert {"refused", %{"error" => ":forbidden"}} =
             request("fact", "_inbox", %{mark | "occurrences" => [supervised["key"]]})

    assert {"refused", %{"error" => ":forbidden"}} =
             request("fact", "_inbox", %{mark | "key" => "I-2", "occurrences" => [open["key"]]})

    assert {"stored", _} = request("fact", "_inbox", mark)
    assert {"stored", _} = request("fact", "_inbox", mark)
    assert {:ok, receipts} = Rela.list(c.rela, "inbox_receipts")
    assert length(receipts) == 2
    assert {"answer", %{"entries" => alice}} = request("read", "_inbox", %{"by" => "alice"})
    assert Enum.find(alice, &(&1["key"] == open["key"]))["read"]
    assert Enum.find(alice, &(&1["key"] == assigned["key"]))["read"]
    assert {"answer", %{"entries" => bob}} = request("read", "_inbox", %{"by" => "bob"})
    refute Enum.find(bob, &(&1["key"] == open["key"]))["read"]

    assert {:ok, :changed} = Inbox.reconcile(c.rela, tl(members), "transition")
    assert {:ok, :changed} = Inbox.reconcile(c.rela, members, "transition")
    assert :ok = AtlasFacts.Server.reload(server)
    assert {"answer", %{"entries" => alice}} = request("read", "_inbox", %{"by" => "alice"})
    replacement = Enum.find(alice, &(&1["scope"] == "open"))
    refute replacement["key"] == open["key"]
    assert {"stored", _} = request("fact", "_inbox", mark)

    assert {"stored", _} =
             request("fact", "_inbox", %{mark | "by" => "bob", "occurrences" => [open["key"]]})

    assert {"answer", %{"entries" => alice}} = request("read", "_inbox", %{"by" => "alice"})
    refute Enum.find(alice, &(&1["key"] == replacement["key"]))["read"]
  end

  test "a stale captured occurrence does not prevent a valid mark or mark a re-entry", c do
    open = {"open", "widget", "W-1", nil}
    assigned = {"assigned", "widget", "W-1", "alice"}
    other = {"supervised", "widget", "W-1", "bob"}
    unrelated = {"open", "widget", "W-2", nil}

    assert {:ok, :changed} =
             Inbox.reconcile(c.rela, [open, assigned, other, unrelated], "baseline")

    assert {:ok, alice} = Inbox.active(c.rela, "alice")
    assert {:ok, bob} = Inbox.active(c.rela, "bob")
    old = Enum.find(alice, &(&1["subject_key"] == "W-1" and &1["scope"] == "open"))["key"]
    wrong_subject = Enum.find(alice, &(&1["subject_key"] == "W-2"))["key"]
    valid = Enum.find(alice, &(&1["scope"] == "assigned"))["key"]
    forbidden = Enum.find(bob, &(&1["scope"] == "supervised"))["key"]

    assert {:ok, :changed} = Inbox.reconcile(c.rela, [assigned], "transition")
    assert {:ok, :changed} = Inbox.reconcile(c.rela, [open, assigned], "transition")
    server = start_supervised!({AtlasFacts.Server, rela: c.rela, data_dir: c.dir, model: Model})
    :ok = AtlasBus.attach("control/session-mixed-inbox")
    assert :ok = AtlasFacts.Server.reload(server)
    assert {"answer", %{"entries" => entries}} = request("read", "_inbox", %{"by" => "alice"})
    new = Enum.find(entries, &(&1["scope"] == "open"))["key"]
    refute new == old

    mark = %{
      "op" => "mark",
      "by" => "alice",
      "kind" => "widget",
      "key" => "W-1",
      "occurrences" => [valid, forbidden]
    }

    assert {"refused", %{"error" => ":forbidden"}} = request("fact", "_inbox", mark)

    assert {"refused", %{"error" => ":forbidden"}} =
             request("fact", "_inbox", %{mark | "occurrences" => [valid, wrong_subject]})

    assert {"refused", %{"error" => ":not_found"}} =
             request("fact", "_inbox", %{mark | "occurrences" => [valid, "IO-unknown"]})

    assert {"answer", %{"entries" => entries}} = request("read", "_inbox", %{"by" => "alice"})
    refute Enum.find(entries, &(&1["key"] == valid))["read"]
    assert {"stored", _} = request("fact", "_inbox", %{mark | "occurrences" => [old, valid]})
    assert {"stored", _} = request("fact", "_inbox", %{mark | "occurrences" => [old]})
    assert {"answer", %{"entries" => entries}} = request("read", "_inbox", %{"by" => "alice"})
    assert Enum.find(entries, &(&1["key"] == valid))["read"]
    refute Enum.find(entries, &(&1["key"] == new))["read"]
    assert {:ok, receipts} = Rela.list(c.rela, "inbox_receipts")
    assert Enum.map(receipts, & &1.properties["occurrence"]) == [valid]
  end

  test "mark acknowledgement and listener invalidations contain no viewer identity", c do
    assert {:ok, :changed} =
             Inbox.reconcile(c.rela, [{"open", "widget", "W-private", nil}], "baseline")

    start_supervised!({AtlasFacts.Server, rela: c.rela, data_dir: c.dir, model: Model})
    :ok = AtlasBus.attach("control/session-marking")
    assert {:ok, [entry]} = Inbox.active(c.rela, "alice")
    parent = self()

    listeners =
      for endpoint <- ["runtime@listener", "control/session-listener"] do
        Task.async(fn ->
          :ok = AtlasBus.attach(endpoint)
          :ok = AtlasBus.listen("_inbox")
          send(parent, {:listening, endpoint})
          assert_receive {:atlas_bus, %Envelope{class: "stored", kind: "_inbox"} = hint, body}
          {hint, body}
        end)
      end

    assert_receive {:listening, "runtime@listener"}
    assert_receive {:listening, "control/session-listener"}

    mark = %{
      "op" => "mark",
      "by" => "alice",
      "kind" => "widget",
      "key" => "W-private",
      "occurrences" => [entry["key"]]
    }

    envelope = Envelope.new("fact", "_inbox")
    :ok = AtlasBus.send(envelope, mark)
    id = envelope.id

    assert_receive {:atlas_bus, %Envelope{class: "stored", id: ^id},
                    %{"op" => "invalidate"} = ack}

    assert ack == %{"op" => "invalidate"}

    for listener <- listeners do
      assert {%Envelope{class: "stored", id: ^id}, %{"op" => "invalidate"} = hint} =
               Task.await(listener)

      assert hint == %{"op" => "invalidate"}
    end

    assert {"answer", %{"entries" => [marked]}} = request("read", "_inbox", %{"by" => "alice"})
    assert marked["read"]
    assert {"answer", %{"entries" => [other]}} = request("read", "_inbox", %{"by" => "bob"})
    refute other["read"]
  end

  test "Facts captures membership once after a burst of fact writes, without an inbox client",
       c do
    previous = Application.fetch_env(:atlas_facts, :inbox_membership)
    Application.put_env(:atlas_facts, :inbox_membership, Membership)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:atlas_facts, :inbox_membership, value)
        :error -> Application.delete_env(:atlas_facts, :inbox_membership)
      end
    end)

    Process.register(self(), AtlasFacts.InboxTest.Snapshots)
    start_supervised!({AtlasFacts.Server, rela: c.rela, data_dir: c.dir, model: Model})
    :ok = AtlasBus.attach("producer-inbox-test")
    # The baseline, as Facts starts.
    assert_receive :snapshot, 1_000

    for key <- ~w(W-1 W-2 W-3) do
      assert {"stored", _} =
               request("fact", "widget", %{
                 "op" => "create",
                 "key" => key,
                 "values" => %{"title" => "A widget"}
               })
    end

    # One snapshot for the three writes, after them.
    assert_receive :snapshot, 3_000
    refute_receive :snapshot, 1_500
    assert {:ok, occurrences} = Rela.list(c.rela, "inbox_occurrences")

    assert occurrences |> Enum.map(& &1.properties["subject_key"]) |> Enum.sort() ==
             ~w(W-1 W-2 W-3)

    for occurrence <- occurrences do
      assert occurrence.properties["scope"] == "open"
      assert occurrence.properties["subject_kind"] == "widget"
      assert occurrence.properties["origin"] == "transition"
      assert occurrence.properties["active"]
    end
  end

  defp as(endpoint, class, content) do
    Task.async(fn ->
      :ok = AtlasBus.attach(endpoint)

      try do
        request(class, "_inbox", content)
      after
        Registry.unregister(AtlasBus.Endpoints, endpoint)
      end
    end)
    |> Task.await()
  end

  defp request(class, kind, content) do
    envelope = Envelope.new(class, kind)
    :ok = AtlasBus.send(envelope, content)
    assert_receive {:atlas_bus, %Envelope{id: id} = reply, body} when id == envelope.id, 2_000
    {reply.class, body}
  end
end
