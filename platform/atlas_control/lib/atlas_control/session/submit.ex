defmodule AtlasControl.Session.Submit do
  @moduledoc false

  alias AtlasBus.Envelope
  alias AtlasControl.Faults
  alias AtlasControl.Pages
  alias AtlasControl.Session.Client
  alias AtlasControl.Session.Delivery
  alias AtlasControl.Session.Identity
  alias AtlasControl.Session.PendingFacts
  alias AtlasControl.Session.Reads
  alias AtlasControl.Session.WorkerOps

  @doc false
  def submit({:worker_page, :worker_guidance, params} = route, raw, state) do
    request = %{"execution" => AtlasControl.WorkerPages.target(params), "guidance" => raw}

    case WorkerOps.worker_call(state, "worker_submit", request) do
      {:ok, %{"interaction" => interaction}} ->
        state
        |> Client.notice(
          "ok",
          "Guidance stored as #{interaction["key"]}; queued is not delivery or completion."
        )
        |> then(
          &Delivery.show(
            %{&1 | form: %{}},
            {:worker_page, :worker, params},
            "stored",
            interaction["recorded_position"]
          )
        )

      {:error, reason} ->
        form = Map.merge(state.form, %{values: raw, errors: [reason]})
        Delivery.show(%{state | form: form}, route, "refused", nil, [reason])
    end
  end

  def submit({:machine_page, :machine_upgrade, %{machine: machine}} = route, _raw, state) do
    actor = %{key: state.by, kind: Identity.actor_kind(state)}

    with :ok <- AtlasControl.Workers.authorize(state.model, actor, "submit", &Reads.ask/2),
         {:ok, kind, values, links} <-
           AtlasControl.MachinesPage.upgrade(
             state.model,
             machine,
             &Reads.ask/2,
             Reads.ask_health()
           ) do
      create(route, kind, values, links, state)
    else
      {_, why} -> PendingFacts.not_sent(%{state | route: route}, route, [why])
    end
  end

  def submit({:new, kind} = route, raw, state), do: create(route, kind, raw, %{}, state)

  def submit({:new, kind, {relation, parent}} = route, raw, state),
    do: create(route, kind, raw, %{relation => [parent]}, state)

  def submit({:edit, kind, key} = route, raw, state) do
    # The field the id was made from is shown, never changed.
    k = Pages.Kinds.kind_view(state.model, kind)
    {parents, fields} = Map.split(raw, Pages.Kinds.parent_relations(state.model, kind))
    values = Pages.Forms.values_for(k, Map.drop(fields, List.wrap(k && k.id.from)))
    state = %{state | route: route, form: Map.put(state.form, :values, raw)}
    was = state.form[:parents] || %{}

    case moves(parents, was) do
      {:ok, links} ->
        # Only what was edited is sent, with what the form was read with for it: Facts then
        # refuses an old version only when one of these changed meanwhile, never because
        # other fields did, and a save never puts back an old value of a field left alone.
        read = state.form[:was] || %{}

        values =
          for {name, value} <- values,
              loose(value) != loose(read[name]),
              into: %{},
              do: {name, value}

        # The links the form was read with go along as well: a change that decides gets
        # its writer as the one who decides from Facts (the model's rule), in the same
        # change, and Facts compares that link with what the client read too. So do the
        # kind's guards (the model's `guard`), whatever the change sets: Facts stores it
        # only while they are as the form showed them.
        linked = state.form[:links] || %{}

        seen =
          Map.merge(
            Map.new(Map.keys(values) ++ Pages.Kinds.guards(k), &{&1, read[&1]}),
            Map.merge(
              Map.new(linked, fn {relation, keys} -> {relation, List.wrap(keys)} end),
              Map.new(links, fn {relation, _} -> {relation, List.wrap(was[relation])} end)
            )
          )

        content = %{
          "op" => "change",
          "key" => key,
          "values" => values,
          "version" => state.form[:version],
          "was" => seen
        }

        content =
          if links == %{},
            do: content,
            else: Map.merge(content, %{"links" => links, "cause" => moved(links, was)})

        PendingFacts.put_fact(state, kind, content, {:item, kind, key})

      {:error, reasons} ->
        PendingFacts.not_sent(state, route, reasons)
    end
  end

  # A failure (test only): caused, said as a notice, and the page it was caused on again.
  def submit({:fault, fault, on}, _raw, state) do
    {tone, text} =
      case Faults.run(fault, on) do
        {:ok, done} -> {"info", done}
        {:error, why} -> {"error", why}
      end

    state |> Delivery.show(Faults.after_run(on), "open", nil) |> Client.notice(tone, text)
  end

  # A kind that is never deleted: its page says why; nothing goes to Facts (which refuses
  # a delete of it too).
  def submit({:delete, kind, key} = route, _raw, state) do
    case Pages.Kinds.kind_view(state.model, kind) do
      %{delete_error: why} when is_binary(why) ->
        PendingFacts.not_sent(%{state | route: route}, route, [why])

      _ ->
        delete(route, kind, key, state)
    end
  end

  # The links of one association: exactly the keys named, none removes them. Who may set
  # them (`only_target`, `set_by`) Facts checks, by the model's rules.
  def submit({:links, kind, key, relation} = route, raw, state) do
    state = %{state | route: route, form: Map.put(state.form, :values, raw)}

    keys = Pages.Links.link_keys(raw["to"])
    note = String.trim(raw["note"] || "")
    change = Pages.Links.change_action(state.model, relation)

    state =
      case Pages.Links.change_cause(change || %{}, keys, state.by, note) do
        nil -> state
        cause -> %{state | cause: cause}
      end

    # What the change also asks (`with`) goes in the same change as the link.
    with_fields = if change, do: change.with, else: []

    values =
      Pages.Forms.values_for(Pages.Kinds.kind_view(state.model, kind), Map.take(raw, with_fields))

    content = %{link(key, relation, keys) | "values" => values}
    PendingFacts.put_fact(state, kind, content, {:item, kind, key})
  end

  def submit({:answer, kind, key, "_restart-" <> run} = route, _raw, state) do
    answers = Reads.page_answers(route, state.model)

    case Pages.AnswerPage.restart_offer(state.model, kind, answers, %{
           by: state.by,
           by_kind: state.by_kind
         }) do
      %{run: ^run, inputs: inputs} ->
        content = %{
          "op" => "restart",
          "values" => %{"run" => run, "request_id" => Envelope.new("fact", inputs).id}
        }

        PendingFacts.put_fact(%{state | cause: nil}, inputs, content, {:item, kind, key})

      _ ->
        PendingFacts.not_sent(state, route, ["This run cannot be restarted by you now."])
    end
  end

  def submit({:answer, kind, key, name} = route, raw, state) do
    answers = Reads.page_answers(route, state.model)
    item = Pages.AnswerPage.answer_item(state.model, kind, answers)
    viewer = Pages.AnswerPage.answer_viewer(state.model, Identity.viewer(state))
    state = %{state | route: route, form: Map.put(state.form, :values, raw)}

    case Pages.AnswerPage.items_problem(state.model, kind, answers) do
      nil ->
        case Pages.AnswerPage.declared_answer(
               state.model,
               kind,
               name,
               answers,
               Identity.viewer(state)
             ) do
          %{hand_over: true, choices: %{}} = answer ->
            delegation =
              Pages.AnswerPage.delegation(
                state.model,
                kind,
                answer,
                answers,
                Identity.viewer(state)
              )

            delegate(delegation, route, kind, key, item, viewer, raw, state)

          _ ->
            answer(route, kind, key, name, item, viewer, raw, state)
        end

      problem ->
        PendingFacts.not_sent(state, route, [problem])
    end
  end

  # Link the fact to the client itself (Accept), when the page would let it.
  def submit({:set, kind, key, relation} = route, _raw, state) do
    answers = Reads.page_answers(route, state.model)

    case Pages.Links.set_problem(state.model, route, answers) do
      nil ->
        # In a state whose answer sets it, as that answer does: the run moves as when the
        # owner answers (Accept writes its verdict with the link).
        content =
          case Pages.Links.self_answer(state.model, kind, relation, answers) do
            nil ->
              link(key, relation, [state.by])

            answer ->
              {:ok, content, _cause} =
                AtlasControl.Answers.change(answer, key, state.by, "", DateTime.utc_now())

              content
          end

        PendingFacts.put_fact(%{state | route: route}, kind, content, {:item, kind, key})

      problem ->
        state = Client.notice(state, "error", problem)
        Delivery.show(state, route, "refused", nil)
    end
  end

  # Remove the link (Reopen), with the note as its cause.
  def submit({:remove, kind, key, relation} = route, raw, state) do
    state = %{state | route: route, form: Map.put(state.form, :values, raw)}
    note = String.trim(raw["note"] || "")

    if note == "" do
      PendingFacts.not_sent(state, route, ["a note is required: why"])
    else
      PendingFacts.put_fact(
        %{state | cause: note},
        kind,
        link(key, relation, []),
        {:item, kind, key}
      )
    end
  end

  # Pick up (work acquisition decision 2026-11-17, §5.6): read again and checked as the page
  # checks it, then sent as an input of the flow (`pickup`), never a change of the fact.
  # Flow checks it again and sets the supervisor: the client, or whom the agent assists
  # (IS-Atlas-47; the input stays the agent's). Anyone else, or a run that moved on, is
  # refused before anything is sent.
  def submit({:pick_up, kind, key, run} = route, _raw, state) do
    state = %{state | route: route, cause: nil}
    answers = Reads.page_answers(route, state.model)

    case {Pages.Supervision.pick_up_problem(state.model, route, answers, Identity.viewer(state)),
          Pages.Supervision.inputs_kind(state.model)} do
      {nil, inputs} when is_binary(inputs) ->
        values = %{"run" => run, "request_id" => Envelope.new("fact", inputs).id}

        PendingFacts.put_fact(
          state,
          inputs,
          %{"op" => "pickup", "values" => values},
          {:item, kind, key}
        )

      {nil, _} ->
        PendingFacts.not_sent(state, route, ["This model declares no supervision."])

      {problem, _} ->
        PendingFacts.not_sent(state, route, [problem])
    end
  end

  # Hand over… (decision 4; Q14): only the flow's supervisor at the TUI, to someone else,
  # never to itself; read again and checked as the page checks it, then sent as an input
  # of the flow (`hand_over`, with `hand_to`). No note.
  def submit({:hand_over, kind, key, run}, raw, state) do
    route = {:hand_over, kind, key, run, state.by}
    state = %{state | route: route, cause: nil, form: Map.put(state.form, :values, raw)}
    answers = Reads.page_answers(route, state.model)
    to = raw["hand_to"]

    case {Pages.Supervision.hand_over_problem(
            state.model,
            route,
            answers,
            Identity.viewer(state)
          ), Pages.Supervision.inputs_kind(state.model)} do
      {nil, inputs} when is_binary(inputs) ->
        if to in Pages.Supervision.hand_over_targets(state.model, kind, answers, state.by) do
          values = %{
            "run" => run,
            "request_id" => Envelope.new("fact", inputs).id,
            "hand_to" => to
          }

          PendingFacts.put_fact(
            state,
            inputs,
            %{"op" => "hand_over", "values" => values},
            {:item, kind, key}
          )
        else
          PendingFacts.not_sent(state, route, ["Choose someone else to hand it over to."])
        end

      {nil, _} ->
        PendingFacts.not_sent(state, route, ["This model declares no supervision."])

      {problem, _} ->
        PendingFacts.not_sent(state, route, [problem])
    end
  end

  # Retry (IS-Atlas-09): read again and checked as the page checks it, then sent as an input
  # of the flow (`retry`), as Pick up is: only its supervisor, or an agent that assists
  # them. Flow checks it again and takes the run back to the start of its span.
  def submit({:retry, kind, key, run} = route, _raw, state) do
    state = %{state | route: route, cause: nil}
    answers = Reads.page_answers(route, state.model)

    case {Pages.Supervision.retry_problem(state.model, route, answers, Identity.viewer(state)),
          Pages.Supervision.inputs_kind(state.model)} do
      {nil, inputs} when is_binary(inputs) ->
        values = %{"run" => run, "request_id" => Envelope.new("fact", inputs).id}

        PendingFacts.put_fact(
          state,
          inputs,
          %{"op" => "retry", "values" => values},
          {:item, kind, key}
        )

      {nil, _} ->
        PendingFacts.not_sent(state, route, ["This model declares no supervision."])

      {problem, _} ->
        PendingFacts.not_sent(state, route, [problem])
    end
  end

  # Remove (IS-Atlas-09, IS-Atlas-30): read again and checked as the page checks it; then
  # the work Flow made for the fact, each with what is under it first, is deleted, one
  # Delete at a time, each waited for; last the fact itself, as Delete deletes it, which
  # ends its run (IS-Atlas-16).
  def submit({:remove_item, kind, key, _run} = route, _raw, state) do
    state = %{state | route: route, cause: nil}
    answers = Reads.page_answers(route, state.model)

    with nil <-
           Pages.Supervision.remove_problem(state.model, route, answers, Identity.viewer(state)),
         :ok <- delete_all(state, Pages.Supervision.work_of(state.model, hd(answers))) do
      delete(route, kind, key, state)
    else
      problem when is_binary(problem) -> PendingFacts.not_sent(state, route, [problem])
      reasons -> PendingFacts.not_sent(state, route, reasons)
    end
  end

  def submit(_route, _raw, state), do: Client.notice(state, "error", "Nothing to submit here.")

  # An agent may give the answers of whom it assists, on their behalf (IS-Atlas-47): the
  # change is the agent's, its cause says for whom.
  defp answer(route, kind, key, name, item, viewer, raw, state) do
    with {:write, answer} <- state.model.module.answer(kind, name, item, viewer),
         {:ok, content, cause} <-
           AtlasControl.Answers.change(
             answer,
             key,
             state.by,
             raw["note"],
             DateTime.utc_now(),
             get_in(item, ["fact", "version"])
           ) do
      PendingFacts.put_fact(%{state | cause: cause}, kind, content, {:item, kind, key})
    else
      {:refuse, why} -> PendingFacts.not_sent(state, route, [why])
      {:error, problem} -> PendingFacts.not_sent(state, route, [problem])
    end
  end

  # Delegate (D-0106), as its form chose (`Pages.AnswerPage.delegate_submit/2`): to the proposer, the
  # answer's own change; to someone else, the page's own hand-over of the work to them,
  # as Hand to… gives it. Nothing is sent without a choice the form offered.
  defp delegate(d, route, kind, key, item, viewer, raw, state) do
    case Pages.AnswerPage.delegate_submit(d, raw) do
      {:answer, name} ->
        answer(route, kind, key, name, item, viewer, raw, state)

      {:link, part_kind, part_key, relation, whom} ->
        change = Pages.Links.change_action(state.model, relation)
        cause = Pages.Links.change_cause(change || %{}, [whom], state.by, "")
        state = if cause, do: %{state | cause: cause}, else: state

        PendingFacts.put_fact(
          state,
          part_kind,
          link(part_key, relation, [whom]),
          {:item, kind, key}
        )

      {:error, why} ->
        PendingFacts.not_sent(state, route, [why])
    end
  end

  # Each of `facts` (`[{kind, key}]`) deleted, after what is under it (`Pages.Supervision.under/3`):
  # `:ok`, or the reasons the first that was not deleted gives. One gone already is done.
  # A delete makes Flow and Facts busy (a run ends, a task is cancelled), so each is waited
  # for as long as a stored write is (`@first_resend`), and one whose answer did not come
  # is read again: gone is done.
  defp delete_all(state, facts) do
    Enum.reduce_while(facts, :ok, fn {kind, key}, :ok ->
      with %{"fact" => %{}} = answer <- Reads.ask(kind, %{"key" => key}),
           :ok <- delete_all(state, Pages.Supervision.under(state.model, kind, answer)),
           %{"fact" => %{"version" => version}} <- Reads.ask(kind, %{"key" => key}),
           content = %{"op" => "delete", "key" => key, "values" => %{}, "version" => version},
           {:stored, _} <-
             WorkerOps.fact_now(
               kind,
               Map.put(content, "by", state.by),
               PendingFacts.first_resend()
             ) do
        {:cont, :ok}
      else
        %{"fact" => nil} ->
          {:cont, :ok}

        {:refused, answer} ->
          {:halt, PendingFacts.refusal_reasons(answer, "Facts refused to delete #{key}")}

        {:error, :outcome_unknown} ->
          case Reads.ask(kind, %{"key" => key}) do
            %{"fact" => nil} -> {:cont, :ok}
            _ -> {:halt, ["Facts did not say whether #{key} is deleted; try again."]}
          end

        reasons when is_list(reasons) ->
          {:halt, reasons}

        _ ->
          {:halt, ["#{key} cannot be read now; try again."]}
      end
    end)
  end

  defp link(key, relation, keys),
    do: %{
      "op" => "change",
      "key" => key,
      "values" => %{},
      "links" => %{relation => keys},
      "version" => nil
    }

  # The parents a change form names that differ from those the fact had: `{:ok, %{relation
  # => [key]}}`. A change moves a fact; it never leaves one without the parent it had.
  defp moves(parents, was) do
    empty = for {relation, ""} <- parents, Map.has_key?(was, relation), do: relation

    if empty == [] do
      {:ok,
       for({relation, parent} <- parents, parent != "", parent != was[relation], into: %{}) do
         {relation, [parent]}
       end}
    else
      {:error, Enum.map(empty, &"#{&1} cannot be empty; choose where it goes")}
    end
  end

  # The cause a move is stored with: "Moved from UC-Atlas-01 to UC-Atlas-30 (in_use_case),
  # by a change in Control".
  defp loose(value) when value in [nil, ""], do: nil

  defp loose(value), do: to_string(value)

  defp moved(links, was) do
    changes =
      Enum.map_join(links, "; ", fn {relation, [to]} ->
        "from #{was[relation] || "nothing"} to #{to} (#{relation})"
      end)

    "Moved #{changes}, by a change in Control"
  end

  # A new fact gets the next free key of its kind; nobody types one. When two clients make
  # the same key at once, Facts refuses the second ("exists"), and it tries the next number.
  # Who puts it in is linked in the same write when its kind says so (`create.producer`,
  # IS-Atlas-70): the client, or whom the agent assists, never what the form says; a form
  # that names it is refused before anything is sent. So is the one who proposes it
  # (`create.proposer`, D-0106).
  defp create(route, kind, raw, links, state) do
    k = Pages.Kinds.kind_view(state.model, kind)
    required = Map.get(state.model.module.form(kind, :create) || %{}, :required_relations, [])

    form_links =
      for relation <- required,
          value = raw[relation],
          is_binary(value) and String.trim(value) != "",
          into: %{},
          do: {relation, [String.trim(value)]}

    links = Map.merge(form_links, links)

    case Pages.Forms.put_in_by(state.model, kind, raw, Identity.viewer(state)) do
      {:refuse, reasons} ->
        PendingFacts.not_sent(%{state | route: route, form: %{values: raw}}, route, reasons)

      {:ok, put_in, on_behalf} ->
        links = Map.merge(links, put_in)
        state = %{state | cause: put_in_cause(state.cause, on_behalf)}

        if k && k.id.from,
          do: create_made(route, kind, raw, links, state),
          else: create_numbered(route, kind, k, raw, links, state)
    end
  end

  # An agent that puts a fact in for whom it assists says so, as an answer on their
  # behalf does (`AtlasControl.Answers`): the write stays the agent's.
  defp put_in_cause(cause, nil), do: cause

  defp put_in_cause(nil, {by, who}), do: "Put in by #{by} on behalf of #{who}"

  defp put_in_cause(cause, {by, who}), do: "#{cause} (#{by} on behalf of #{who})"

  # An id made from a field: the same value is the same fact, so a taken key is never
  # retried with another number. When the key cannot be made, nothing goes to Facts.
  defp create_made(route, kind, raw, links, state) do
    state = %{state | route: route, form: %{values: raw}}

    case state.model.module.key(kind, raw) do
      {:ok, key} ->
        content = new_fact(state, kind, key, raw, links)
        PendingFacts.put_fact(state, kind, content, {:item, kind, key})

      {:error, reason} ->
        PendingFacts.not_sent(state, route, [reason])
    end
  end

  defp create_numbered(route, kind, k, raw, links, state) do
    keys =
      case Reads.ask(kind, %{}) do
        %{"facts" => facts} -> Enum.map(facts, & &1["key"])
        _ -> []
      end

    {key, number} = Pages.Forms.next_key(k, keys)
    content = new_fact(state, kind, key, raw, links)
    state = %{state | route: route, form: %{values: raw}}

    PendingFacts.put_fact(state, kind, content, {:item, kind, key}, %{
      number: number,
      tries: 1,
      skipped: []
    })
  end

  defp delete(route, kind, key, state) do
    answer = Reads.ask(kind, %{"key" => key})

    held =
      Pages.Supervision.children(state.model, kind, answer)
      |> Enum.reject(fn {_, keys} -> keys == [] end)

    case answer do
      %{"fact" => %{"version" => version}} when held == [] ->
        content = %{"op" => "delete", "key" => key, "values" => %{}, "version" => version}

        PendingFacts.put_fact(
          %{state | route: route},
          kind,
          content,
          Pages.after_delete(state.model, kind, answer)
        )

      # Remove deleted the work first: what still hangs under the fact is said, never an
      # open page a client without a screen cannot take as an answer.
      %{"fact" => %{}} when elem(route, 0) == :remove_item ->
        under = Enum.map_join(held, " and ", &String.downcase(elem(&1, 0)))

        PendingFacts.not_sent(state, route, [
          "#{key} still has #{under} under it; remove that first."
        ])

      _ ->
        Delivery.show(state, route, "open", nil)
    end
  end

  defp new_fact(state, kind, key, raw, links) do
    content = %{
      "op" => "create",
      "key" => key,
      "values" => Pages.Forms.create_values(state.model, kind, raw, state.by),
      "version" => nil
    }

    if links == %{}, do: content, else: Map.put(content, "links", links)
  end
end
