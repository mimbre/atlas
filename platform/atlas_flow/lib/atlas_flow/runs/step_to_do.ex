defmodule AtlasFlow.Runs.StepToDo do
  @moduledoc """
  The To-Do Flow keeps open for whoever a step of a run is assigned to (decide To-Dos,
  design 2026-12-07): while a run is in a state that declares one (`to_do` in what it
  presents, `AtlasFlow.Subflow.present/2`) on a subject whose selection's projection names
  a `to_do_field`, its owner has exactly one open To-Do for that entry into the state;
  once the run leaves it (to another state, or into it again), Flow closes that To-Do.
  Flow names no kind: the To-Do is the hand-over's (`config :atlas_flow, :hand_over`,
  `AtlasFlow.Runs.HandOver.resolve/3`), with the state's own title, instructions and values.

  Kept by the projection (`AtlasFlow.Runs.Projection`), so it keeps nothing itself: each
  projection reads Facts again and writes only what differs, and a run that sits in such
  a state when Flow starts gets its To-Do on the first projection of its subject.

    * The To-Do is placed in the inbox its subject's `to_do_in` relation leads to: the
      fact it links to through that relation is the inbox itself when it is of the
      inbox's kind, else the nearest one up its parent relations (`HandOver.inbox/5`).
      A subject that links to none, or to one in no inbox, gets no To-Do: its own
      assignment stays what lists it.
    * Its context is the subject; it is assigned to whom the projection leaves the
      subject's work assigned to (its owner, or whom it was handed over to by hand), and
      follows them while the step lasts.
    * Which To-Do is the step's is kept in the `to_do_field` on the fact the projection
      writes on, as JSON (`key`, the run's `entry` into the state, its `flow`, `inbox`),
      written before the To-Do is created: a create lost in a crash is made again under
      that key on the next projection, and a key some other fact took meanwhile is
      replaced by the next free one.
    * Leaving the state closes it (`closed`, with the `closed_note` naming where the run
      is now: `{subject}`, `{state}`, the label of its state), unless its owner closed it
      already; the field is then cleared.
    * Its place follows the subject: each projection finds the inbox again, and moves an
      open To-Do there when it changed; once the subject is in no inbox any more, the
      To-Do is closed and the field cleared, so the subject's own work lists again.
    * The run notes it too (`pending.step_to_do`, `AtlasFlow.Runs.Store.note_step_to_do/3`:
      the held JSON with the `field` and the fact `on` it is written), so that a run that
      ends without a projection (its subject or its subflow removed: `ended`; or its state
      removed: blocked) still has it closed, as removed, and the field cleared
      (`release/2`, after the run is reconciled).

  Every write is by Flow, with its cause.
  """

  require Logger

  alias AtlasFlow.Runs.{HandOver, Store}
  alias AtlasFlow.Talk

  @doc """
  Keep the step To-Do of `fact` (the subject, of `kind`) right, once the projection
  `projection` wrote its work on `{target_kind, target}` (as read before that write):
  `current` is what the run presents (with its `flow`, `run` and `entry`), `assignees`
  whom the work is assigned to now. `{:ok, touched}`: the To-Dos it made or closed, as
  `[{kind, key}]`, whose runs are to be reconciled now (Flow passes over its own writes);
  `{:error, why}` when Facts did not answer or refused, tried again on the next projection.
  """
  def keep(runner, projection, kind, fact, {target_kind, target}, current, assignees) do
    spec = runner.config["hand_over"]
    field = projection["to_do_field"]

    if is_nil(spec) or is_nil(field) do
      {:ok, []}
    else
      step = %{
        runner: runner,
        spec: spec,
        field: field,
        in: projection["to_do_in"],
        kind: kind,
        fact: fact,
        target_kind: target_kind,
        target: target,
        run: current["run"],
        noted: current["noted"]
      }

      held = held((target["values"] || %{})[field])
      wanted = wanted(current, assignees)

      with {:ok, closed, held} <- leave(step, held, wanted),
           {:ok, opened} <- open(step, held, wanted, assignees) do
        {:ok, closed ++ opened}
      end
    end
  end

  # The step To-Do the field holds: `%{"key", "entry", "flow", "inbox"}`, or nil.
  defp held(value) do
    case JSON.decode(value || "") do
      {:ok, %{"key" => key, "entry" => entry} = held} when is_binary(key) and is_binary(entry) ->
        held

      _ ->
        nil
    end
  end

  # The To-Do the run's state asks for, for this entry into it, when someone has the work.
  defp wanted(%{"done" => true}, _assignees), do: nil

  defp wanted(%{"to_do" => %{} = to_do, "run" => run, "entry" => entry} = current, [_ | _])
       when is_binary(run) and is_integer(entry),
       do: %{"entry" => "#{run}:#{entry}", "flow" => current["flow"], "to_do" => to_do}

  defp wanted(_current, _assignees), do: nil

  # A held To-Do of another entry, or none wanted: closed, and the field cleared.
  defp leave(_step, nil, _wanted), do: {:ok, [], nil}

  defp leave(_step, %{"entry" => entry} = held, %{"entry" => entry}), do: {:ok, [], held}

  defp leave(step, held, _wanted) do
    with {:ok, label} <- where(step, held),
         {:ok, closed} <- close(step, held, label),
         :ok <- hold(step, nil) do
      {:ok, closed, nil}
    end
  end

  defp close(step, held, label) do
    spec = step.spec

    case Talk.read(spec["kind"], %{"key" => held["key"], "plain" => true}) do
      %{"fact" => %{} = to_do} ->
        if ours?(step, to_do) and open?(spec, to_do) do
          note = spec["closed_note"] || %{}

          values =
            if is_binary(note["field"]),
              do: Map.put(spec["closed"], note["field"], fill(note["text"] || "", step, label)),
              else: spec["closed"]

          content = %{
            "op" => "change",
            "key" => held["key"],
            "values" => values,
            "by" => "flow",
            "cause" => "Flow: #{step.fact["key"]} left the step (#{label})"
          }

          id =
            AtlasBus.Digest.of_term([
              step.fact["key"],
              held["entry"],
              "to_do",
              held["key"],
              "closed"
            ])

          case Talk.put(spec["kind"], content, id) do
            {:stored, _} -> {:ok, [{spec["kind"], held["key"]}]}
            other -> failed(step, "close #{held["key"]}", other)
          end
        else
          {:ok, []}
        end

      %{"fact" => nil} ->
        {:ok, []}

      _ ->
        {:error, :to_do_unavailable}
    end
  end

  # Whether the To-Do is still as it was made, on what `closed` changes (open).
  defp open?(spec, to_do) do
    values = to_do["values"] || %{}
    Enum.all?(spec["closed"], fn {field, _} -> values[field] == spec["values"][field] end)
  end

  # Whether the To-Do at the held key acts on this subject: else another fact took the key.
  # Once the subject is gone (`gone`), Facts has dropped that link: none is ours too.
  defp ours?(step, to_do) do
    case step.spec["context"] do
      nil ->
        true

      relation ->
        List.wrap(get_in(to_do, ["links", relation])) in [
          [step.fact["key"]] | if(step[:gone], do: [[]], else: [])
        ]
    end
  end

  # The label of the state the held entry's run is in now.
  defp where(step, held) do
    flow = step.runner.flows[held["flow"]]

    case flow && Store.latest(step.runner.config, held["flow"], step.kind, step.fact["key"]) do
      {:ok, %{"state" => state}} -> {:ok, flow.label(state)}
      {:ok, nil} -> {:ok, ""}
      nil -> {:ok, ""}
      _ -> {:error, :run_unavailable}
    end
  end

  defp open(_step, _held, nil, _assignees), do: {:ok, []}

  defp open(step, nil, wanted, assignees) do
    case place(step) do
      {:ok, inbox} ->
        with {:ok, number} <- next(step.spec) do
          held = Map.merge(Map.take(wanted, ["entry", "flow"]), %{"inbox" => inbox})
          make(step, held, number, wanted, assignees, 3)
        end

      :none ->
        {:ok, []}

      :unavailable ->
        {:error, :to_do_unavailable}
    end
  end

  defp open(step, held, wanted, assignees) do
    spec = step.spec

    case Talk.read(spec["kind"], %{"key" => held["key"], "plain" => true}) do
      %{"fact" => nil} ->
        create(step, held, wanted, assignees, 3)

      %{"fact" => %{} = to_do} ->
        if ours?(step, to_do) do
          if open?(spec, to_do), do: placed(step, held, to_do, assignees), else: {:ok, []}
        else
          with {:ok, number} <- next(spec),
               do: make(step, Map.delete(held, "key"), number, wanted, assignees, 3)
        end

      _ ->
        {:error, :to_do_unavailable}
    end
  end

  # Hold the key of `number`, then make the To-Do under it.
  defp make(step, held, number, wanted, assignees, tries) do
    held = Map.put(held, "key", HandOver.key(step.spec, number))

    with :ok <- hold(step, held),
         do: create(step, held, wanted, assignees, tries)
  end

  defp create(_step, held, _wanted, _assignees, 0), do: {:error, {:to_do_taken, held["key"]}}

  defp create(step, held, wanted, assignees, tries) do
    spec = step.spec
    to_do = wanted["to_do"]

    values =
      spec["values"]
      |> Map.merge(Map.new(to_do["values"] || %{}, fn {k, v} -> {to_string(k), v} end))
      |> Map.merge(%{
        "title" => fill(to_do["title"] || "", step, nil),
        "instructions" => fill(to_do["instructions"] || "", step, nil)
      })

    links =
      for {relation, target} <- [
            {spec["context"], step.fact["key"]},
            {spec["inbox"] && spec["inbox"]["relation"], held["inbox"]}
          ],
          is_binary(relation) and is_binary(target),
          into: %{},
          do: {relation, [target]}

    content = %{
      "op" => "create",
      "key" => held["key"],
      "values" => values,
      "links" => links,
      "by" => "flow",
      "cause" => "Flow: the To-Do for #{step.fact["key"]}'s step"
    }

    id = AtlasBus.Digest.of_term([step.fact["key"], held["entry"], "to_do", held["key"]])

    case Talk.put(spec["kind"], content, id, code: true) do
      {:stored, _} ->
        link(step, held, assignees)

      {:refused, _reasons, code} when code in ["exists", "reserved"] ->
        with {:ok, number} <- next(spec),
             do: make(step, Map.delete(held, "key"), number, wanted, assignees, tries - 1)

      other ->
        failed(step, "create #{held["key"]}", other)
    end
  end

  # The To-Do's part names `assignees`, as the subject's work does.
  defp assign(step, held, assignees) do
    spec = step.spec
    part = String.replace(spec["part"]["key"], "{key}", held["key"])

    case Talk.read(spec["part"]["kind"], %{"key" => part, "plain" => true}) do
      %{"fact" => %{} = fact} ->
        if List.wrap(get_in(fact, ["links", spec["owner_relation"]])) == assignees,
          do: {:ok, []},
          else: link(step, held, assignees)

      %{"fact" => nil} ->
        {:error, {:missing_part, part}}

      _ ->
        {:error, :to_do_unavailable}
    end
  end

  # Link the To-Do's part (its create made it) to `assignees`.
  defp link(step, held, assignees) do
    spec = step.spec
    relation = spec["owner_relation"]

    content = %{
      "op" => "change",
      "key" => String.replace(spec["part"]["key"], "{key}", held["key"]),
      "values" => %{},
      "links" => %{relation => assignees},
      "by" => "flow",
      "cause" => "Flow: the To-Do for #{step.fact["key"]}'s step → #{Enum.join(assignees, ", ")}"
    }

    id = AtlasBus.Digest.of_term([held["entry"], "to_do", held["key"], relation, assignees])

    case Talk.put(spec["part"]["kind"], content, id) do
      {:stored, _} -> {:ok, [{spec["kind"], held["key"]}]}
      other -> failed(step, "assign #{held["key"]}", other)
    end
  end

  # Write `held` (nil: none) in the field, unless it holds that already, with the run's note
  # (`note/3`): noted before a key is held, cleared once none is.
  defp hold(step, held) do
    previous = held((step.target["values"] || %{})[step.field])

    with :ok <- if(held, do: note(step, held, noted(step, held)), else: :ok),
         :ok <- field(step, held) do
      if held, do: :ok, else: note(step, previous, nil)
    end
  end

  defp field(step, held) do
    value = if held, do: JSON.encode!(held), else: ""
    stored = (step.target["values"] || %{})[step.field]

    if to_string(stored) == value do
      :ok
    else
      content = %{
        "op" => "change",
        "key" => step.target["key"],
        "values" => %{step.field => value},
        "version" => nil,
        "by" => "flow",
        "cause" =>
          if(held,
            do: "Flow: #{step.fact["key"]}'s step has To-Do #{held["key"]}",
            else: "Flow: #{step.fact["key"]}'s step To-Do is closed"
          ),
        "was" => %{step.field => stored}
      }

      case Talk.put(step.target_kind, content) do
        {:stored, _} -> :ok
        other -> failed(step, "hold", other)
      end
    end
  end

  # What the run notes of a held To-Do: the held JSON, the field and the fact it is in.
  defp noted(step, held),
    do:
      Map.merge(held, %{
        "field" => step.field,
        "on" => %{"kind" => step.target_kind, "key" => step.target["key"]}
      })

  # Note `value` on the run `held`'s entry is of, unless it is the run projected now and
  # notes that already.
  defp note(step, held, value) do
    case run_of(held) do
      nil ->
        :ok

      run when run == step.run and step.noted == value ->
        :ok

      run ->
        case Store.note_step_to_do(step.runner.config, run, value) do
          :ok -> :ok
          other -> failed(step, "note on #{run}", other)
        end
    end
  end

  # The run of a held entry (`<run>:<entry>`).
  defp run_of(%{"entry" => entry}) when is_binary(entry) do
    case String.split(entry, ":") do
      [run, _entry] -> run
      _ -> nil
    end
  end

  defp run_of(_held), do: nil

  # An open To-Do, where the subject is now: moved to its inbox when that changed, or
  # closed (and the field cleared) when it is in none any more; else noted and assigned.
  defp placed(step, held, to_do, assignees) do
    case {place(step), held["inbox"]} do
      {{:ok, inbox}, inbox} ->
        with :ok <- note(step, held, noted(step, held)), do: assign(step, held, assignees)

      {{:ok, inbox}, _held_inbox} ->
        held = Map.put(held, "inbox", inbox)

        with :ok <- move(step, held, to_do),
             :ok <- hold(step, held),
             do: assign(step, held, assignees)

      {:none, _held_inbox} ->
        with {:ok, label} <- where(step, held),
             {:ok, closed} <- close(step, held, label),
             :ok <- hold(step, nil),
             do: {:ok, closed}

      {:unavailable, _held_inbox} ->
        {:error, :to_do_unavailable}
    end
  end

  # The To-Do into the inbox `held` names, unless it is there already.
  defp move(step, held, to_do) do
    relation = step.spec["inbox"] && step.spec["inbox"]["relation"]
    was = List.wrap(get_in(to_do, ["links", relation]))
    wanted = List.wrap(held["inbox"])

    if is_nil(relation) or was == wanted do
      :ok
    else
      content = %{
        "op" => "change",
        "key" => held["key"],
        "values" => %{},
        "links" => %{relation => wanted},
        "was" => %{relation => was},
        "by" => "flow",
        "cause" => "Flow: #{step.fact["key"]} is in #{Enum.join(wanted, ", ")} now"
      }

      case Talk.put(step.spec["kind"], content) do
        {:stored, _} -> :ok
        other -> failed(step, "move #{held["key"]}", other)
      end
    end
  end

  @doc """
  Close the step To-Do `run` notes (`pending.step_to_do`) once the run ended without a
  projection that would (its subject or its subflow removed: `ended`), or sits in a state
  its subflow no longer has (blocked, `state_removed`): closed as removed (unless its
  owner closed it already), the field that holds it cleared while that fact is there and
  holds it still, then the note. `{:ok, touched}` as `keep/7`; `{:error, why}` when Facts
  did not answer or refused, tried again on the run's next reconcile.
  """
  def release(runner, run) do
    spec = runner.config["hand_over"]
    noted = (run["pending"] || %{})["step_to_do"]

    if is_map(spec) and is_map(noted) and orphaned?(run) do
      step = %{
        runner: runner,
        spec: spec,
        field: noted["field"],
        kind: run["subject_kind"],
        fact: %{"key" => run["subject_key"]},
        target_kind: get_in(noted, ["on", "kind"]),
        target: nil,
        run: run["key"],
        noted: noted,
        gone: true
      }

      with {:ok, closed} <- close(step, noted, "removed"),
           :ok <- unhold(step, noted),
           :ok <- note(step, noted, nil) do
        {:ok, closed}
      end
    else
      {:ok, []}
    end
  end

  defp orphaned?(%{"status" => "ended"}), do: true
  defp orphaned?(%{"status" => "blocked", "blocked_reason" => "state_removed: " <> _}), do: true
  defp orphaned?(_run), do: false

  # The field cleared on the fact the note names, while it holds the noted To-Do.
  defp unhold(%{target_kind: kind, field: field} = step, noted)
       when is_binary(kind) and is_binary(field) do
    case Talk.read(kind, %{"key" => get_in(noted, ["on", "key"]), "plain" => true}) do
      %{"fact" => %{} = target} ->
        if (held((target["values"] || %{})[field]) || %{})["key"] == noted["key"],
          do: field(%{step | target: target}, nil),
          else: :ok

      %{"fact" => nil} ->
        :ok

      _ ->
        {:error, :to_do_unavailable}
    end
  end

  defp unhold(_step, _noted), do: :ok

  # The inbox the subject's `to_do_in` relation leads to: `{:ok, key}` (`{:ok, nil}` when
  # the model gives a To-Do no inbox), `:none` or `:unavailable`.
  defp place(step) do
    %{runner: runner, spec: spec, fact: fact} = step
    parents = runner.config["parents"] || %{}

    case step.in do
      nil ->
        HandOver.inbox(spec, parents, step.kind, fact["key"], &Talk.read/2)

      relation ->
        case List.wrap(get_in(fact, ["links", relation])) do
          [key | _] when is_binary(key) and key != "" ->
            kinds = get_in(runner.config, ["relations", relation, "to"]) || []
            first = spec["inbox"] && spec["inbox"]["kind"]
            kinds = if first in kinds, do: [first | kinds -- [first]], else: kinds

            case holding(kinds, key) do
              {:ok, kind} -> HandOver.inbox(spec, parents, kind, key, &Talk.read/2)
              other -> other
            end

          _ ->
            :none
        end
    end
  end

  # The kind of `kinds` that holds `key`.
  defp holding(kinds, key) do
    Enum.reduce_while(kinds, :none, fn kind, :none ->
      case Talk.read(kind, %{"key" => key, "plain" => true}) do
        %{"fact" => %{}} -> {:halt, {:ok, kind}}
        %{"fact" => nil} -> {:cont, :none}
        _ -> {:halt, :unavailable}
      end
    end)
  end

  defp next(spec) do
    case Talk.read(spec["kind"], %{"plain" => true}) do
      %{"facts" => facts} when is_list(facts) ->
        {:ok, HandOver.next_number(spec, Enum.map(facts, & &1["key"]))}

      _ ->
        {:error, :to_do_unavailable}
    end
  end

  # A text with `{subject}` (the subject's key), `{state}` (`label`) and `{field}` (the
  # subject's field) filled in.
  defp fill(text, step, label) do
    values = step.fact["values"] || %{}

    Regex.replace(~r/\{([A-Za-z_][A-Za-z0-9_]*)\}/, text, fn _, name ->
      case name do
        "subject" -> step.fact["key"]
        "state" when is_binary(label) -> label
        _ -> text_of(values[name])
      end
    end)
  end

  defp text_of(value) when is_binary(value), do: value
  defp text_of(value) when is_number(value) or is_boolean(value), do: to_string(value)
  defp text_of(_value), do: ""

  defp failed(step, what, outcome) do
    Logger.warning(
      "flow: #{step.fact["key"]}'s step To-Do: #{what} failed: #{inspect(outcome)}; tried again"
    )

    {:error, {:to_do_failed, outcome}}
  end
end
