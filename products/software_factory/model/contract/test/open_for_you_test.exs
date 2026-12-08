defmodule Model.OpenForYouTest do
  @moduledoc """
  Open for you on the real path, with no coordinator: the real Facts (on its in-memory
  rela) derives how the issue's work is presented, on the Assignment the work is written
  on; the real Flow engine (on a manual clock) runs the issue and moves its supervisor;
  Control's pages read through Facts as a page does (`_page`). A person sees the open
  issue, picks it up, then sees it as theirs to supervise and may hand it over; Open work
  still lists its Assignment. Structure, not wording.
  """
  use ExUnit.Case, async: false

  alias AtlasBus.Envelope
  alias AtlasControl.Pages
  alias AtlasFacts.FakeRela
  alias AtlasFlow.{Engine, ManualClock}

  @moduletag :tmp_dir
  @model Model.AtlasEyra
  @issue "IS-Atlas-01"
  @ada %{by: "ada", by_kind: "person", client: "tui"}

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)

  setup %{tmp_dir: dir} do
    environment = Application.get_env(:atlas_bus, :environment)
    store = Application.get_env(:atlas_bus, :store)
    Application.put_env(:atlas_bus, :environment, "test")
    Application.put_env(:atlas_bus, :store, "open-for-you-#{System.unique_integer([:positive])}")

    on_exit(fn ->
      restore_env(:atlas_bus, :environment, environment)
      restore_env(:atlas_bus, :store, store)
    end)

    {:ok, _} = Application.ensure_all_started(:atlas_bus)
    # rela in memory, linked to this test process: it ends with the test.
    rela = FakeRela.start(@model)
    for p <- ~w(ada bea), do: {:ok, _} = FakeRela.create(rela, "people", p, %{}, %{})

    facts =
      start_supervised!({AtlasFacts.Server, rela: {FakeRela, rela}, data_dir: dir, model: @model})

    clock = start_supervised!({ManualClock, ~U[2026-11-18 09:00:00Z]})
    # Control's session endpoint: Facts takes a pickup only from one.
    :ok = AtlasBus.attach("control/session-open-for-you-#{System.unique_integer([:positive])}")
    m = AtlasControl.Model.catalog(@model)
    runs = @model.run_mapping()["kind"]
    for kind <- ["assignment", runs], do: :ok = AtlasBus.listen(kind)

    engine =
      start_supervised!(
        {Engine,
         every: 3_600_000,
         clock: {ManualClock, clock},
         model: @model,
         environment: :test,
         actors: %{"decider" => "someone"}}
      )

    %{facts: facts, engine: engine, m: m, runs: runs, rela: rela}
  end

  # A write through Facts, as Control's session sends one; its acknowledgement.
  defp put(kind, content) do
    envelope = Envelope.new("fact", kind)
    :ok = AtlasBus.send(envelope, content)
    id = envelope.id
    assert_receive {:atlas_bus, %Envelope{id: ^id, class: class}, answer}
    assert class == "stored", inspect(answer)
    answer
  end

  defp read(kind, content) do
    envelope = Envelope.new("read", kind)
    :ok = AtlasBus.send(envelope, content)
    id = envelope.id
    assert_receive {:atlas_bus, %Envelope{id: ^id, class: "answer"}, answer}
    answer
  end

  # A page as Control reads and renders it: its reads, asked of Facts as one `_page`.
  defp answers(route, m) do
    AtlasControl.PageReads.answers(route, m, fn kind, content, _budget ->
      read(kind, content)
    end)
  end

  defp render(route, m, viewer \\ @ada), do: Pages.render(route, m, answers(route, m), viewer)

  defp block(page, id), do: Enum.find(page.blocks, &(&1["id"] == id))
  defp rows(page, id), do: block(page, id)["props"]["rows"]
  defp tos(rows), do: for(%{"to" => to} <- rows, do: to)

  defp actions(page) do
    for b <- page.blocks,
        action <- (b["props"]["actions"] || []) ++ (b["props"]["answers"] || []),
        %{"to" => to} <- [action],
        route = Pages.route(to),
        elem(route, 0) in [:pick_up, :hand_over],
        do: route
  end

  test "an open issue is open for a person, who picks it up, then supervises it", c do
    m = c.m
    span = Enum.find(Pages.WorkScreens.open_for_you_rule(m).spans, &(&1.subflow == "issue"))
    list = "list"
    to = Pages.path({:item, "issue", @issue})

    # No coordinator: the model's default owner of the issue's work does not exist.
    assert %{"fact" => nil} = read("agent", %{"key" => "coordinator"})

    # The issue, made through Facts (which makes its Assignment); Flow runs it into its
    # span and writes what is expected on the Assignment.
    put("issue", %{
      "op" => "create",
      "key" => @issue,
      "values" => %{"title" => "Open"},
      # As Control's create links it: who puts it in (UC-Atlas-23).
      "links" => %{"produced_by" => ["ada"]},
      "by" => "ada"
    })

    Engine.round(c.engine)
    [spec] = for {_relation, "assignment", spec} <- Pages.Kinds.components(m, "issue"), do: spec
    assignment = Pages.Kinds.part_key(spec, @issue)

    await("assignment", fn ->
      p =
        read("assignment", %{"key" => assignment, "presentation" => true})["fact"]["presentation"]

      p["flow"] == span.subflow and p["state"] in span.states
    end)

    # (1) Open for you lists the issue, once, in its span.
    assert tos(rows(render({:open_for_you, "ada"}, m), list)) == [to]

    # (2) The issue's page offers Pick up of the run that presents it, and Pick up may.
    assert [{:pick_up, "issue", @issue, run} = pick] =
             actions(render({:item, "issue", @issue}, m))

    assert Pages.Supervision.pick_up_problem(m, pick, answers(pick, m), @ada) == nil

    # (3) Picked up (an input of the flow, as the session sends it): once Flow links the
    # run to ada, it is no longer open, and it is ada's to supervise.
    values = %{"run" => run, "request_id" => Envelope.new("fact", "flow_input").id}
    put(Pages.Supervision.inputs_kind(m), %{"op" => "pickup", "values" => values, "by" => "ada"})
    relation = Pages.WorkScreens.open_for_you_rule(m).relation
    await(c.runs, fn -> read(c.runs, %{"key" => run})["fact"]["links"][relation] == ["ada"] end)

    assert tos(rows(render({:open_for_you, "ada"}, m), list)) == []
    assert actions(render({:item, "issue", @issue}, m, %{by: "bea", by_kind: "person"})) == []
    assert tos(rows(render({:supervised_by_you, "ada"}, m), "list")) == [to]

    # (4) Its supervisor may hand it over (to bea), among the page's other actions.
    assert [{:hand_over, "issue", @issue, ^run}] = actions(render({:more, "issue", @issue}, m))
    hand = {:hand_over, "issue", @issue, run, "ada"}
    assert Pages.Supervision.hand_over_problem(m, hand, answers(hand, m), @ada) == nil

    # (5) Open work still lists the issue's Assignment: what is expected of it is written.
    [from] = m.relations[Pages.WorkScreens.assigned_rule(m).relation].from
    assert to in tos(rows(render({:list, from}, m), "list"))
  end

  test "a hand-over moves the issue's Assignment to the holder's Inbox; they pick it up from its page",
       c do
    m = c.m
    to = Pages.path({:item, "issue", @issue})

    put("issue", %{
      "op" => "create",
      "key" => @issue,
      "values" => %{"title" => "Open"},
      "links" => %{"produced_by" => ["ada"]},
      "by" => "ada"
    })

    Engine.round(c.engine)
    [spec] = for {_relation, "assignment", spec} <- Pages.Kinds.components(m, "issue"), do: spec
    assignment = Pages.Kinds.part_key(spec, @issue)
    relation = Pages.WorkScreens.open_for_you_rule(m).relation
    owners = fn -> read("assignment", %{"key" => assignment})["fact"]["links"]["assigned_to"] end

    inbox = fn by ->
      tos(rows(render({:assigned, by}, m, %{by: by, by_kind: "person"}), "list"))
    end

    await("assignment", fn ->
      match?([_ | _], actions(render({:item, "issue", @issue}, m)))
    end)

    [{:pick_up, "issue", @issue, run}] = actions(render({:item, "issue", @issue}, m))
    request = fn -> Envelope.new("fact", "flow_input").id end
    inputs = Pages.Supervision.inputs_kind(m)

    put(inputs, %{
      "op" => "pickup",
      "values" => %{"run" => run, "request_id" => request.()},
      "by" => "ada"
    })

    await(c.runs, fn -> read(c.runs, %{"key" => run})["fact"]["links"][relation] == ["ada"] end)
    refute to in inbox.("bea")

    # ada hands it over to bea: nobody supervises it, and its Assignment is bea's, the cause
    # naming who handed it over.
    put(inputs, %{
      "op" => "hand_over",
      "values" => %{"run" => run, "request_id" => request.(), "hand_to" => "bea"},
      "by" => "ada"
    })

    await("assignment", fn -> owners.() == ["bea"] end)
    assert read(c.runs, %{"key" => run})["fact"]["links"][relation] in [nil, []]

    origin =
      read("assignment", %{"key" => assignment})["fact"]["origins"]["assigned_to"]

    assert origin["by"] == "flow"
    assert origin["cause"] =~ "ada"

    # It is in bea's Inbox, no longer in ada's; Flow keeps it there on later rounds.
    assert to in inbox.("bea")
    refute to in inbox.("ada")
    Engine.round(c.engine)
    assert owners.() == ["bea"]

    # bea picks it up from the issue's page: she supervises it, and it stays hers.
    bea = %{by: "bea", by_kind: "person", client: "tui"}

    assert [{:pick_up, "issue", @issue, ^run} = pick] =
             actions(render({:item, "issue", @issue}, m, bea))

    assert Pages.Supervision.pick_up_problem(m, pick, answers(pick, m), bea) == nil

    put(inputs, %{
      "op" => "pickup",
      "values" => %{"run" => run, "request_id" => request.()},
      "by" => "bea"
    })

    await(c.runs, fn -> read(c.runs, %{"key" => run})["fact"]["links"][relation] == ["bea"] end)
    Engine.round(c.engine)
    assert owners.() == ["bea"]
    assert to in inbox.("bea")
  end

  test "issues with distinct numbers are picked up one at a time: a later one waits", c do
    m = c.m
    list = "list"

    put("use_case", %{
      "op" => "create",
      "key" => "UC-Atlas-01",
      "values" => %{"title" => "U"},
      "links" => %{"produced_by" => ["ada"]},
      "by" => "ada"
    })

    # Two with distinct numbers (as Plan's steps of a chain) and one without (by hand).
    for {key, order} <- [{"IS-Atlas-01", 2}, {"IS-Atlas-02", 1}, {"IS-Atlas-03", nil}] do
      put("issue", %{
        "op" => "create",
        "key" => key,
        "values" => Map.reject(%{"title" => key, "order" => order}, &(elem(&1, 1) == nil)),
        "links" => %{"in_use_case" => ["UC-Atlas-01"], "produced_by" => ["ada"]},
        "by" => "ada"
      })
    end

    Engine.round(c.engine)
    path = &Pages.path({:item, "issue", &1})
    open = fn -> Enum.sort(tos(rows(render({:open_for_you, "ada"}, m), list))) end
    # The first numbered one and the unnumbered one, which never waits.
    await_any(fn -> open.() == [path.("IS-Atlas-02"), path.("IS-Atlas-03")] end)

    # The later one (order 2) waits for the first: no Pick up, and it says for which.
    page = render({:item, "issue", "IS-Atlas-01"}, m)
    assert actions(page) == []

    assert Enum.any?(
             block(page, "item")["props"]["fields"],
             &match?(%{"label" => "Waiting for", "value" => "IS-Atlas-02"}, &1)
           )

    # A pickup of it all the same (an input of the flow) is refused by Flow.
    [spec] = for {_relation, "assignment", spec} <- Pages.Kinds.components(m, "issue"), do: spec

    %{"run" => run, "waiting_for" => "IS-Atlas-02"} =
      read("assignment", %{
        "key" => Pages.Kinds.part_key(spec, "IS-Atlas-01"),
        "presentation" => true
      })[
        "fact"
      ]["presentation"]

    values = %{"run" => run, "request_id" => Envelope.new("fact", "flow_input").id}
    put(Pages.Supervision.inputs_kind(m), %{"op" => "pickup", "values" => values, "by" => "ada"})

    await(c.runs, fn ->
      case get_in(read(c.runs, %{"key" => run})["fact"], ["values", "last_input"]) do
        last when is_binary(last) -> JSON.decode!(last)["supervision"] == "waiting"
        _ -> false
      end
    end)

    # Reordered by hand: it comes first now, and is the one open for you.
    put("issue", %{
      "op" => "change",
      "key" => "IS-Atlas-01",
      "values" => %{"order" => 0},
      "by" => "ada"
    })

    assert open.() == [path.("IS-Atlas-01"), path.("IS-Atlas-03")]

    assert [{:pick_up, "issue", "IS-Atlas-01", _}] =
             actions(render({:item, "issue", "IS-Atlas-01"}, m))

    # Clearing Order makes a proposed issue independent of the numbered work.
    put("issue", %{
      "op" => "change",
      "key" => "IS-Atlas-02",
      "values" => %{"order" => ""},
      "by" => "ada"
    })

    assert open.() == [path.("IS-Atlas-01"), path.("IS-Atlas-02"), path.("IS-Atlas-03")]

    assert [{:pick_up, "issue", "IS-Atlas-02", _}] =
             actions(render({:item, "issue", "IS-Atlas-02"}, m))
  end

  test "issues at the same step are picked up together; a higher step waits for all lower",
       c do
    m = c.m

    put("use_case", %{
      "op" => "create",
      "key" => "UC-Atlas-01",
      "values" => %{"title" => "U"},
      "links" => %{"produced_by" => ["ada"]},
      "by" => "ada"
    })

    # Two at step 1, one at step 2 that needs them, and one without a number.
    for {key, order} <- [
          {"IS-Atlas-01", 1},
          {"IS-Atlas-02", 1},
          {"IS-Atlas-03", 2},
          {"IS-Atlas-04", nil}
        ] do
      put("issue", %{
        "op" => "create",
        "key" => key,
        "values" => Map.reject(%{"title" => key, "order" => order}, &(elem(&1, 1) == nil)),
        "links" => %{"in_use_case" => ["UC-Atlas-01"], "produced_by" => ["ada"]},
        "by" => "ada"
      })
    end

    Engine.round(c.engine)
    path = &Pages.path({:item, "issue", &1})
    open = fn -> Enum.sort(tos(rows(render({:open_for_you, "ada"}, m), "list"))) end
    waits_for = fn key -> presented(m, key)["waiting_for"] end

    # Both at step 1 are open for you, with Pick up, as is the unnumbered one.
    await_any(fn -> open.() == Enum.map(~w(IS-Atlas-01 IS-Atlas-02 IS-Atlas-04), path) end)

    for key <- ~w(IS-Atlas-01 IS-Atlas-02),
        do: assert([{:pick_up, "issue", ^key, _}] = actions(render({:item, "issue", key}, m)))

    # Picking up one does not hold up the other: Flow takes both.
    for key <- ~w(IS-Atlas-01 IS-Atlas-02) do
      run = presented(m, key)["run"]
      values = %{"run" => run, "request_id" => Envelope.new("fact", "flow_input").id}

      put(Pages.Supervision.inputs_kind(m), %{"op" => "pickup", "values" => values, "by" => "ada"})

      relation = Pages.WorkScreens.open_for_you_rule(m).relation
      await(c.runs, fn -> read(c.runs, %{"key" => run})["fact"]["links"][relation] == ["ada"] end)
    end

    # Step 2 waits for the lower step, the lowest first, until all of it is done.
    assert waits_for.("IS-Atlas-03") == "IS-Atlas-01"
    assert actions(render({:item, "issue", "IS-Atlas-03"}, m)) == []

    merged(c, "IS-Atlas-01")
    assert waits_for.("IS-Atlas-03") == "IS-Atlas-02"
    assert actions(render({:item, "issue", "IS-Atlas-03"}, m)) == []
    refute path.("IS-Atlas-03") in open.()

    merged(c, "IS-Atlas-02")
    assert waits_for.("IS-Atlas-03") == nil
    assert open.() == Enum.map(~w(IS-Atlas-03 IS-Atlas-04), path)

    assert [{:pick_up, "issue", "IS-Atlas-03", _}] =
             actions(render({:item, "issue", "IS-Atlas-03"}, m))
  end

  # The presentation of an issue's work, on its Assignment.
  defp presented(m, key) do
    [spec] = for {_relation, "assignment", spec} <- Pages.Kinds.components(m, "issue"), do: spec

    read("assignment", %{"key" => Pages.Kinds.part_key(spec, key), "presentation" => true})[
      "fact"
    ]["presentation"]
  end

  # Its pull request merged, as rela's GitHub sync writes it (past Facts, which hears of it).
  defp merged(c, key) do
    FakeRela.poke(c.rela, key, %{"pr_state" => "merged"})
    send(c.facts, {:rela_changed, ["issue"]})
    :sys.get_state(c.facts)
  end

  # Until `done?` holds, read again on each hint of `kind` (a write Facts stored); never
  # the clock. `assert_receive` bounds a hint that never comes.
  defp await(kind, done?) do
    unless done?.() do
      assert_receive {:atlas_bus, %Envelope{class: "stored", kind: ^kind}, _}
      await(kind, done?)
    end
  end

  # As `await/2`, on a hint of any kind the test listens to.
  defp await_any(done?) do
    unless done?.() do
      assert_receive {:atlas_bus, %Envelope{class: "stored"}, _}
      await_any(done?)
    end
  end
end
