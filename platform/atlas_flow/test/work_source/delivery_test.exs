defmodule AtlasFlow.WorkSource.DeliveryTest do
  # Plan m3 A2: Delivery of reports and results, through AtlasFlow.WorkSource. The M1
  # report and result-upload cases (platform/atlas_runtime/test/work_source/fencing_test.exs)
  # ported by structure, plus Flow's own: the expiry fence's Delivery half (acceptance 4),
  # results over Git and retention (7), get_blob's scope (8). FakeFacts, FakeCode behind
  # Bases and a manual clock; asserted on outcome tags, fact values and casts, never on
  # wording. A result travels over Git (IS-Atlas-100): no blob is ever asked for or put.
  use ExUnit.Case, async: false
  @moduletag :capture_log

  alias AtlasFlow.{Bases, Delivery, Dispatch, FakeCode, FakeFacts, WorkSource}
  alias AtlasFlow.FakeFacts.Leasing, as: L
  alias AtlasFlow.Runs.Run
  alias AtlasFlow.WorkSource.{Capability, Translate}

  @mini {"mini", "ada"}
  @laptop {"laptop", "bea"}
  @readme "# hello\n"

  setup do
    dir = Path.join(System.tmp_dir!(), "delivery-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    ctx = L.start(dir)
    for clerk <- ~w(ada bea), do: FakeFacts.put("clerk", %{"key" => clerk})
    ctx
  end

  defp grant(ctx, opts \\ []) do
    key = Keyword.get(opts, :bin, "B-1")
    %{task: task} = L.supervised_task(key, "ada", opts)
    Dispatch.resync()
    {:polled, %{leases: [%{lease_id: lease}]}} = poll(@mini)
    Map.merge(ctx, %{task: task, lease: lease})
  end

  defp poll(client, holdings \\ []) do
    {id, _} = client
    WorkSource.poll(client, L.poll_input(id, holdings))
  end

  defp report(client, lease, revision, report),
    do: WorkSource.report(client, %{lease_id: lease, revision: revision, report: report})

  defp state(atom), do: %{state: atom}

  defp ended(files, opts \\ []), do: L.ended(L.change_set(files, L.base().base_id, opts), opts)

  # A lease accepted, started and ended with these files in its change set.
  defp ended_lease!(ctx, files, opts \\ []) do
    ctx = grant(ctx, opts)
    assert {:recorded, %{missing: []}} = report(@mini, ctx.lease, 1, state(:accepted))
    assert {:recorded, %{missing: []}} = report(@mini, ctx.lease, 2, state(:started))
    assert {:recorded, %{missing: missing}} = report(@mini, ctx.lease, 3, ended(files, opts))
    Map.put(ctx, :missing, missing)
  end

  defp casts do
    receive do
      {:"$gen_cast", {:reconcile, kind, key}} -> [{kind, key} | casts()]
    after
      50 -> []
    end
  end

  describe "reports (fencing_test.exs)" do
    test "another Runtime's report gets lease_lost; the leaseholder's still lands", ctx do
      %{lease: lease, task: task} = grant(ctx)
      assert :lease_lost = report(@laptop, lease, 1, state(:accepted))
      assert {:recorded, %{missing: []}} = report(@mini, lease, 1, state(:accepted))
      assert :lease_lost = report(@laptop, lease, 2, state(:started))
      assert L.values(task)["lease_id"] == lease
    end

    test "reports are idempotent by (lease, revision); any other revision is a conflict", ctx do
      %{lease: lease} = grant(ctx)
      assert {:recorded, _} = report(@mini, lease, 1, state(:accepted))
      assert {:recorded, _} = report(@mini, lease, 1, state(:accepted))
      assert {:rejected, :conflict} = report(@mini, lease, 1, state(:started))
      assert {:rejected, :conflict} = report(@mini, lease, 3, state(:started))
      assert {:recorded, _} = report(@mini, lease, 2, state(:started))
    end

    test "the order is accepted | refused, then started, then ended; or accepted then ended",
         ctx do
      %{lease: lease} = grant(ctx)
      assert {:rejected, :conflict} = report(@mini, lease, 1, state(:started))
      assert {:rejected, :conflict} = report(@mini, lease, 1, ended([]))
      assert {:recorded, _} = report(@mini, lease, 1, state(:accepted))
      assert {:rejected, :conflict} = report(@mini, lease, 2, state(:accepted))
      assert {:recorded, _} = report(@mini, lease, 2, ended([]))
      assert {:rejected, :conflict} = report(@mini, lease, 3, state(:started))
    end

    test "a lease id that names no lease is lease_lost; a malformed input is invalid" do
      assert :lease_lost = report(@mini, "TK-B-1-1~1~AAAAAAAAAAAAAAAAAAAAAA", 1, state(:accepted))
      assert :lease_lost = report(@mini, "flow-test-lease-1", 1, state(:accepted))
      assert {:rejected, :invalid} = report(@mini, "x", 1, %{state: :maybe})
    end
  end

  describe "the expiry fence, Delivery's half (acceptance 4)" do
    test "expired by the sweep: reports are lease_lost, get_blob not_found", ctx do
      ctx = grant(ctx)
      assert {:recorded, _} = report(@mini, ctx.lease, 1, state(:accepted))
      assert {:recorded, _} = report(@mini, ctx.lease, 2, state(:started))
      L.advance(ctx, 900)
      Dispatch.sweep()
      assert L.values(ctx.task)["lease_state"] == "expired"

      assert :lease_lost = report(@mini, ctx.lease, 3, ended([]))

      assert :not_found =
               WorkSource.get_blob(@mini, %{lease_id: ctx.lease, sha256: L.base().manifest})
    end

    test "a Delivery write racing the sweep's expired write is refused, and answered lease_lost",
         ctx do
      %{lease: lease, task: task} = grant(ctx)

      FakeFacts.hook("task", task, "flow/delivery", :before, fn fact ->
        put_in(fact, ["values", "lease_state"], "expired")
      end)

      assert :lease_lost = report(@mini, lease, 1, state(:accepted))
      assert L.values(task)["lease_state"] == "expired"
      assert L.values(task)["lease_revision"] == nil
    end

    test "before the sweep ran, a report on a lease expired in memory is still recorded (≤ one sweep)",
         ctx do
      %{lease: lease, task: task} = grant(ctx)
      assert {:recorded, _} = report(@mini, lease, 1, state(:accepted))
      L.advance(ctx, 900)
      assert {:recorded, _} = report(@mini, lease, 2, state(:started))
      Dispatch.sweep()
      assert L.values(task)["lease_state"] == "expired"
      assert :lease_lost = report(@mini, lease, 3, ended([]))
    end

    test "another Runtime: report lease_lost, get_blob not_found; the holder's own lands", ctx do
      ctx = ended_lease!(ctx, [{"a.txt", "a\n"}])
      assert :lease_lost = report(@laptop, ctx.lease, 4, state(:started))

      assert :not_found =
               WorkSource.get_blob(@laptop, %{lease_id: ctx.lease, sha256: L.base().manifest})

      assert {:recorded, %{missing: []}} = report(@mini, ctx.lease, 3, ended([{"a.txt", "a\n"}]))
    end

    test "Delivery never reads a lease's expiry" do
      source = File.read!(Path.join([__DIR__, "..", "..", "lib", "atlas_flow", "delivery.ex"]))
      refute source =~ "expires_at"
    end
  end

  # F10: Dispatch fences the lease and casts it to Delivery, which is stopped before it
  # handles the cast (it is suspended meanwhile): the crash window the repair at init closes.
  defp fenced_unrecorded(ctx) do
    ctx = grant(ctx)
    assert {:recorded, _} = report(@mini, ctx.lease, 1, state(:accepted))
    assert {:recorded, _} = report(@mini, ctx.lease, 2, state(:started))
    :sys.suspend(Delivery)
    L.advance(ctx, 900)
    Dispatch.sweep()
    :ok = stop_supervised(Delivery)

    assert L.values(ctx.task)["lease_state"] == "expired"
    assert %{"state" => "running"} = attempt(ctx.task)
    ctx
  end

  defp start_delivery(ctx) do
    test = self()
    settle = &L.settle(test, &1, &2, &3, &4)
    start_supervised({Delivery, model: L.Model, clock: ctx.clock, engine: test, settle: settle})
  end

  defp attempt(task), do: FakeFacts.get("task_attempt", "TA-#{task}-1")["values"]

  describe "fenced attempts at init (F10)" do
    test "a fenced lease whose notice was lost: its attempt ends lost at the next start, with no ended_at",
         ctx do
      ctx = fenced_unrecorded(ctx)
      assert {:ok, _} = start_delivery(ctx)

      assert %{"state" => "lost", "result_kind" => "expired", "lease_id" => lease} =
               v = attempt(ctx.task)

      assert lease == ctx.lease
      refute Map.has_key?(v, "ended_at")
    end

    test "Facts does not answer the repair's read: Delivery starts and serves; the next start repairs",
         ctx do
      L.supervised_task("B-2", "ada")
      ctx = fenced_unrecorded(ctx)

      :ok = GenServer.call(FakeFacts, {:block_read, "task", %{"plain" => true}})
      assert {:ok, _} = start_delivery(ctx)
      :ok = GenServer.call(FakeFacts, {:allow_read, "task", %{"plain" => true}})

      Dispatch.resync()
      assert {:polled, %{leases: [%{lease_id: other}]}} = poll(@mini, [ctx.lease])
      assert {:recorded, _} = report(@mini, other, 1, state(:accepted))
      assert %{"state" => "running"} = attempt(ctx.task)

      :ok = stop_supervised(Delivery)
      assert {:ok, _} = start_delivery(ctx)
      assert %{"state" => "lost", "result_kind" => "expired"} = attempt(ctx.task)
    end
  end

  describe "results over Git (IS-Atlas-100)" do
    test "an ended is recorded in one write and asks for no blob; a change set is not read",
         ctx do
      ctx = ended_lease!(ctx, [{"a.txt", "a\n"}, {"b.txt", "b\n"}])
      assert ctx.missing == []
      values = L.values(ctx.task)
      assert values["lease_state"] == "done"

      for field <- ~w(result_state result_manifest result_fingerprints),
          do: refute(Map.has_key?(values, field), field)

      assert casts() == [{"bin", "B-1"}]
      assert {:result, "completed", _} = Translate.outcome(FakeFacts.get("task", ctx.task), false)

      # The same ended again is recorded again, and still asks for nothing.
      assert {:recorded, %{missing: []}} =
               report(@mini, ctx.lease, 3, ended([{"a.txt", "a\n"}, {"b.txt", "b\n"}]))
    end

    test "the work source has no put_blob" do
      refute function_exported?(WorkSource, :put_blob, 2)
      refute function_exported?(WorkSource, :put_blob, 3)
    end

    test "only the Runtime holding the live lease creates its own result ref, named by the lease (IS-Atlas-116)",
         ctx do
      %{lease: lease, task: task} = grant_writable(ctx)
      values = L.values(task)
      ref = Translate.input_result_ref(values["input"])
      [_, _, random] = String.split(lease, "~")
      assert ref == "refs/atlas/attempts/#{task}/1-#{random}"
      assert ref == Translate.lease_ref(lease)
      base = values["base_id"]
      write = &Delivery.result_write(&1, &2, &3, nil)

      # Offered: not yet.
      assert write.("mini", base, ref) == nil

      for {revision, report} <- [{1, state(:accepted)}, {2, state(:started)}] do
        assert {:recorded, _} = report(@mini, lease, revision, report)
        assert write.("mini", base, ref) == :create
        # Never another Runtime, another base, another task's result, another ref; nor the
        # legacy ref of its own task, which no lease granted now names.
        assert write.("laptop", base, ref) == nil
        assert write.("mini", L.base("other").base_id, ref) == nil
        assert write.("mini", base, "refs/atlas/attempts/TK-B-9-1/1-" <> random) == nil
        assert write.("mini", base, "refs/atlas/results/" <> task) == nil
        assert write.("mini", base, "refs/atlas/bases/" <> base) == nil
        assert write.("mini", base, "refs/heads/develop") == nil
      end

      # A cancel asked for: it still pushes what it has before it reports ended.
      put_state(task, "cancel_requested")
      assert write.("mini", base, ref) == :create

      # Lost (as Dispatch's fence writes it): no more.
      put_state(task, "lost")
      assert write.("mini", base, ref) == nil
      put_state(task, "started")

      # Ended: its result is settled and recorded, and stays what it was.
      assert {:recorded, _} = report(@mini, lease, 3, ended([]))
      assert L.values(task)["lease_state"] == "done"
      assert L.values(task)["result_ref"] == Translate.settled_ref(lease)
      assert_received {:settled, ^base, ^ref, settled, nil}
      assert settled == Translate.settled_ref(lease)
      assert write.("mini", base, ref) == nil
    end

    test "a lease the sweep expired writes no result", ctx do
      %{lease: lease, task: task} = grant_writable(ctx)
      %{"base_id" => base, "input" => input} = L.values(task)
      ref = Translate.input_result_ref(input)
      assert {:recorded, _} = report(@mini, lease, 1, state(:accepted))
      assert Delivery.result_write("mini", base, ref, nil) == :create
      L.advance(ctx, 900)
      Dispatch.sweep()
      assert L.values(task)["lease_state"] == "expired"
      assert Delivery.result_write("mini", base, ref, nil) == nil
    end

    test "the same Runtime's next lease of the task has a ref no stale process of it names (IS-Atlas-116)",
         ctx do
      %{lease: first, task: task} = grant_writable(ctx)
      %{"base_id" => base, "input" => input} = L.values(task)
      earlier = Translate.input_result_ref(input)
      assert {:recorded, _} = report(@mini, first, 1, state(:accepted))
      assert {:recorded, _} = report(@mini, first, 2, state(:started))

      # Past its deadline, before the sweep wrote it: Facts still holds it live, so it may
      # still write its own ref, as its ended would still be recorded (one sweep at most).
      L.advance(ctx, 900)
      assert Delivery.result_write("mini", base, earlier, nil) == :create

      # Expired, then lost: the task is leased again, to the same Runtime, as attempt 2.
      Dispatch.sweep()
      L.advance(ctx, 120)
      Dispatch.sweep()
      assert L.values(task)["lease_state"] == "lost"
      Dispatch.resync()
      assert {:polled, %{lease_lost: [^first]}} = poll(@mini, [first])
      # Its run counts the silent attempt and starts it once more (`Translate.retried/1`).
      L.retried(Run.key("watch", "bin", "B-1", 1), [1])
      assert {:polled, %{leases: [%{lease_id: second, work: work}]}} = poll(@mini)
      later = Translate.lease_ref(second)
      assert work.input.result_ref == later
      assert Translate.input_result_ref(L.values(task)["input"]) == later
      assert L.values(task)["result_ref"] == nil
      assert {:recorded, _} = report(@mini, second, 1, state(:accepted))

      # A stale process of the same Runtime, with its credential, knows the task, the base
      # and its own lease: none of these is the ref of the lease the Runtime holds now.
      [_, _, random] = String.split(first, "~")

      for stale <- [
            earlier,
            "refs/atlas/attempts/#{task}/2",
            "refs/atlas/attempts/#{task}/2-#{random}",
            "refs/atlas/results/" <> task
          ] do
        assert Delivery.result_write("mini", base, stale, nil) == nil, stale
      end

      assert Delivery.result_write("mini", base, later, nil) == :create

      # Attempt 1's late ended is not recorded; attempt 2's names its own settled ref.
      assert :lease_lost = report(@mini, first, 3, ended([]))
      assert {:recorded, _} = report(@mini, second, 2, ended([]))
      assert L.values(task)["result_ref"] == Translate.settled_ref(second)
    end

    test "a lease granted before leases had refs of their own moves its legacy ref while live, and its ended settles it",
         ctx do
      %{lease: lease, task: task} = grant_writable(ctx)
      legacy = "refs/atlas/results/" <> task
      # As Dispatch wrote attempt 2 before the deploy: its input names the task's one ref.
      legacy!(task, 2)
      %{"base_id" => base} = L.values(task)
      assert Delivery.result_write("mini", base, legacy, nil) == nil
      assert {:recorded, _} = report(@mini, lease, 1, state(:accepted))

      # Live: created or moved, by its Runtime only; never the ref a lease now gets.
      assert Delivery.result_write("mini", base, legacy, nil) == :update
      assert Delivery.result_write("laptop", base, legacy, nil) == nil
      assert Delivery.result_write("mini", base, Translate.lease_ref(lease), nil) == nil
      put_state(task, "lost")
      assert Delivery.result_write("mini", base, legacy, nil) == nil
      put_state(task, "started")

      assert {:recorded, _} = report(@mini, lease, 2, ended([]))
      assert_received {:settled, ^base, ^legacy, settled, nil}
      assert L.values(task)["result_ref"] == settled
      assert settled == Translate.settled_ref(lease)
      assert Delivery.result_write("mini", base, legacy, nil) == nil
    end

    test "a task with no fact, or a ref that names no task, writes nothing" do
      base = L.base().base_id
      assert Delivery.result_write("mini", base, "refs/atlas/results/TK-none", nil) == nil
      assert Delivery.result_write("mini", base, "refs/atlas/results/", nil) == nil
      assert Delivery.result_write(nil, base, "refs/atlas/results/TK-none", nil) == nil

      assert Delivery.result_write(
               "mini",
               base,
               Translate.settled_ref("TK-none~1~#{String.duplicate("a", 22)}"),
               nil
             ) == nil
    end

    # A lease on a writable task (B-1's), whose input names its result ref.
    defp grant_writable(ctx) do
      task = "TK-B-1-1"
      grant(ctx, intent: Translate.result_ref(L.intent(task), task))
    end

    defp put_state(task, lease_state) do
      fact = FakeFacts.get("task", task)
      FakeFacts.put("task", put_in(fact, ["values", "lease_state"], lease_state))
    end

    # The task fact as Dispatch wrote attempt `attempt` before leases had refs of their own.
    defp legacy!(task, attempt) do
      fact = FakeFacts.get("task", task)
      input = JSON.decode!(fact["values"]["input"])
      input = JSON.encode!(Map.put(input, "result_ref", "refs/atlas/results/" <> task))
      values = Map.merge(fact["values"], %{"input" => input, "attempt" => attempt})
      FakeFacts.put("task", Map.put(fact, "values", values))
    end
  end

  describe "lease capabilities (PR #580 review)" do
    # A writable lease granted to a poll that takes capabilities.
    defp grant_capable(ctx) do
      task = "TK-B-1-1"
      L.supervised_task("B-1", "ada", intent: Translate.result_ref(L.intent(task), task))
      Dispatch.resync()
      input = L.poll_input("mini", [], %{"deep_coding" => 1}, capable: true)
      {:polled, %{leases: [lease]}} = WorkSource.poll(@mini, input)
      Map.merge(ctx, %{task: task, lease: lease.lease_id, capability: lease.capability})
    end

    defp with_capability(lease, revision, report, capability),
      do:
        WorkSource.report(@mini, %{
          lease_id: lease,
          revision: revision,
          report: report,
          capability: capability
        })

    test "only the poll's answer names the capability; the task fact keeps its digest", ctx do
      %{lease: lease, task: task, capability: capability} = grant_capable(ctx)
      assert capability == L.capability(lease)
      assert L.values(task)["lease_proof"] == Capability.digest(capability)
      refute inspect(FakeFacts.sent(), limit: :infinity) =~ capability

      # A poll that does not take capabilities is granted leases without one.
      L.supervised_task("B-2", "ada")
      Dispatch.resync()
      assert {:polled, %{leases: [plain]}} = poll(@mini, [lease])
      refute Map.has_key?(plain, :capability)
      assert L.values("TK-B-2-1")["lease_proof"] == nil
    end

    test "the bearer token alone reports, renews and writes nothing of a lease with one", ctx do
      %{lease: lease, task: task, capability: capability} = grant_capable(ctx)
      %{"base_id" => base, "input" => input} = L.values(task)
      ref = Translate.input_result_ref(input)

      for wrong <- [nil, "not-it", L.capability(lease <> "x")] do
        assert :lease_lost = with_capability(lease, 1, state(:accepted), wrong)
      end

      assert {:recorded, _} = with_capability(lease, 1, state(:accepted), capability)

      for wrong <- [nil, "not-it"] do
        assert Delivery.result_write("mini", base, ref, wrong) == nil
        holding = %{lease_id: lease, state: :running, capability: wrong}
        assert {:polled, %{lease_lost: [^lease]}} = poll(@mini, [holding])
      end

      assert Delivery.result_write("mini", base, ref, capability) == :create
      assert {:polled, %{lease_lost: []}} = poll(@mini, [lease])
      assert {:recorded, _} = with_capability(lease, 2, state(:started), capability)
      assert :lease_lost = with_capability(lease, 3, ended([]), nil)
      assert L.values(task)["lease_state"] == "started"
    end

    test "its ended settles the commit it names; one its ref does not hold is refused", ctx do
      %{lease: lease, task: task, capability: capability} = grant_capable(ctx)
      %{"base_id" => base, "input" => input} = L.values(task)
      ref = Translate.input_result_ref(input)
      assert {:recorded, _} = with_capability(lease, 1, state(:accepted), capability)
      assert {:recorded, _} = with_capability(lease, 2, state(:started), capability)
      commit = String.duplicate("c", 40)

      # Code finds the ref without that commit: nothing is recorded.
      stop_supervised!(Delivery)
      mismatch = fn _base, _ref, _settled, _commit -> :mismatch end

      start_supervised!(
        {Delivery, model: L.Model, clock: ctx.clock, engine: self(), settle: mismatch}
      )

      named = Map.put(ended([]), :result_commit, commit)
      assert {:rejected, :invalid} = with_capability(lease, 3, named, capability)
      assert L.values(task)["lease_state"] == "started"

      stop_supervised!(Delivery)
      start_delivery(ctx)
      assert {:recorded, _} = with_capability(lease, 3, named, capability)
      assert_received {:settled, ^base, ^ref, settled, ^commit}
      assert L.values(task)["result_ref"] == settled
      assert settled == Translate.settled_ref(lease)
    end
  end

  describe "completion (acceptance 7)" do
    test "refused: done, cast, the run stuck with the reason", ctx do
      %{lease: lease, task: task} = grant(ctx)
      assert {:recorded, _} = report(@mini, lease, 1, %{state: :refused, reason: :policy_forbids})
      assert %{"lease_state" => "done", "result_kind" => "refused"} = L.values(task)
      assert casts() == [{"bin", "B-1"}]

      assert {:result, "stuck", %{"reason" => "refused: policy_forbids"}} =
               Translate.outcome(FakeFacts.get("task", task), false)

      assert FakeFacts.get("task_attempt", "TA-#{task}-1")["values"]["state"] == "refused"
    end

    test "one task_attempt per lease, with its provenance, never overwritten", ctx do
      FakeFacts.put("robot", %{"key" => "mini"})
      ctx = ended_lease!(ctx, [])
      attempt = FakeFacts.get("task_attempt", "TA-#{ctx.task}-1")

      assert %{
               "state" => "completed",
               "turn_id" => "turn-1",
               "configured_model" => "model-a",
               "lease_id" => lease
             } =
               attempt["values"]

      assert lease == ctx.lease
      assert attempt["links"] == %{"attempt_of" => [ctx.task], "ran_on" => ["mini"]}
      refute Map.has_key?(attempt["values"], "selection_reason")

      writes = Enum.filter(FakeFacts.sent(), &(&1["key"] == "TA-#{ctx.task}-1"))
      assert length(writes) == 2
      assert {:recorded, _} = report(@mini, ctx.lease, 3, ended([]))
      assert length(Enum.filter(FakeFacts.sent(), &(&1["key"] == "TA-#{ctx.task}-1"))) == 2
    end
  end

  describe "retention (acceptance 7)" do
    # A Runtime stop, a crash or machine restart (interrupted, no reason), and a restart
    # during the after-check (completed, its check without an exit status): each is
    # result-less, so the same step runs again under a fresh lease (D-0102).
    for {name, ending, cause} <- [
          {"a Runtime stop", [kind: :interrupted, reason: :runtime_stop], "interrupted"},
          {"a crash or restart", [kind: :interrupted], "interrupted"},
          {"a restart during the after-check",
           [check: %{command: ["bin/check"], timed_out: false, duration_ms: 5, output_tail: ""}],
           "check_interrupted"}
        ] do
      test "#{name}: the work is offered again as a fresh attempt", ctx do
        ctx = grant(ctx)
        assert {:recorded, _} = report(@mini, ctx.lease, 1, state(:accepted))
        change_set = L.change_set([{"a.txt", "a\n"}], L.base().base_id)

        assert {:recorded, %{missing: []}} =
                 report(@mini, ctx.lease, 2, L.ended(change_set, unquote(Macro.escape(ending))))

        assert %{"lease_state" => "done", "lease_end_cause" => unquote(cause)} =
                 L.values(ctx.task)

        assert :retry = Translate.outcome(FakeFacts.get("task", ctx.task), true)
        assert casts() == []

        assert {:polled, %{leases: [%{lease_id: fresh}]}} = poll(@mini, [ctx.lease])
        assert L.values(ctx.task)["attempt"] == 2
        assert fresh != ctx.lease
      end
    end
  end

  describe "get_blob (acceptance 8; fencing_test.exs input blobs)" do
    setup ctx do
      fake = start_supervised!({FakeCode, %{}}, id: :fake)
      FakeCode.put(fake, "example.org/acme/repo", "develop", "rev_1", %{"README.md" => @readme})
      start_supervised!({Bases, client: FakeCode.client(fake), clock: ctx.clock})
      :ok = Bases.request("example.org/acme/repo", "develop", {self(), :base})
      assert_receive :base
      {:ok, base} = Bases.cached("example.org/acme/repo", "develop")
      %{base: base}
    end

    defp fetch(client, lease, sha) do
      case WorkSource.get_blob(client, %{lease_id: lease, sha256: sha}) do
        {:blob, %{content: content, sha256: ^sha}} ->
          {:ok, IO.iodata_to_binary(Enum.to_list(content))}

        :not_found ->
          :not_found
      end
    end

    test "it serves only the current lease's names, to its own Runtime; anything else is not_found",
         ctx do
      %{lease: lease} = grant(ctx, base: ctx.base)
      manifest = ctx.base.manifest

      assert {:ok, bytes} = fetch(@mini, lease, manifest)
      assert L.sha256(bytes) == manifest
      assert {:ok, @readme} = fetch(@mini, lease, L.sha256(@readme))

      assert :not_found = fetch(@mini, lease, L.sha256("other"))
      assert :not_found = fetch(@laptop, lease, manifest)
      assert :not_found = fetch(@mini, "TK-B-1-1~1~AAAAAAAAAAAAAAAAAAAAAA", manifest)

      # Lost by a missed accept deadline, once the sweep wrote it (rev2 note r3).
      L.advance(ctx, 31)
      Dispatch.sweep()
      assert :not_found = fetch(@mini, lease, manifest)
    end

    test "a blob of a change set another task reported is not served", ctx do
      ended_lease!(ctx, [{"a.txt", "a\n"}], bin: "B-2")
      %{lease: lease} = grant(ctx, base: ctx.base)
      assert :not_found = fetch(@mini, lease, L.sha256("a\n"))
    end
  end
end
