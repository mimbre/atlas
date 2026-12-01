defmodule AtlasControl.Pages.Supervision do
  @moduledoc false

  require AtlasControl.Blocks, as: Blocks

  alias AtlasControl.Pages.AnswerPage
  alias AtlasControl.Pages.Frame
  alias AtlasControl.Pages.Kinds
  alias AtlasControl.Pages.Values
  # Supervision's two generic verbs and their keys (M3b plan Q9): supervision is the
  # platform's, so they sit beside the operations. `h` is not free: a model's change
  # action may take it on the same page (an Assignment's Hand to…), so Hand over… is `v`.
  @supervision %{
    pick_up: {"Pick up", "p"},
    hand_over: {"Hand over…", "v"},
    retry: {"Retry", "y"},
    remove_item: {"Remove", "m"}
  }

  # What each of them does, in full (an action's `help`, a client's tooltip).
  @supervision_help %{
    pick_up: "Supervise this flow yourself: its next steps come to you",
    hand_over: "Hand the supervision of this flow to someone else",
    retry: "Run the step that failed again",
    remove_item: "Remove it from its flow: its run ends"
  }

  # The client one supervises from (M3b plan §1, S-6): only its session sends a pickup
  # or a hand-over, until there is sign-in.
  @supervising_client "tui"

  # Either entry names the relation and the inputs' kind; the spans are Open for you's.
  defp supervision(m),
    do: AtlasControl.Pages.open_for_you_rule(m) || AtlasControl.Pages.supervised_rule(m)

  @doc false
  def spans(m), do: (AtlasControl.Pages.open_for_you_rule(m) || %{spans: []}).spans

  # The span subjects the model has, each once, in the spans' order.
  @doc false
  def span_kinds(m),
    do: for(s <- spans(m), Kinds.kind?(m, s.subject), uniq: true, do: s.subject)

  # The kind the work in span `s` is written on, which Facts presents it on: the span's
  # `written_on`, or the subject itself.
  @doc false
  def written_on(s), do: s[:written_on] || s.subject

  # The supervision screens' reads of the spans, `{rows, lookups}`: each kind a span's work
  # is written on, once, with its presentation; then each span subject that is not that
  # kind itself, once, to join the work to (`span_work/3`). Every read of the spans and
  # every split of their answers is made from this, so the two cannot drift.
  @doc false
  def span_reads(m) do
    spans = for s <- spans(m), Kinds.kind?(m, s.subject), Kinds.kind?(m, written_on(s)), do: s

    {for(
       s <- spans,
       uniq: true,
       do: {written_on(s), AtlasControl.Pages.presented(m, written_on(s), %{})}
     ), for(s <- spans, written_on(s) != s.subject, uniq: true, do: {s.subject, %{}})}
  end

  # The work in each span, joined to its subject: `[{span, [{kind, subject, work}]}]`, from
  # the answers to `span_reads/1`'s rows and lookups. `work` is the fact the work is
  # written on (Facts presents it); `subject` the span subject's fact it is a component of,
  # joined as what is assigned joins them (`AtlasControl.Pages.by_component/2`), or the work itself when it
  # is written on the subject. Work whose subject was not answered is left out.
  @doc false
  def span_work(m, rows_answers, lookup_answers) do
    {rows, lookups} = span_reads(m)
    written = Map.new(Enum.zip(Enum.map(rows, &elem(&1, 0)), rows_answers))
    subjects = Map.new(Enum.zip(Enum.map(lookups, &elem(&1, 0)), lookup_answers))

    for s <- spans(m), Kinds.kind?(m, s.subject) do
      on = written_on(s)
      facts = (written[on] || %{})["facts"] || []

      if on == s.subject do
        {s, Enum.sort_by(for(work <- facts, do: {s.subject, work, work}), &item_key/1)}
      else
        owners =
          for {_, owner} = o <- AtlasControl.Pages.owner_kinds(m, [on]), owner == s.subject, do: o

        whose =
          AtlasControl.Pages.by_component(
            owners,
            List.duplicate(subjects[s.subject], length(owners))
          )

        {s,
         Enum.sort_by(
           for(work <- facts, {kind, subject} <- [whose[work["key"]]], do: {kind, subject, work}),
           &item_key/1
         )}
      end
    end
  end

  defp item_key({_kind, fact, _work}), do: Values.key_order(fact["key"])

  # How Facts presents the work on a fact of `kind`, on its page: on the component among
  # its `parts` (`AtlasControl.Pages.item_parts/3`) that a span's work is written on, else on the fact itself.
  @doc false
  def work_presentation(m, kind, fact, parts) do
    on =
      for s <- spans(m), s.subject == kind, written_on(s) != kind, uniq: true, do: written_on(s)

    Enum.find_value(parts, fact["presentation"] || %{}, fn {part_kind, _k, part, _made} ->
      part_kind in on && part["presentation"]
    end)
  end

  @doc """
  The span the work on a fact of `kind` is in, as Facts presents it: the span of the
  presenting subflow on that kind whose states hold the presented state; nil when none.
  """
  def span_of(m, kind, %{} = presentation) do
    Enum.find(spans(m), fn s ->
      s.subject == kind and s.subflow == presentation["flow"] and
        presentation["state"] in s.states
    end)
  end

  def span_of(_m, _kind, _presentation), do: nil

  @doc "The kinds a supervisor is a fact of: those the supervision relation points at."
  def supervisor_kinds(m) do
    case supervision(m) do
      %{relation: relation} -> (Kinds.rel(m, relation) || %{to: []}).to
      _ -> []
    end
  end

  @doc "The kind a pickup or hand-over is sent as (the run mapping's inputs), or nil."
  def inputs_kind(m), do: (supervision(m) || %{})[:inputs]

  @doc false
  def supervisors(fact), do: supervisor(fact["presentation"])

  @doc false
  def supervisor(%{} = presentation), do: presentation["supervisor"] || []

  def supervisor(_), do: []

  # The page of a span subject reads every candidate supervisor too: whom one may hand over to.
  @doc false
  def candidate_reads(m, kind) do
    if kind in span_kinds(m), do: for(p <- supervisor_kinds(m), do: {p, %{}}), else: []
  end

  # The candidates among the answers that end an item page's reads (they come last).

  @doc false
  def candidates(m, kind, child_answers) do
    n = length(candidate_reads(m, kind))

    for %{"facts" => facts} <- Enum.take(child_answers, -n), n > 0, fact <- facts, do: fact
  end

  @doc """
  Whom the client `by` may hand a fact of `kind` over to, from a page's answers (the item's
  reads first): the keys of the candidates other than `by`.
  """
  def hand_over_targets(m, kind, answers, by),
    do: for(p <- others(m, kind, answers, by), do: p["key"])

  # The candidates other than `by`, from a page of `kind`'s answers (the item's reads first).
  defp others(m, kind, answers, by) do
    item = Enum.take(answers, length(AtlasControl.Pages.reads({:item, kind, ""}, m)))

    for p <- candidates(m, kind, tl(item)), p["key"] != by, do: p
  end

  # The client's running work: the facts of the work's kind done for it (`for`).
  @doc false
  def work_reads(m, by) do
    case AtlasControl.Pages.supervised_rule(m) do
      %{work: %{kind: kind, for: for_}} when is_binary(by) ->
        if Kinds.kind?(m, kind), do: [{kind, %{"linked" => %{for_ => by}}}], else: []

      _ ->
        []
    end
  end

  # The facts of the span's `with:` subjects that point at the fact `key` of `kind`, by
  # every relation from such a subject to `kind`.
  @doc false
  def with_reads(m, kind, key) do
    for s <- spans(m),
        s.subject == kind,
        w <- s[:with_subjects] || [],
        Kinds.kind?(m, w),
        r <- Kinds.relations(m),
        w in r.from and kind in r.to,
        uniq: true,
        do: {w, %{"linked" => %{r.name => key}}}
  end

  # Work that has not ended: its `ended` field is empty.
  @doc false
  def running?(work, fact), do: get_in(fact, ["values", work.ended]) in [nil, ""]

  @doc """
  The client's running work that a hand-over of the fact stops (§6.3), among the answers
  to `AtlasControl.Pages.reads({:hand_over, kind, key, run, by})`: the work done for `by` that is of the fact,
  or of a fact of a `with:` subject that points at it, and has not ended.
  """
  def stopping_tasks(m, {:hand_over, kind, key, _run, _by}, answers) do
    item = length(AtlasControl.Pages.reads({:item, kind, key}, m))
    withs = length(with_reads(m, kind, key))
    {with_answers, work_answers} = answers |> Enum.drop(item) |> Enum.split(withs)
    of = [key | for(%{"facts" => facts} <- with_answers, f <- facts, do: f["key"])]

    case {AtlasControl.Pages.supervised_rule(m)[:work], work_answers} do
      {%{} = w, [%{"facts" => facts}]} ->
        for t <- facts,
            running?(w, t),
            Enum.any?(get_in(t, ["links", w.of]) || [], &(&1 in of)),
            do: t

      _ ->
        []
    end
  end

  # The client may supervise: a fact of a supervisor's kind, at the TUI. An agent that
  # assists someone (`assists`, its key) may pick up on their behalf (IS-Atlas-47); it
  # never supervises itself, so it never hands over.
  defp may_supervise?(m, form),
    do:
      (form[:client] == @supervising_client and form[:by_kind] in supervisor_kinds(m)) or
        is_binary(form[:assists])

  @doc """
  Why the client cannot pick up `run` on the fact now, from fresh reads of the page; nil
  when it can: someone at the TUI who may supervise, or an agent that assists someone
  (who becomes the supervisor), the run still the one that presents the fact, active, in
  a span, without a supervisor, and waiting for no other.
  """
  def pick_up_problem(m, {:pick_up, kind, _key, run}, [%{"fact" => %{} = fact} | rest], form) do
    p = work_presentation(m, kind, fact, AtlasControl.Pages.item_parts(m, kind, rest))

    cond do
      not may_supervise?(m, form) ->
        "Only someone at the TUI who may supervise, or an agent that assists them, picks a flow up."

      p["run"] != run ->
        "The flow moved on since this page was made; open it again."

      p["status"] != "active" or span_of(m, kind, p) == nil ->
        "The flow is not open for you."

      supervisor(p) != [] ->
        "The flow is supervised already."

      is_binary(p["waiting_for"]) ->
        "It waits for #{p["waiting_for"]}, which is picked up first."

      true ->
        nil
    end
  end

  def pick_up_problem(_m, _route, _answers, _form), do: "It cannot be read now."

  @doc """
  Why the client cannot hand `run` on the fact over now, from fresh reads of the page; nil
  when it can: its supervisor at the TUI, the run still the one that presents the fact,
  active and in a span, and someone else to hand it to.
  """
  def hand_over_problem(m, route, answers, form)

  def hand_over_problem(m, {:hand_over, kind, key, run}, answers, form),
    do: hand_over_problem(m, {:hand_over, kind, key, run, form[:by]}, answers, form)

  def hand_over_problem(
        m,
        {:hand_over, kind, _key, run, _by},
        [%{"fact" => %{} = fact} | rest] = answers,
        form
      ) do
    p = work_presentation(m, kind, fact, AtlasControl.Pages.item_parts(m, kind, rest))

    cond do
      not may_supervise?(m, form) or form[:by] not in supervisor(p) ->
        "Only the flow's supervisor at the TUI hands it over."

      p["run"] != run ->
        "The flow moved on since this page was made; open it again."

      p["status"] != "active" or span_of(m, kind, p) == nil ->
        "The flow is no longer in a supervised part."

      others(m, kind, answers, form[:by]) == [] ->
        "There is nobody else to hand it over to."

      true ->
        nil
    end
  end

  def hand_over_problem(_m, _route, _answers, _form), do: "It cannot be read now."

  @doc """
  Why the client cannot retry `run` on the fact now, from fresh reads of the page; nil
  when it can: the run's supervisor, or an agent that assists them, while the run still
  presents the fact and is active in a span (IS-Atlas-09).
  """
  def retry_problem(m, {:retry, kind, _key, run}, [%{"fact" => %{} = fact} | rest], form) do
    p = work_presentation(m, kind, fact, AtlasControl.Pages.item_parts(m, kind, rest))

    cond do
      p["run"] != run ->
        "The flow moved on since this page was made; open it again."

      not may_retry?(m, kind, p, form) ->
        "Only the flow's supervisor, or an agent that assists them, retries it, while it is in a supervised part."

      true ->
        nil
    end
  end

  def retry_problem(_m, _route, _answers, _form), do: "It cannot be read now."

  @doc """
  Why the client cannot remove the fact now, from fresh reads of the page; nil when it
  can: the run's supervisor (while nobody supervises it, the one who decides), or an agent
  that assists them, while the run still presents the fact and nothing but its work hangs
  under it (IS-Atlas-09).
  """
  def remove_problem(
        m,
        {:remove_item, kind, key, run},
        [%{"fact" => %{} = fact} = answer | rest],
        form
      ) do
    p = work_presentation(m, kind, fact, AtlasControl.Pages.item_parts(m, kind, rest))
    {_work, held} = held(m, kind, answer)

    cond do
      p["run"] != run ->
        "The flow moved on since this page was made; open it again."

      not may_remove?(m, kind, p, form) ->
        "Only the flow's supervisor removes it (while nobody supervises it, the one who decides), or an agent that assists them."

      held != [] ->
        "#{key} still has #{counted(held)}. " <> remove_first(held)

      true ->
        nil
    end
  end

  def remove_problem(_m, _route, _answers, _form), do: "It cannot be read now."

  @doc """
  What hangs under the fact, from its read: `{work, other}`, each `[{label, keys}]` as
  `children/3` gives them. `work` is what Flow made for it (the supervised work's kind,
  through its `of`), which Remove deletes with it; `other` is the rest.
  """
  def held(m, kind, answer) do
    of = work_relation(m)
    incoming = answer["incoming"] || %{}

    under = fn links ->
      Enum.reject(children(m, kind, Map.put(answer, "incoming", links)), &(elem(&1, 1) == []))
    end

    {under.(Map.take(incoming, [of])), under.(Map.delete(incoming, of))}
  end

  @doc "The work Flow made for the fact, from its read, as `[{kind, key}]`: what Remove deletes first."
  def work_of(m, answer) do
    case AtlasControl.Pages.supervised_rule(m)[:work] do
      %{kind: kind, of: of} -> for key <- get_in(answer, ["incoming", of]) || [], do: {kind, key}
      _ -> []
    end
  end

  @doc """
  The facts right under one of `kind`, from its read, as `[{kind, key}]`: those its parent
  relations from one kind bring (a task's attempts).
  """
  def under(m, kind, answer) do
    for r <- Kinds.relations(m),
        r.parent,
        kind in r.to,
        [from] <- [r.from],
        key <- get_in(answer, ["incoming", r.name]) || [],
        do: {from, key}
  end

  defp work_relation(m), do: (AtlasControl.Pages.supervised_rule(m)[:work] || %{})[:of]

  # Whom the client acts for as a supervisor: itself, at the TUI, as one who may supervise;
  # an agent, whom it assists (IS-Atlas-47); nil for anyone else.
  defp acts_for(m, form) do
    cond do
      is_binary(form[:assists]) -> form[:assists]
      may_supervise?(m, form) -> form[:by]
      true -> nil
    end
  end

  @doc false
  def in_span?(m, kind, p),
    do: is_binary(p["run"]) and p["status"] == "active" and span_of(m, kind, p) != nil

  # Retry: the run's supervisor, or an agent that assists them, while it is in a span.
  defp may_retry?(m, kind, p, form) do
    holder = acts_for(m, form)
    in_span?(m, kind, p) and is_binary(holder) and holder in supervisor(p)
  end

  # Remove: the run's supervisor, whatever its state; while nobody supervises it, the one
  # who decides (the configured decider). Or an agent that assists them.
  defp may_remove?(m, kind, p, form) do
    holder = acts_for(m, form)

    kind in span_kinds(m) and is_binary(p["run"]) and is_binary(holder) and
      case supervisor(p) do
        [] -> holder == get_in(AnswerPage.restart_actors(m), ["decider", "key"])
        supervisors -> holder in supervisors
      end
  end

  # Whom to hand over to: one choice of the candidates other than the client.
  defp choice_input(m, others, form) do
    kinds = supervisor_kinds(m)
    candidate_k = (length(kinds) == 1 && Kinds.kind(m, hd(kinds))) || nil

    Blocks.input(
      name: "hand_to",
      label: (candidate_k && candidate_k.label) || "—",
      kind: "choice",
      value: (form[:values] || %{})["hand_to"],
      required: true,
      choices:
        for(
          p <- Enum.sort_by(others, &Values.key_order(&1["key"])),
          do:
            Blocks.choice(value: p["key"], label: "#{p["key"]}: #{Values.label(candidate_k, p)}")
        )
    )
  end

  # Pick up, Hand over…, Retry and Remove on a fact's page, `{next, more}`: Pick up and
  # Retry are the flow's next step, Hand over… and Remove are among its other actions. Pick up for one
  # who may supervise, at the TUI, while the presenting run is active in a span with no
  # supervisor; Hand over… for its supervisor at the TUI while someone else could take
  # it; Retry and Remove as `may_retry?/4` and `may_remove?/4` say.
  @doc false
  def supervision_actions(m, kind, fact, p, candidates, form) do
    supervisor = supervisor(p)
    route = &{&1, kind, fact["key"], p["run"]}
    supervising? = in_span?(m, kind, p) and may_supervise?(m, form)

    offered =
      for {verb, may?} <- [
            pick_up: supervising? and supervisor == [] and p["waiting_for"] == nil,
            hand_over:
              supervising? and form[:by] in supervisor and
                Enum.any?(candidates, &(&1["key"] != form[:by])),
            retry: may_retry?(m, kind, p, form),
            remove_item: may_remove?(m, kind, p, form)
          ],
          may?,
          do: {verb, supervision_action(verb, route.(verb))}

    {for({verb, a} <- offered, verb in [:pick_up, :retry], do: a),
     for({verb, a} <- offered, verb in [:hand_over, :remove_item], do: a)}
  end

  defp supervision_action(verb, route) do
    {label, key} = @supervision[verb]

    Blocks.action(
      label: label,
      key: key,
      icon: if(verb == :remove_item, do: "remove"),
      to: AtlasControl.Pages.path(route),
      button: button(label),
      help: @supervision_help[verb]
    )
  end

  @doc """
  What a button says for an action or answer labelled `label`, when that is not `label`:
  the label without its `…` (Hand to for Hand to…), since a button says nothing of what
  its click opens; nil when it is the label.
  """
  def button(label) when is_binary(label) do
    plain = String.trim_trailing(label, "…")
    if plain != label, do: plain
  end

  def button(_label), do: nil

  # The run's supervisor on a span subject's page, keys only, by the relation's label,
  # with the fact that set it when Facts knows it (who picked it up, on whose behalf).
  @doc false
  def supervisor_pair(m, kind, p) do
    with keys when keys != [] <- supervisor(p),
         true <- kind in span_kinds(m),
         %{} = r <- Kinds.rel(m, supervision(m).relation) do
      origin = p["supervisor_origin"]

      [
        Blocks.pair(
          label: String.capitalize(r.label),
          value: Enum.join(keys, ", "),
          origin:
            origin &&
              Blocks.origin(since: origin["since"], by: origin["by"], cause: origin["cause"])
        )
      ]
    else
      _ -> []
    end
  end

  # What the work waits for, when its flow takes its subjects in order and another is
  # first (Facts' `waiting_for`): no Pick up until that one is done.
  @doc false
  def waiting_pair(%{"waiting_for" => key}) when is_binary(key),
    do: [Blocks.pair(label: "Waiting for", value: key)]

  def waiting_pair(_p), do: []

  # Pick up (become the supervisor of the run that presents the fact), Retry (take the run
  # back to the start of its span) and Remove (delete the fact with the work Flow made for
  # it, which ends the run): a confirm, after asking; why not, while it may not
  # (`pick_up_problem/4`, `retry_problem/4`, `remove_problem/4`).
  @doc false
  def page({verb, kind, key, _run} = route, kind, k, m, answers, form)
      when verb in [:pick_up, :retry, :remove_item] do
    back = AtlasControl.Pages.path({:item, kind, key})
    {label, _key} = @supervision[verb]
    title = "#{label} #{key}"

    case hd(answers) do
      %{"fact" => nil} ->
        Frame.missing(
          title,
          "#{key} does not exist (any more).",
          AtlasControl.Pages.path({:list, kind})
        )

      %{"fact" => fact} = answer ->
        case confirm_problem(verb, m, route, answers, form) do
          nil ->
            Frame.page(title, back, [
              Blocks.confirm(
                title: "#{title}?",
                text:
                  "#{key}: #{Values.label(k, fact)}" <> confirming(verb, m, kind, answer, form),
                confirm_label: label,
                confirm_to: AtlasControl.Pages.call_to(route),
                cancel_to: back
              )
            ])

          problem ->
            Frame.missing(title, problem, back)
        end

      %{"error" => _} = failed ->
        Frame.unavailable(failed, back)
    end
  end

  # Hand the run over to someone else (decision 4; §6.3): a choice of who, and the
  # client's running work on the flow that will stop. No note. Why not, while it may not.
  def page({:hand_over, kind, key, run, _by} = route, kind, k, m, answers, form) do
    back = AtlasControl.Pages.path({:item, kind, key})
    {label, _key} = @supervision.hand_over
    title = "#{label} #{key}"
    submit = {:hand_over, kind, key, run}

    case hd(answers) do
      %{"fact" => nil} ->
        Frame.missing(
          title,
          "#{key} does not exist (any more).",
          AtlasControl.Pages.path({:list, kind})
        )

      %{"fact" => fact} ->
        case hand_over_problem(m, route, answers, form) do
          nil ->
            to = choice_input(m, others(m, kind, answers, form[:by]), form)
            stopping = stopping_tasks(m, route, answers)
            work = AtlasControl.Pages.supervised_rule(m)[:work]
            work_k = work && (Kinds.kind(m, work.kind) || Kinds.unknown_kind(work.kind))

            stops =
              if work_k,
                do: [
                  {"stopping",
                   Blocks.list(
                     title: work_k.plural,
                     rows:
                       for(
                         t <- stopping,
                         do:
                           Blocks.row(
                             id: t["key"],
                             label: Values.label(work_k, t),
                             to: AtlasControl.Pages.path({:item, work.kind, t["key"]})
                           )
                       ),
                     empty: "—"
                   )}
                ],
                else: []

            form_block =
              Blocks.form(
                title: "#{title}: #{Values.label(k, fact)}",
                inputs: [to],
                submit_label: label,
                submit_to: AtlasControl.Pages.call_to(submit),
                cancel_to: back,
                errors: form[:errors] || []
              )

            Frame.page(title, back, [{"form", form_block} | stops])

          problem ->
            Frame.missing(title, problem, back)
        end

      %{"error" => _} = failed ->
        Frame.unavailable(failed, back)
    end
  end

  @doc "The relations whose facts point at `kind`, with the keys pointing at this fact."
  def children(m, kind, answer) do
    for r <- Kinds.relations(m), kind in r.to do
      keys = get_in(answer, ["incoming", r.name]) || []

      # One of them is named by its kind's label ("1 part"), more by the inverse label ("2 parts").
      label =
        case {keys, r.from} do
          {[_], [from]} -> (Kinds.kind(m, from) || %{label: nil}).label
          _ -> nil
        end || r.inverse_label || r.name

      {String.capitalize(label), keys}
    end
  end

  @doc false
  def remove_first([{_, [_]}]),
    do: "Remove it first; Atlas never deletes it along with its parent."

  def remove_first(_held),
    do: "Remove them first; Atlas never deletes them along with their parent."

  # What hangs under a fact, counted: "3 tasks and 1 attempt" ("children/3"'s labels).
  @doc false
  def counted(held),
    do:
      Enum.map_join(held, " and ", fn {label, keys} ->
        Values.count(keys) <> " " <> String.downcase(label)
      end)

  defp confirm_problem(:pick_up, m, route, answers, form),
    do: pick_up_problem(m, route, answers, form)

  defp confirm_problem(:retry, m, route, answers, form),
    do: retry_problem(m, route, answers, form)

  defp confirm_problem(:remove_item, m, route, answers, form),
    do: remove_problem(m, route, answers, form)

  # What a supervision confirm says it does, after the fact's key and label.
  defp confirming(:pick_up, _m, _kind, _answer, form),
    do: if(form[:assists], do: ", on behalf of #{form[:assists]}", else: "")

  defp confirming(:retry, _m, _kind, _answer, _form),
    do:
      ". Its flow goes back to the start of its supervised part, where its agent work is " <>
        "offered again, fresh; the work it runs now is stopped."

  defp confirming(:remove_item, m, kind, answer, _form) do
    {work, _held} = held(m, kind, answer)
    with_work = if work == [], do: "", else: ", with its #{counted(work)} and what is under them"
    " will be deleted#{with_work}. Its flow ends. This cannot be undone."
  end

  # Form inputs from the model
end
