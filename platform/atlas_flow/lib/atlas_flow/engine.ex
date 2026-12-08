defmodule AtlasFlow.Engine do
  @moduledoc """
  Flow's engine: it reconciles the durable runs of the model's selected subflows
  (`AtlasFlow.Runs.Store`) and projects what each presents on its subject
  (`AtlasFlow.Runs.Projection`). The model is `AtlasFlow.Model`, given as `model:` or
  configured. It keeps no process per fact: everything it needs is in Facts.

  - At boot, and on its own timer (its round), it reads rela's schema (its kinds),
    reconciles every open run, and projects every fact of each kind a selected subflow
    runs on.
  - Every open run also reconciles on its own deadline, without the round. A run's timer
    (`deadlines.timers`) wakes only its own subject when it is due, once: a timer
    reconciled at or after its due time does not wake it again. A subject whose reconcile
    fails backs off on its own (`backoff: {first_ms, max_ms}`, default one minute,
    doubling up to an hour): it is tried again then, and no round reconciles it before.
    The back-off is kept durably in its open runs (`deadlines.reconcile`, through
    `AtlasFlow.Runs.Store.defer/3`) and cleared by the reaction that next ends, so a
    restarted engine restores it from Facts; one already overdue is reconciled at once.
    So a run that cannot be reconciled neither holds the others' round nor is retried on
    every round and hint-less minute (IS-Atlas-102). A hint still reconciles it at once: it
    is a change. `round/1` (for tests and maintenance) reconciles every run, backing off
    or not.
  - A round is planned in one message (`AtlasFlow.Runs.Store.plan/2`: every run and every
    admitted subject, and the facts to project), then taken one step per message: one
    subject reconciled, or one fact projected, each step sent to itself behind whatever
    waits. So a hint, and a `_settled` request, wait at most one step, never the whole
    round. Only one round steps at a time: one due while it steps is the next one, planned
    after it ends. A subject a hint reconciles before its step is reconciled again by the
    step, which finds the run as the hint left it and writes nothing it wrote already; one
    whose step passed is the hint's (and the next round's). The round keeps nothing
    durable: an engine restarted mid-round plans a new one from Facts.
  - It listens to every kind. A hint is about the facts it changed (the one it is about
    and every one in its `changes`) and every fact above them (through the model's
    parent relations, read plainly from Facts); a fact whose turn ended (the work it was
    on), the fact a changed component belongs to, and the parent of a composition's tally
    whose relation a changed fact links through are among them too. A moved or unlinked
    fact also reaches its former parents through its `changes` links (before and after).
    A delete cannot be
    read any more: what was above a fact it removed is found from the links its `changes`
    name (before and after). The runs of those facts are reconciled, then their subjects
    and those of all returned runs are projected, including composition parents and
    recursive ancestors absent from hint discovery. A spanned run whose supervisor
    changed (a pickup, a hand-over, leaving its span) projects the subjects of the runs
    its span names in `with:` right under its subject too, found downwards through the
    model's parent relations, as their owner is its supervisor's. Every required
    projection must succeed. A new fact of a kind that owns work projects again the facts whose
    owner waited for it. A hint reads only around the facts it is about, never every
    fact: finding kinds, facts that changed without a hint about them, and every other
    run is the round's. A hint of Flow's own write is passed over: the run writer's
    writes change nothing a state depends on (Facts checks that), and the task facts the
    work source writes, which a run's task result is read from, and the runtime upgrades
    it moves on, whose step their runs follow, come as `{:reconcile, kind, key}` (below).
    A lost hint only waits for the round.

  It reaches Facts only over the Bus, as the endpoint `flow`.

  Tasks go through Flow's work source (`AtlasFlow.Activities.Task`, plan m3 A4). The
  Engine reads only what Facts and `AtlasFlow.Bases`' table hold, and never calls Code or a
  Runtime. `{:reconcile, kind, key}` reconciles that subject's runs now and projects them:
  `AtlasFlow.Delivery` casts it once a task's result or an upgrade's step is recorded (its
  writes are Flow's, so their hints are passed over), and Bases sends it as a plain message
  once a base a task waits for is cached. Both reach one function. Before the runs were
  read whole once, or when the reconcile fails, it waits for the round, which reads every
  task back anyway.

  It keeps Flow's settled position (`AtlasFlow.Settled`): a hint is settled once the
  engine reconciled and projected what it is about, through the writes it made for it
  that follow the hint without another writer's in between. A hint whose subjects could
  not be completely discovered, whose runs could not be reconciled, or whose required
  projection failed holds the position below it until a round planned after that hint
  reconciles every run and successfully reads and projects every subject. A round
  releases only holds from before it began; a failed step releases none. A
  request `_settled` (`{"position": P}`) is answered `{"settled": S}` once `S ≥ P`, at
  once when it is. At most 256 wait: one more answers the oldest at once, with `S` as it
  is. A waiter left when the engine restarts is lost; whoever asked waits no longer than
  it chose to.

  The actors the model's owners name must be filled by the environment's settings, or
  Flow does not start (`AtlasFlow.Model.load/3`). One whose fact does not exist yet is
  an owner like any other: the fact it owns waits for it, and says so
  (`AtlasFlow.Runs.Projection`), so a fresh environment starts and makes its first
  actors through Control.
  """
  use GenServer

  require Logger

  alias AtlasBus.Envelope
  alias AtlasFlow.Runs.{Clock, Projection, StepToDo, Store}
  alias AtlasFlow.{Settled, Talk}

  # How far up a hint looks for facts whose state it may change.
  @depth 8

  # A failed reconcile is tried again after `first` ms, doubling per failure up to `max`.
  @backoff {60_000, 3_600_000}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name))

  @doc """
  Read Facts, reconcile every run (also one backing off) and project every subject, now;
  answered once that round ended (for tests). A round stepping already ends first.
  """
  def round(server), do: GenServer.call(server, :round, 30_000)

  @doc "Apply one reviewed maintenance plan in the existing sole writer. No automatic retry."
  def recover_refused_tally(server, plan),
    do: GenServer.call(server, {:recover_refused_tally, plan}, 30_000)

  @doc "Answered once no round steps (at once when none does), for tests."
  def idle(server), do: GenServer.call(server, :idle, 30_000)

  @impl true
  def init(opts) do
    model = Keyword.get_lazy(opts, :model, &AtlasFlow.Model.configured!/0)
    environment = Keyword.get_lazy(opts, :environment, &AtlasFlow.Model.environment/0)
    actors = Keyword.get_lazy(opts, :actors, &AtlasBus.Actors.configured/0)
    runner = AtlasFlow.Model.load(model, environment, actors)
    :ok = AtlasBus.attach("flow")
    send(self(), :round)

    {:ok,
     %{
       every: Keyword.get(opts, :every, 60_000),
       clock: Keyword.get(opts, :clock, {Clock, nil}),
       runner: runner,
       runs: [],
       refusal: nil,
       # The kinds a selected subflow runs on, and the kinds their owners are.
       kinds: subjects(runner),
       owners: owner_kinds(runner),
       listening: MapSet.new(),
       timer: nil,
       # When the round is due.
       round_at: nil,
       # The wakeup of the first run deadline (a run's timer, a back-off), and the subjects
       # it found due, queued for one reconcile each.
       wake: nil,
       queued_due: MapSet.new(),
       # Per subject `{kind, key}`: when its last reconcile succeeded, and the back-off of
       # one that failed (`%{due:, failures:}`), restored from its runs at a round's plan.
       last: %{},
       backoff: %{},
       backoff_policy: Keyword.get(opts, :backoff, @backoff),
       # Whether the runs were read whole once: before that, a hint reconciles no run.
       reconciled: false,
       round: nil,
       # A due round, independently of the synchronous callers waiting for it.
       pending_round: false,
       # Flow's health (`AtlasFlow.Health`, IS-Atlas-117): when the round stepping now was
       # due, when a round became due while one stepped, and the last finished round's due
       # and end. The table they are written to (option `health:`).
       round_due: nil,
       pending_due: nil,
       last_round: nil,
       health: Keyword.get(opts, :health, AtlasFlow.Health),
       queued: [],
       settled: Settled.new(),
       # The facts whose owner did not exist yet, by that owner: `%{owner => MapSet}`.
       waiting: %{}
     }}
  end

  @impl true
  def handle_call(:round, from, %{round: nil} = state), do: {:noreply, begin_round(state, [from])}

  def handle_call(:round, from, state),
    do: {:noreply, %{due_later(state) | pending_round: true, queued: state.queued ++ [from]}}

  def handle_call(:idle, _from, %{round: nil} = state), do: {:reply, :ok, state}

  def handle_call(:idle, from, state),
    do: {:noreply, put_in(state.round.callers, state.round.callers ++ [from])}

  def handle_call({:recover_refused_tally, plan}, from, state) do
    result =
      Store.recover_refused_tally(
        state.runner.config,
        state.runner.flows,
        plan,
        Clock.now(state.clock)
      )

    case result do
      {:ok, _} ->
        # Reconcile and project after recovery before answering, through a fresh
        # stepped round. A round already in progress must finish first.
        caller = {:recovery, from, result}

        if state.round == nil,
          do: {:noreply, begin_round(state, [caller])},
          else:
            {:noreply,
             %{due_later(state) | pending_round: true, queued: state.queued ++ [caller]}}

      _ ->
        {:reply, result, state}
    end
  end

  @impl true
  def terminate(_reason, state) do
    Clock.cancel(state.clock, state.timer)
    Clock.cancel(state.clock, state.wake)
  end

  @impl true
  def handle_info(:round, %{round: nil} = state), do: {:noreply, begin_round(state, [])}
  # Due while one steps: coalesce independently of callers waiting for a round.
  def handle_info(:round, state), do: {:noreply, %{due_later(state) | pending_round: true}}
  def handle_info(:round_step, %{round: nil} = state), do: {:noreply, state}
  def handle_info(:round_step, state), do: {:noreply, round_step(state)}

  # A run deadline is due: each subject it is due for is reconciled in a message of its own.
  def handle_info(:wake, state) do
    now = Clock.now(state.clock)

    due =
      for {subject, at} <- wakeups(state),
          DateTime.compare(at, now) != :gt,
          uniq: true,
          do: subject

    for {kind, key} <- due, do: send(self(), {:due, kind, key})

    {:noreply,
     rearm(%{state | wake: nil, queued_due: MapSet.union(state.queued_due, MapSet.new(due))})}
  end

  # Queued until reconciled: no wakeup asks for it twice meanwhile.
  def handle_info({:due, kind, key}, state) do
    state = reconcile_subject(state, kind, key)
    {:noreply, rearm(%{state | queued_due: MapSet.delete(state.queued_due, {kind, key})})}
  end

  # Its own write: the run writer's change nothing a state depends on; Delivery's, which a
  # task's result and an upgrade's step are read from, come as `{:reconcile, kind, key}`.
  def handle_info({:atlas_bus, %Envelope{class: "stored"} = hint, %{"by" => "flow"}}, state),
    do: {:noreply, settle(state, Settled.seen(state.settled, position(hint)))}

  def handle_info({:atlas_bus, %Envelope{class: "stored", kind: kind} = hint, content}, state) do
    {{state, reconciled, projected}, wrote} =
      Talk.writing(fn ->
        case affected(state, kind, content) do
          {:ok, facts} ->
            known = state.runs
            {state, reconciled, runs} = reconcile_runs(state, facts)
            {belonging, found} = belonging(state, known, runs)

            subjects = for {k, key, _} <- facts, k in state.kinds, uniq: true, do: {k, key}

            # A new owner (a fact of a kind work is owned by): a fact whose owner waited for
            # it can have it now.
            {waited, waiting} =
              case content do
                %{"op" => "create", "key" => key} when is_binary(key) ->
                  if kind in state.owners,
                    do: Map.pop(state.waiting, {kind, key}, MapSet.new()),
                    else: {MapSet.new(), state.waiting}

                _ ->
                  {MapSet.new(), state.waiting}
              end

            {state, projected} =
              project_all(
                %{state | waiting: waiting},
                Enum.uniq(subjects ++ run_subjects(runs) ++ belonging ++ MapSet.to_list(waited))
              )

            # Runs whose supervision moved with their parent's must be projected too.
            {state, reconciled, if(found == :ok, do: projected, else: :failed)}

          {:error, why} ->
            Logger.warning(
              "flow could not discover the subjects a hint is about: #{inspect(why)}"
            )

            {state, :failed, :failed}
        end
      end)

    settled =
      case {reconciled, projected} do
        {:ok, :ok} -> Settled.handled(state.settled, position(hint), wrote)
        # Incomplete discovery also waits for a complete successful recovery round.
        _ -> Settled.hold(state.settled, position(hint))
      end

    {:noreply, settle(state, settled)}
  end

  # How far Flow has settled, once it has reached the position asked for.
  def handle_info(
        {:atlas_bus, %Envelope{class: "request", kind: "_settled"} = request,
         %{"position" => position}},
        state
      )
      when is_integer(position) and position >= 0,
      do: {:noreply, settle(state, Settled.wait(state.settled, position, request))}

  def handle_info({:atlas_bus, %Envelope{class: "request", kind: "_settled"} = request, _}, state) do
    AtlasBus.send(Envelope.reply(request, "answer"), %{
      "error" => "_settled needs a position, a whole number"
    })

    {:noreply, state}
  end

  # A failure Control asks about (test only; IS-Atlas-23): Flow keeps no process of its
  # own per fact, so it offers none.
  def handle_info({:atlas_bus, %Envelope{class: "fault"} = envelope, content}, state) do
    answer =
      case content do
        %{"do" => "offer"} -> %{"offers" => []}
        _ -> %{"refused" => "Flow does not know that failure."}
      end

    AtlasBus.send(Envelope.reply(envelope, "answer"), answer)
    {:noreply, state}
  end

  # A subject to reconcile now, as Bases' notify (a plain message).
  def handle_info({:reconcile, kind, key}, state) when is_binary(kind) and is_binary(key),
    do: {:noreply, reconcile_subject(state, kind, key)}

  # Answers that came after their wait, and anything else.
  def handle_info(_message, state), do: {:noreply, state}

  # A subject to reconcile now, as Delivery casts it.
  @impl true
  def handle_cast({:reconcile, kind, key}, state) when is_binary(kind) and is_binary(key),
    do: {:noreply, reconcile_subject(state, kind, key)}

  def handle_cast(_message, state), do: {:noreply, state}

  # One subject's runs reconciled now and projected, with those the reconcile returned; a
  # failure waits for the round, which reads every task back.
  defp reconcile_subject(state, kind, key) do
    known = state.runs
    {state, _reconciled, runs} = reconcile_runs(state, [{kind, key, :ensure}])
    {belonging, _found} = belonging(state, known, runs)

    {state, _projected} =
      project_all(state, Enum.uniq([{kind, key} | run_subjects(runs)] ++ belonging))

    state
  end

  # A run of a subflow a span names in its `with:` takes its owner from the spanned run
  # above it (`AtlasFlow.Runs.Projection`). When a reconcile changed a spanned run's
  # supervisor (a pickup, a hand-over, the run leaving its span), the subjects of those
  # runs are projected again with it: `{subjects, :ok | {:error, why}}`. Found downwards,
  # as hint discovery (which goes up) does not: the facts of a `with:` subflow's subject
  # kind that link to the spanned run's subject through a parent relation of the model.
  defp belonging(%{runner: %{config: config, relations: relations}}, known, runs)
       when is_map(config) do
    spans = get_in(config, ["supervision", "spans"]) || %{}

    lookups =
      for run <- runs,
          with = Enum.flat_map(spans[run["flow"]] || [], &(&1["with"] || [])),
          with != [],
          supervisor_changed?(known, run),
          name <- with,
          kind = get_in(config, ["selection", name, "subject"]),
          is_binary(kind),
          {relation, %{"parent" => true, "from" => from, "to" => [to]}} <- relations || %{},
          to == run["subject_kind"] and kind in from,
          uniq: true,
          do: {{kind, relation}, run["subject_key"]}

    case discover(lookups, fn {of, key} -> component_subjects(of, key) end) do
      {:ok, subjects} -> {Enum.uniq(subjects), :ok}
      {:error, _} = error -> {[], error}
    end
  end

  defp belonging(_state, _known, _runs), do: {[], :ok}

  # Whether `run`'s supervisor differs from the one of its run as last known.
  defp supervisor_changed?(known, run) do
    same =
      &(&1["flow"] == run["flow"] and &1["subject_kind"] == run["subject_kind"] and
          &1["subject_key"] == run["subject_key"])

    case Enum.find(known, same) do
      nil -> run["supervised_by"] != nil
      before -> before["supervised_by"] != run["supervised_by"]
    end
  end

  defp position(%Envelope{position: position}) when is_integer(position), do: position
  defp position(_hint), do: 0

  # Answer the waiters `settled` has reached.
  defp settle(state, {answered, settled}) do
    for {request, value} <- answered,
        do: AtlasBus.send(Envelope.reply(request, "answer"), %{"settled" => value})

    %{state | settled: settled}
  end

  # Project each of `subjects` (`{kind, key}`); one whose owner does not exist yet waits
  # for it. The step To-Dos a projection made or closed are reconciled (and projected)
  # right after it: Flow passes over its own writes' hints.
  defp project_all(state, subjects) do
    Enum.reduce(subjects, {state, :ok}, fn {kind, key}, {state, outcome} ->
      waiting = Map.new(state.waiting, fn {o, s} -> {o, MapSet.delete(s, {kind, key})} end)
      waiting = for {o, s} <- waiting, s != MapSet.new(), into: %{}, do: {o, s}

      case Projection.project(state.runner, kind, key) do
        {:ok, %{waits: {_, _} = owner} = projected} ->
          state = %{
            state
            | waiting:
                Map.update(
                  waiting,
                  owner,
                  MapSet.new([{kind, key}]),
                  &MapSet.put(&1, {kind, key})
                )
          }

          {touched(state, projected), outcome}

        {:ok, projected} ->
          {touched(%{state | waiting: waiting}, projected), outcome}

        {:error, why} ->
          Logger.warning("flow could not project #{kind} #{key}: #{inspect(why)}")
          {state, :failed}
      end
    end)
  end

  defp touched(state, %{touched: [_ | _] = touched}),
    do:
      Enum.reduce(touched, state, fn {kind, key}, state -> reconcile_subject(state, kind, key) end)

  defp touched(state, _projected), do: state

  # The kinds a selected subflow runs on (none while the runs cannot be run).
  defp subjects(%{config: nil}), do: []

  defp subjects(%{config: config}),
    do: for({_, s} <- config["selection"], uniq: true, do: s["subject"])

  # The kinds their projections assign to: what their owner relations point at.
  defp owner_kinds(%{config: nil}), do: []

  defp owner_kinds(%{config: config, relations: relations}) do
    for {_, s} <- config["selection"],
        relation = get_in(s, ["projection", "owner_relation"]),
        is_binary(relation),
        kind <- get_in(relations, [relation, "to"]) || [],
        uniq: true,
        do: kind
  end

  # The facts a hint can change the state of, `{kind, key, how}`: each fact it changed and
  # every fact above it. A fact it deleted is only reconciled (`:existing`), and what was
  # above it is found from the links it had. A choice Facts keeps for a run is about the
  # run's subject.
  defp affected(state, kind, content) do
    changes = for %{"kind" => _, "key" => _} = c <- content["changes"] || [], do: c

    main =
      case content do
        %{"key" => key} when is_binary(key) ->
          if Enum.any?(changes, &(&1["kind"] == kind and &1["key"] == key)),
            do: [],
            else: [%{"kind" => kind, "key" => key, "op" => content["op"], "links" => %{}}]

        _ ->
          []
      end

    with {:ok, facts} <-
           discover(main ++ changes ++ subject_of(state, kind, content), &around(state, &1)) do
      {:ok, Enum.uniq(facts)}
    end
  end

  defp subject_of(%{runner: %{config: %{"inputs" => %{"kind" => kind}}}}, kind, content) do
    case content do
      %{"subject_kind" => k, "subject_key" => key} when is_binary(k) and is_binary(key) ->
        [%{"kind" => k, "key" => key, "op" => "change", "links" => %{}}]

      _ ->
        []
    end
  end

  defp subject_of(_state, _kind, _content), do: []

  defp around(state, %{"op" => "delete", "kind" => kind, "key" => key} = change) do
    relations = state.runner.relations

    targets =
      for {relation, targets} <- change["links"] || %{},
          to <- get_in(relations, [relation, "to"]) || [],
          target <- List.wrap(targets),
          is_binary(target),
          do: {to, target}

    with {:ok, above} <- discover(targets, fn {k, key} -> up(state, k, key, @depth, :found) end) do
      {:ok, [{kind, key, :existing} | Enum.map(above, fn {k, key} -> {k, key, :ensure} end)]}
    end
  end

  defp around(state, %{"kind" => kind, "key" => key} = change)
       when is_binary(kind) and is_binary(key) do
    # Facts keeps the union of links before and after the write. The current fact
    # alone cannot tell us which parent lost a child. Follow only relations whose
    # parent or tally depends on this kind, just as for its current links in `up`.
    targets = parents(state, kind, change["links"] || %{})

    with {:ok, above} <- up(state, kind, key, @depth),
         {:ok, former} <-
           discover(targets, fn {k, p} -> up(state, k, p, @depth - 1, :found) end) do
      {:ok, Enum.map(above ++ former, fn {k, key} -> {k, key, :ensure} end)}
    end
  end

  defp around(_state, _change), do: {:ok, []}

  # A partial target set is not enough to reconcile or settle a hint. Keep every
  # recursive or reverse lookup's failure instead of treating it as an empty list.
  defp discover(items, lookup) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, found} ->
      case lookup.(item) do
        {:ok, facts} -> {:cont, {:ok, found ++ facts}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # The runs of the facts a hint is about, reconciled now (`{state, :ok, runs}`); every other
  # run waits for the round. Nothing before the runs were read whole once, or while they
  # cannot be: those, and a reconcile that fails, are `:failed`, for the round to do.
  defp reconcile_runs(%{reconciled: false} = state, _facts), do: {state, :failed, []}

  defp reconcile_runs(%{refusal: refusal} = state, _facts) when refusal != nil,
    do: {state, :failed, []}

  # Each subject on its own, so one that fails does not keep the others from being
  # reconciled; it backs off (`reconciled/3`).
  defp reconcile_runs(state, facts) do
    subjects = for {kind, key, _} <- facts, uniq: true, do: {kind, key}

    {state, outcome, runs} =
      Enum.reduce(subjects, {state, :ok, []}, fn subject, {state, outcome, acc} ->
        case reconcile_one(state, subject) do
          {:ok, state, runs} -> {state, outcome, acc ++ runs}
          {:error, state} -> {state, :failed, acc}
        end
      end)

    {rearm(state), outcome, runs}
  end

  # One subject's runs reconciled, its back-off noted: `{:ok, state, runs}` or
  # `{:error, state}`. A run that ended or lost its state without a projection to close its
  # step To-Do has it released here (`AtlasFlow.Runs.StepToDo.release/2`); the To-Dos
  # closed so are reconciled at once, as a projection's are.
  defp reconcile_one(state, {kind, key} = subject) do
    case Store.reconcile_subjects(
           state.runner.config,
           state.runner.flows,
           Clock.now(state.clock),
           state.runs,
           [subject]
         ) do
      {:ok, runs} ->
        state = %{state | runs: Store.merge(state.runs, runs)}

        case release(state.runner, runs) do
          {:ok, released} ->
            state = reconciled(state, subject, :ok)
            {:ok, touched(state, %{touched: released}), runs}

          {:error, why} ->
            {:error, reconciled(state, subject, {:error, why})}
        end

      {:error, why} ->
        {:error, reconciled(state, {kind, key}, {:error, why})}
    end
  end

  defp release(runner, runs) do
    Enum.reduce_while(runs, {:ok, []}, fn run, {:ok, acc} ->
      case StepToDo.release(runner, run) do
        {:ok, touched} -> {:cont, {:ok, acc ++ touched}}
        error -> {:halt, error}
      end
    end)
  end

  # A subject reconciled: it is due again on the round (and its runs' timers). One that
  # failed backs off: tried again after its back-off, which its open runs keep durably.
  defp reconciled(state, subject, :ok) do
    %{
      state
      | last: Map.put(state.last, subject, Clock.now(state.clock)),
        backoff: Map.delete(state.backoff, subject)
    }
  end

  defp reconciled(state, {kind, key} = subject, {:error, why}) do
    now = Clock.now(state.clock)
    failures = ((state.backoff[subject] || %{})[:failures] || 0) + 1
    delay = backoff_delay(state.backoff_policy, failures)
    due = DateTime.add(now, delay, :millisecond)

    Logger.warning(
      "flow could not reconcile the runs of #{kind} #{key}: #{inspect(why)}; " <>
        "tried again in #{div(delay, 1000)} s (failure #{failures})"
    )

    deadline = %{
      "due" => DateTime.to_iso8601(due),
      "failures" => failures,
      "reason" => String.slice(inspect(why), 0, 500)
    }

    # Kept in the subject's open runs: a run that cannot be written now keeps its back-off
    # in memory, and the next failure writes it again.
    runs =
      for run <- state.runs,
          run["subject_kind"] == kind and run["subject_key"] == key,
          run["status"] not in ~w(completed ended),
          reduce: [] do
        acc ->
          case Store.defer(state.runner.config, run["key"], deadline) do
            {:ok, %{} = deferred} -> [deferred | acc]
            _ -> acc
          end
      end

    %{
      state
      | runs: Store.merge(state.runs, runs),
        backoff: Map.put(state.backoff, subject, %{due: due, failures: failures})
    }
  end

  defp backoff_delay({first, max}, failures),
    do: min(first * Integer.pow(2, min(failures - 1, 32)), max)

  # Whether a timed round leaves `subject` to its own back-off, still to come.
  defp backing_off?(state, subject, now) do
    case state.backoff[subject] do
      %{due: due} -> DateTime.compare(due, now) == :gt
      nil -> false
    end
  end

  # The back-offs the runs keep (`deadlines.reconcile`), for subjects this engine knows
  # none of: after a restart, each failing subject waits for its own again.
  defp restore(state) do
    backoff =
      Enum.reduce(state.runs, state.backoff, fn run, acc ->
        with true <- run["status"] not in ~w(completed ended),
             %{"due" => due, "failures" => failures} when is_integer(failures) <-
               (run["deadlines"] || %{})["reconcile"],
             {:ok, at, _} <- DateTime.from_iso8601(due) do
          Map.put_new(acc, {run["subject_kind"], run["subject_key"]}, %{
            due: at,
            failures: failures
          })
        else
          _ -> acc
        end
      end)

    %{state | backoff: backoff}
  end

  # When each subject's own deadline is: its back-off, else each timer of its active runs
  # that no reconcile since it was due has taken. `[{subject, at}]`.
  defp wakeups(state) do
    backoffs = for {subject, %{due: due}} <- state.backoff, do: {subject, due}

    timers =
      for run <- state.runs,
          run["status"] == "active",
          subject = {run["subject_kind"], run["subject_key"]},
          not Map.has_key?(state.backoff, subject),
          timer <- (run["deadlines"] || %{})["timers"] || [],
          due = AtlasFlow.Runs.Run.parse!(timer["due"]),
          state.last[subject] == nil or DateTime.compare(due, state.last[subject]) == :gt,
          do: {subject, due}

    for {subject, at} <- backoffs ++ timers,
        not MapSet.member?(state.queued_due, subject),
        do: {subject, at}
  end

  # The wakeup set again for the first run deadline.
  defp rearm(state) do
    Clock.cancel(state.clock, state.wake)

    case wakeups(state) do
      [] ->
        %{state | wake: nil}

      wakeups ->
        at = wakeups |> Enum.map(&elem(&1, 1)) |> Enum.min(DateTime)
        delay = max(0, DateTime.diff(at, Clock.now(state.clock), :millisecond))
        %{state | wake: Clock.schedule(state.clock, self(), :wake, delay)}
    end
  end

  defp run_subjects(runs),
    do: Enum.uniq(for run <- runs, do: {run["subject_kind"], run["subject_key"]})

  defp schedule_round(state, delay) do
    Clock.cancel(state.clock, state.timer)

    %{
      state
      | timer: Clock.schedule(state.clock, self(), :round, delay),
        round_at: DateTime.add(Clock.now(state.clock), delay, :millisecond)
    }
    |> health()
  end

  # A round became due while one steps: it is due from now, however long that one takes.
  defp due_later(%{pending_due: nil} = state), do: %{state | pending_due: Clock.now(state.clock)}
  defp due_later(state), do: state

  # When the round that begins now was due: when it became due while another stepped, when
  # its timer was set for, or now when it comes sooner (a call, a run's timer).
  defp due_now(state) do
    now = Clock.now(state.clock)

    cond do
      state.pending_due -> state.pending_due
      state.round_at && DateTime.compare(state.round_at, now) == :lt -> state.round_at
      true -> now
    end
  end

  # What Flow's health page reads (`AtlasFlow.Health`): never waited for.
  defp health(state) do
    {last_due, last_finished} = state.last_round || {nil, nil}

    AtlasFlow.Health.round(
      %{
        due: state.round_due,
        next_due: state.round_at,
        last_due: last_due,
        last_finished: last_finished
      },
      state.health
    )

    state
  end

  # Plan a round: read the kinds, listen to them, read every run and subject (no
  # reconcile yet), and list what to project; then step it.
  defp begin_round(state, callers) do
    Clock.cancel(state.clock, state.timer)
    due = due_now(state)
    state = health(%{state | timer: nil, round_at: nil, round_due: due, pending_due: nil})

    case Talk.read("_description", %{}) do
      %{"description" => description} ->
        # Listen to every kind: what hangs under a fact can change its state.
        listening =
          Enum.reduce(Map.keys(description["entities"] || %{}), state.listening, fn kind, acc ->
            :ok = AtlasBus.listen(kind)
            MapSet.put(acc, kind)
          end)

        {state, reconcile} = plan(%{state | listening: listening})

        # A round on its timer leaves a subject backing off to its own deadline; one asked
        # for (`round/1`, maintenance) reconciles it too.
        now = Clock.now(state.clock)

        reconcile =
          if callers == [],
            do:
              Enum.reject(reconcile, fn {:reconcile, kind, key} ->
                backing_off?(state, {kind, key}, now)
              end),
            else: reconcile

        {project, listed} =
          Enum.reduce(state.kinds, {[], nil}, fn kind, {steps, failed} ->
            case facts(kind) do
              {:ok, facts} ->
                keys = Enum.sort(for fact <- facts, do: fact["key"])
                {steps ++ for(key <- keys, do: {:project, kind, key}), failed}

              :failed ->
                {steps, :listing_failed}
            end
          end)

        # The hints looked at until now are the ones this round can release.
        state = settle(state, Settled.begin(state.settled))
        round = %{steps: reconcile ++ project, failed: state.refusal || listed, callers: callers}
        send(self(), :round_step)
        %{state | round: round}

      other ->
        Logger.warning("flow has no description yet: #{inspect(other)}")
        end_round(%{state | round: %{steps: [], failed: :no_description, callers: callers}})
    end
  end

  # The runs read whole, and the subjects to reconcile one by one: `{state, steps}`.
  defp plan(%{runner: %{refusal: refusal}} = state) when refusal != nil do
    Logger.error("generated runner refused: #{inspect(refusal)}")
    {%{state | runs: [], refusal: refusal}, []}
  end

  defp plan(state) do
    case Store.plan(state.runner.config, state.runner.flows) do
      {:ok, %{runs: runs, subjects: subjects}} ->
        # Every run is known from here on, so a hint can reconcile its own as a step would.
        {restore(%{state | runs: runs, refusal: nil, reconciled: true}),
         for({kind, key} <- subjects, do: {:reconcile, kind, key})}

      {:error, why} ->
        Logger.error("generated runner refused: #{inspect(why)}")
        {%{state | runs: [], refusal: why}, []}
    end
  end

  defp round_step(%{round: %{steps: []}} = state), do: end_round(state)

  defp round_step(%{round: %{steps: [step | rest]}} = state) do
    state = put_in(state.round.steps, rest)

    state =
      case step do
        {:reconcile, kind, key} ->
          reconcile_step(state, kind, key)

        {:project, kind, key} ->
          {state, projected} = project_all(state, [{kind, key}])
          if projected == :ok, do: state, else: put_in(state.round.failed, :projection_failed)
      end

    send(self(), :round_step)
    state
  end

  # One subject's runs, as a hint reconciles them. A failure leaves the rest of the round
  # to step, but it releases nothing held.
  defp reconcile_step(state, kind, key) do
    case reconcile_one(state, {kind, key}) do
      {:ok, state, runs} ->
        # Parents returned by composition are required projections too. Keep each
        # projection as its own mailbox step, including subjects absent from the plan.
        projects = for {k, key} <- run_subjects(runs), do: {:project, k, key}
        update_in(state.round.steps, &Enum.uniq(&1 ++ projects))

      {:error, state} ->
        put_in(state.round.failed, state.round.failed || {:reconcile_failed, kind, key})
    end
  end

  defp end_round(%{round: round} = state) do
    # Every run reconciled after the hints held before the round began: those are settled.
    state =
      if round.failed == nil and state.refusal == nil and state.reconciled,
        do: settle(state, Settled.release(state.settled)),
        else: state

    # Its health is noted before anyone waiting for the round hears it ended.
    state =
      health(%{
        state
        | round: nil,
          round_due: nil,
          last_round: {state.round_due, Clock.now(state.clock)}
      })

    # The next round and the runs' own deadlines are set before anyone waiting hears the
    # round ended: time that passes after that answer reaches them.
    state = if state.pending_round, do: state, else: rearm(schedule_round(state, state.every))

    for caller <- round.callers do
      case caller do
        {:recovery, from, result} -> GenServer.reply(from, result)
        from -> GenServer.reply(from, :ok)
      end
    end

    if state.pending_round,
      do: begin_round(%{state | pending_round: false, queued: []}, state.queued),
      else: state
  end

  defp facts(kind) do
    case Talk.read(kind, %{}) do
      %{"facts" => facts} when is_list(facts) ->
        {:ok, facts}

      other ->
        Logger.warning("flow could not list #{kind}: #{inspect(other)}")
        :failed
    end
  end

  # The fact and every fact above it, through the parent relations the model marks. With
  # `:found`, a fact Facts says does not exist is left out (one a deleted fact linked to,
  # of a kind it may not be). An unavailable read leaves the complete target set unknown.
  defp up(state, kind, key, depth, mode \\ :always)
  defp up(_state, _kind, _key, 0, _mode), do: {:ok, []}

  defp up(state, kind, key, depth, mode) do
    relations = state.runner.relations

    case Talk.read(kind, %{"key" => key, "plain" => true}) do
      %{"fact" => %{"links" => links} = fact} when is_map(links) ->
        n = state.runner.turn || %{}

        # A turn that is not running (any more): the work it was on may hand over now.
        ended =
          if kind == n["kind"] and fact["values"][n["state"]] != n["running"] do
            for to <- get_in(relations, [n["on"], "to"]) || [],
                item <- links[n["on"]] || [],
                do: {to, item}
          else
            []
          end

        # A changed component (an Assignment): the fact it belongs to, when work on
        # that fact is presented.
        components =
          for {relation, %{"component" => %{}, "to" => to, "from" => from}} <- relations,
              kind in to,
              from_kind <- from,
              from_kind in state.kinds,
              do: {from_kind, relation}

        with {:ok, components} <- discover(components, &component_subjects(&1, key)),
             {:ok, above} <-
               discover(Enum.uniq(parents(state, kind, links) ++ ended ++ components), fn {k, p} ->
                 up(state, k, p, depth - 1, :found)
               end) do
          {:ok, [{kind, key} | above]}
        end

      %{"fact" => nil} ->
        {:ok, if(mode == :found, do: [], else: [{kind, key}])}

      other ->
        {:error, {:discovery_unavailable, kind, key, other}}
    end
  end

  defp parents(state, kind, links) do
    parents =
      for {relation, %{"parent" => true, "from" => from, "to" => [to]}} <- state.runner.relations,
          kind in from,
          parent <- links[relation] || [],
          is_binary(parent),
          do: {to, parent}

    # A tally may count children of kinds with no selected subflow of their own.
    tallied =
      for t <- tallies(state),
          kind in t["from"],
          anchor <- links[t["relation"]] || [],
          is_binary(anchor),
          do: {t["parent_subject"], anchor}

    Enum.uniq(parents ++ tallied)
  end

  defp component_subjects({kind, relation}, key) do
    case Talk.read(kind, %{"linked" => %{relation => key}}) do
      %{"facts" => facts} when is_list(facts) ->
        {:ok, Enum.map(facts, &{kind, &1["key"]})}

      other ->
        {:error, {:component_discovery_unavailable, kind, relation, key, other}}
    end
  end

  defp tallies(%{runner: %{config: %{"composition" => %{"tallies" => tallies}}}}), do: tallies
  defp tallies(_state), do: []
end
