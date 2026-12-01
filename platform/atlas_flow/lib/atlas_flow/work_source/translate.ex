defmodule AtlasFlow.WorkSource.Translate do
  @moduledoc """
  Flow's task ↔ the Runtime's work, on Flow's side (plan m3 §3.5; decision §5.1). Pure.

  **Intent (version 2).** What a run holds as `pending.task` for a task that goes through
  the work source (A4 makes it, Dispatch offers it):

      %{"version" => 2, "key" => "TK-<subject>-<n>", "machinery" => <name> | nil (a supervised flow's),
        "created_at" => <iso8601>, "base_snapshot" => <Code snapshot id>,
        "work" => %{"title", "instructions", "profile", "cost_class",
                    "after_check" => %{"command" => [...]} (only with a check),
                    "input" => %{"base" => %{"base_id", "manifest"},
                                 "permissions" => "workspace-write" | "read-only",
                                 "result_ref" => "refs/atlas/results/<key>" (a writable task's: a
                                                 marker; each lease names its own, `attempt/2`),
                                 "checkout" => true (a read-only task on a result: a review's)}}}

  Title and instructions are built as `AtlasFlow.Activities.Task.request/3` builds them;
  the base comes from `AtlasFlow.Bases`. A result travels over Git only: a writable task's
  Runtime pushes its result commit to `result_ref`, and a later task starts from that
  commit as its base; no change set is ever an input. A read-only task on a result (a
  subject's review) asks for a Git checkout of it without a result (`checkout`, IS-Atlas-19):
  it reads the change with Git and runs the checks, and pushes nothing. No `slot`, `folder`,
  `resume_from`, `repository` or path is ever in it, so none can reach `offered_work/1`.

  **Reports.** A report arrives in contract terms (atom keys, atoms, structs or plain
  maps); `normal/1` turns it into JSON terms (string keys, strings, no nil values), the
  form every other function here takes and the form its digest (`digest/1`) is taken of.
  Then `ended_values/1` gives the task fact's result fields, `attempt_values/1` an attempt
  record's, and `outcome/2` the run's result from the task fact Delivery wrote.
  """

  alias AtlasFlow.Activities.Task

  @answer_bytes 8192
  @read_only ~w(review diagnose)

  # -- Task → offered work ---------------------------------------------------------------

  @doc """
  The version-2 intent of task `key` (`spec`, the subject fact, its `base`
  (`%{base_id, manifest, snapshot_id}`), the machinery name and when it was made).
  """
  def intent(spec, subject, key, base, machinery, %DateTime{} = now) do
    request = Task.request(spec, subject, key)

    permissions = permissions(spec)

    input = %{
      "base" => %{"base_id" => base.base_id, "manifest" => base.manifest},
      "permissions" => permissions
    }

    input = if checkout?(spec, permissions), do: Map.put(input, "checkout", true), else: input

    work =
      request
      |> Map.take(["title", "instructions", "profile", "cost_class", "after_check"])
      |> Map.put("input", input)

    %{
      "version" => 2,
      "key" => key,
      "machinery" => machinery,
      "created_at" => DateTime.to_iso8601(now),
      "base_snapshot" => base.snapshot_id,
      "work" => work
    }
  end

  @doc """
  The intent with its after-check's program placed in the repository's root
  (`AtlasFlow.Bases.root_of/1`): a pulled work's folder holds the repository at
  `<root>/`, and the Runtime runs the check in that folder. A relative program path
  (`bin/check`) becomes `<root>/bin/check`; a bare name (found on PATH) or an absolute path
  is kept, as is an intent without a check or without a repository.
  """
  def root_check(intent, repository) when is_binary(repository) do
    case get_in(intent, ["work", "after_check", "command"]) do
      [program | args] when is_binary(program) ->
        if String.contains?(program, "/") and Path.type(program) == :relative,
          do:
            put_in(intent, ["work", "after_check", "command"], [
              AtlasFlow.Bases.root_of(repository) <> "/" <> program | args
            ]),
          else: intent

      _ ->
        intent
    end
  end

  def root_check(intent, _repository), do: intent

  @doc """
  The intent of task `key` with its result over Git: `input.result_ref`, which marks it
  writable; the ref a Runtime pushes its result commit to in the base's Code repository is
  its lease's own (`attempt/2`). Every writable task's: a result travels over Git only, never
  as a change set. The Runtime makes such a task's folder a Git checkout of its base; a
  subject's fix too, its result on the author's. A read-only task (`permissions/1`) brings
  back its answer only and gets no `result_ref`: a subject's review gets its checkout through
  `checkout` instead, so no review ever pushes a result.
  """
  def result_ref(intent, key) do
    if get_in(intent, ["work", "input", "permissions"]) == "workspace-write",
      do: put_in(intent, ["work", "input", "result_ref"], result_ref(key)),
      else: intent
  end

  @doc """
  The legacy result ref of task `key`, `refs/atlas/results/<key>`: every lease of the task
  Dispatch granted before leases had refs of their own pushed there, and a result a run
  took before its task fact named its ref is read there (`latest_result_ref/1`). No lease
  granted since names it (`attempt/2`).
  """
  def result_ref(key), do: "refs/atlas/results/" <> key

  @doc """
  The intent as lease `lease_id` offers it (IS-Atlas-116): a writable task's `result_ref` is
  that lease's own, `lease_ref/1`, never another lease's and never the legacy
  `refs/atlas/results/<key>`. Code lets only the Runtime that holds that very lease live,
  with its capability when it was granted one (`AtlasFlow.WorkSource.Capability`), create
  it, once (Code's Git endpoint); at that lease's `ended` Delivery settles its commit in a
  ref no Runtime writes (`settled_ref/1`), which the task fact names (`result_ref`) and
  every later task and publication reads (`latest_result_ref/1`). So a push of an expired,
  lost or earlier lease of the task, by any Runtime, lands on that lease's own ref, which
  nothing reads, and no push applied after the `ended` changes what was settled.
  """
  def attempt(intent, lease_id) when is_binary(lease_id) do
    if is_binary(get_in(intent, ["work", "input", "result_ref"])),
      do: put_in(intent, ["work", "input", "result_ref"], lease_ref(lease_id)),
      else: intent
  end

  @doc """
  The result ref of lease `lease_id` (`Leases.new_id/2`, `<key>~<n>~<random>`):
  `refs/atlas/attempts/<key>/<n>-<random>`. Not a secret: the task fact names the lease and
  its input, and every Runtime on the Bus may read it. What guards it is Code's Git
  endpoint: only the lease's holder, with its capability, writes it.
  """
  def lease_ref(lease_id) do
    [key, n, random] = String.split(lease_id, "~")
    "refs/atlas/attempts/#{key}/#{n}-#{random}"
  end

  @doc """
  The settled result of lease `lease_id`: `refs/atlas/settled/<key>/<n>-<random>`, the
  commit its result ref held when Delivery recorded its `ended`, pinned there by Code
  (`AtlasFlow.Delivery`). Code's Git endpoint lets no Runtime write it (`result_task/1` does
  not name it), and it is created once.
  """
  def settled_ref(lease_id) do
    [key, n, random] = String.split(lease_id, "~")
    "refs/atlas/settled/#{key}/#{n}-#{random}"
  end

  @doc """
  The task whose result `ref` a Runtime may push: `{:ok, key}` for a lease's own
  (`refs/atlas/attempts/<key>/<n>-<random>`, `lease_ref/1`) or the legacy
  `refs/atlas/results/<key>`, `:error` for any other ref (a settled one among them).
  """
  def result_task(ref) when is_binary(ref) do
    case Regex.run(
           ~r"\Arefs/atlas/(?:results/([^/]+)|attempts/([^/]+)/[1-9][0-9]*-[A-Za-z0-9_-]{22})\z",
           ref,
           capture: :all_but_first
         ) do
      nil -> :error
      groups -> {:ok, Enum.join(groups)}
    end
  end

  def result_task(_ref), do: :error

  @doc """
  The key of a subject run's latest result: its latest task (`pending.tasks`) that is no
  review, whose folder is only read, and that ended with a result (completed or
  check_failed): its author's, or its fix's once one ran. A task that ended stuck or
  abandoned left none, so a task run again after it starts from the one before. Nil while
  it has none.
  """
  def latest_result(tasks) do
    tasks
    |> Enum.reverse()
    |> Enum.find_value(fn t ->
      t["task_kind"] != "review" and t["outcome"] in ["completed", "check_failed"] and t["key"]
    end)
  end

  @doc """
  The ref of a subject run's latest result (`latest_result/1`): the one its task fact named
  when its `ended` was recorded (`result_ref` in its run's result): the settled one
  (`settled_ref/1`), or that attempt's own for an `ended` recorded before results were
  settled; a result the run took before results were named so, `refs/atlas/results/<key>`.
  Nil while it has none.
  """
  def latest_result_ref(tasks) do
    with key when is_binary(key) <- latest_result(tasks) do
      recorded = tasks |> Enum.reverse() |> Enum.find(&(&1["key"] == key))
      recorded["result_ref"] || result_ref(key)
    end
  end

  @doc """
  A subject run's latest review that ended with an answer (completed or check_failed), as its
  result keeps it (`verdict`, `findings`): what its fix works on, and what its publication
  shows. Nil while it has none.
  """
  def latest_review(tasks) do
    tasks
    |> Enum.reverse()
    |> Enum.find(
      &(&1["task_kind"] == "review" and &1["outcome"] in ["completed", "check_failed"])
    )
  end

  @doc """
  The permissions a task's work runs with: read-only for a review or a diagnose, on a base
  or on a result (IS-Atlas-20: a subject's review reads its Git checkout and runs bin/check,
  whose build goes to a scratch the Runtime gives it, and writes nothing in it). A subject's
  fix (`input` a repository and the latest result) works in a Git checkout of that result:
  writable.
  """
  def permissions(%{"kind" => kind}) when kind in @read_only, do: "read-only"

  def permissions(%{"input" => %{"repository" => _, "result" => "latest"}}),
    do: "workspace-write"

  def permissions(%{} = spec), do: permissions(spec["kind"])
  def permissions(kind) when kind in @read_only, do: "read-only"
  def permissions(_kind), do: "workspace-write"

  @doc """
  Whether a task's work asks for a Git checkout without a result (`input.checkout`): a
  read-only task on a repository's latest result, a subject's review. A writable task gets
  its checkout from its `result_ref`.
  """
  def checkout?(%{"input" => %{"repository" => _, "result" => "latest"}}, "read-only"), do: true
  def checkout?(_spec, _permissions), do: false

  @doc "Whether `intent` is a version-2 intent Dispatch can offer."
  def intent?(%{"version" => 2, "key" => key, "work" => %{} = work} = intent) do
    text?(key) and text?(intent["created_at"]) and text?(work["title"]) and
      text?(work["instructions"]) and text?(work["profile"]) and text?(work["cost_class"]) and
      base?(get_in(work, ["input", "base"])) and
      get_in(work, ["input", "permissions"]) in ["read-only", "workspace-write"]
  end

  def intent?(_), do: false

  defp base?(%{"base_id" => id, "manifest" => manifest}), do: text?(id) and text?(manifest)
  defp base?(_), do: false

  @doc """
  The `offered_work` of an intent (atom keys, the contract's fields only): `work_key` is
  the task key; `after_check` only with a check, without a timeout (the Runtime's cap).
  """
  def offered_work(%{"key" => key, "work" => work}) do
    input = work["input"]

    offered = %{
      work_key: key,
      title: work["title"],
      instructions: work["instructions"],
      profile: work["profile"],
      cost_class: work["cost_class"],
      input: offered_input(input)
    }

    case work["after_check"] do
      %{"command" => [_ | _] = command} -> Map.put(offered, :after_check, %{command: command})
      _ -> offered
    end
  end

  defp offered_input(input) do
    offered = %{
      base: %{base_id: input["base"]["base_id"], manifest: input["base"]["manifest"]},
      permissions: input["permissions"]
    }

    offered = if ref = input["result_ref"], do: Map.put(offered, :result_ref, ref), else: offered
    if input["checkout"] == true, do: Map.put(offered, :checkout, true), else: offered
  end

  @doc "The lease's input as the task fact keeps it (`input`, JSON): what `get_blob` scopes by."
  def lease_input(%{"work" => %{"input" => input}}), do: JSON.encode!(input)

  @doc "The result ref of a lease input the task fact keeps (`result_ref/3`), or nil."
  def input_result_ref(input) when is_binary(input) do
    case JSON.decode(input) do
      {:ok, %{"result_ref" => ref}} when is_binary(ref) -> ref
      _ -> nil
    end
  end

  def input_result_ref(_input), do: nil

  @doc "The base manifest of a lease input the task fact keeps, or nil."
  def input_manifest(input) when is_binary(input) do
    case JSON.decode(input) do
      {:ok, %{"base" => %{"manifest" => manifest}}} when is_binary(manifest) -> manifest
      _ -> nil
    end
  end

  def input_manifest(_), do: nil

  # -- Reports ---------------------------------------------------------------------------

  @doc "A term as JSON terms: string keys, atoms as strings, nil values and struct tags left out."
  def normal(%DateTime{} = at), do: DateTime.to_iso8601(at)
  def normal(%{__struct__: _} = struct), do: struct |> Map.from_struct() |> normal()

  def normal(map) when is_map(map),
    do: for({k, v} <- map, v != nil, into: %{}, do: {to_string(k), normal(v)})

  def normal(list) when is_list(list), do: Enum.map(list, &normal/1)
  def normal(atom) when is_atom(atom) and atom not in [nil, true, false], do: Atom.to_string(atom)
  def normal(other), do: other

  @doc "A report's state: `\"accepted\"`, `\"refused\"`, `\"started\"`, `\"ended\"`, or nil."
  def state(%{"state" => state}) when state in ~w(accepted refused started ended), do: state
  def state(_), do: nil

  @doc "The sha256 of a report's canonical JSON (keys sorted): how a replay is recognised."
  def digest(report), do: sha256(canonical(report))

  @doc "Canonical JSON: string keys in sorted order, `nil` values and struct tags left out."
  def canonical(term), do: term |> normal() |> encode() |> IO.iodata_to_binary()

  defp encode(map) when is_map(map) do
    pairs =
      map
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {k, v} -> [JSON.encode!(k), ?:, encode(v)] end)

    [?{, Enum.intersperse(pairs, ?,), ?}]
  end

  defp encode(list) when is_list(list),
    do: [?[, Enum.intersperse(Enum.map(list, &encode/1), ?,), ?]]

  defp encode(value), do: JSON.encode!(value)

  @doc """
  Why an `ended` report brings no result (§3.5, Q8, D-0102): `"returned"`; `"interrupted"`
  (any interruption: a Runtime stop, a crash, a restart of its machine); `"check_interrupted"`
  (completed, but its after-check gave no exit status: a stop or restart cut it short);
  `"supervision"` (cancelled after Flow asked for it because the supervisor changed);
  `"restart"` (cancelled after Flow asked for it because the work was running when Flow
  booted: an update or an outage, `AtlasFlow.Dispatch`); or nil when it brings one.
  `cancel_cause` is the lease's `lease_end_cause` when Flow asked for the cancel. A
  result-less ending's work is offered again as a fresh attempt of the same step.
  """
  def result_less(%{"result" => result}, cancel_cause) do
    check = result["check"]
    no_result_cause(result["kind"], check && ending(check), cancel_cause)
  end

  def result_less(_ended, _cancel_cause), do: nil

  @doc """
  Whether a task fact's ending brought no result (§3.5): the same rule as `result_less/2`,
  decided from the stored ending (`result_kind`, `check_ending`), with `lease_end_cause`
  used only to tell a supervision or restart `cancelled` from any other. A cancel request
  alone never makes an ending result-less: an `ended(completed)` after `cancel_requested`
  keeps its result. Delivery, `outcome/2` and Dispatch's grant all decide by this rule.
  """
  def no_result?(values) do
    v = values || %{}
    no_result_cause(v["result_kind"], v["check_ending"], v["lease_end_cause"]) != nil
  end

  defp no_result_cause("returned", _check_ending, _cause), do: "returned"
  defp no_result_cause("interrupted", _check_ending, _cause), do: "interrupted"
  defp no_result_cause("completed", "no_exit_status", _cause), do: "check_interrupted"
  defp no_result_cause("cancelled", _check_ending, "supervision"), do: "supervision"
  defp no_result_cause("cancelled", _check_ending, "restart"), do: "restart"
  defp no_result_cause(_kind, _check_ending, _cause), do: nil

  @doc """
  Whether the task fact's last attempt was an **empty turn** (UC-Atlas-03: a silent turn
  is ended): `"silent"` when its lease ran out unrenewed (`lost` at expiry: its Runtime,
  or the turn on it, went silent; the Runtime fences such a lease itself), `"empty"` when
  it ended `crashed` with no answer and no result, nil otherwise. A lease lost for any
  other cause (a `restart` among them), or an ending without a result by rule
  (`no_result?/1`, every `interrupted` among them), is no empty turn: it is offered again
  as always. Flow starts an empty turn's task once more on a fresh attempt, and the second
  in a row ends it `abandoned` (`AtlasFlow.Activities.Task`); Dispatch grants such a task
  again only for an attempt its run counted (`retried/1`).
  """
  def empty(values) do
    v = values || %{}

    cond do
      v["lease_state"] == "lost" and v["lease_end_cause"] == "expired" ->
        "silent"

      v["lease_state"] == "done" and v["result_kind"] == "crashed" and
          not text?(v["answer"]) ->
        "empty"

      true ->
        nil
    end
  end

  @doc """
  The attempts of an intent's task that ended empty and were started again (the run's
  count, kept in its `pending.task`): a list of attempt numbers, `[]` when none.
  """
  def retried(intent), do: for(n <- List.wrap((intent || %{})["retried"]), is_integer(n), do: n)

  @doc """
  The task fact's result fields of an `ended` report: `result_kind`, `reason`, `answer`
  (at most 8 KB) and the check (`check_exit_status`, `check_ending`, `check_output_tail`).
  Every field is given, nil when the report has none, so a field of an earlier attempt is
  cleared. A change set an older Runtime still reports is not read: results travel over Git.
  """
  def ended_values(%{"result" => result}) do
    check = result["check"]

    %{
      "result_kind" => result["kind"],
      "reason" => result["reason"],
      "answer" => answer(result["answer"]),
      "check_exit_status" => check && check["exit_status"],
      "check_ending" => check && ending(check),
      "check_output_tail" => check && check["output_tail"]
    }
  end

  # How a check ended, when it did not simply exit (§3.5). `no_exit_status`: it did not
  # finish (a cancel, a Runtime stop or a restart cut it short), so the ending is result-less.
  defp ending(check) do
    cond do
      check["timed_out"] == true -> "timed_out"
      is_binary(check["error"]) -> "error: " <> check["error"]
      is_binary(check["signal"]) -> "signal: " <> check["signal"]
      not is_integer(check["exit_status"]) -> "no_exit_status"
      true -> nil
    end
  end

  defp answer(text) when is_binary(text) and byte_size(text) > @answer_bytes,
    do: text |> binary_part(0, @answer_bytes) |> String.chunk(:valid) |> hd()

  defp answer(text) when is_binary(text), do: text
  defp answer(_), do: nil

  @doc """
  The `task_attempt` values of a report (§3.5), no nil values: `state` and, for an
  `ended`, its `result_kind` and the provenance of its last turn (`turn_id`, `provider`,
  `harness`, `harness_version`, `configured_model`, `reported_model`, `machine`, `slot`,
  `started_at`, `ended_at`). There is no `selection_reason`: the contract has none.
  """
  def attempt_values(%{"state" => "refused"}), do: %{"state" => "refused"}
  def attempt_values(%{"state" => "started"}), do: %{"state" => "running"}

  def attempt_values(%{"state" => "ended", "result" => result} = ended) do
    p = List.last(ended["provenance"] || []) || %{}

    Map.take(p, ~w(turn_id provider harness harness_version configured_model reported_model
                   machine slot started_at ended_at))
    |> Map.merge(%{"state" => result["kind"], "result_kind" => result["kind"]})
    |> Map.reject(fn {_, v} -> v in [nil, ""] end)
  end

  # -- Task fact → the run's result ------------------------------------------------------

  @doc """
  The run's result from the task fact Delivery wrote (§3.5; A4 calls it), `checked?` when
  the task has an after-check:

  - `{:result, outcome, detail}` once the lease is done: `completed` (completed, and its
    check, if any, exited 0 with no ending), `check_failed` (completed otherwise), `stuck`
    (refused, or any other kind; `detail["reason"]` says which);
  - `:retry`: the lease ended without a result (`no_result?/1`: returned, any
    interruption, a check that gave no exit status, a `cancelled` after a supervision or
    restart cancel request); the work is offered again as a fresh attempt of the same step;
  - `{:empty, why, attempt}`: attempt `attempt` was an empty turn (`empty/1`, `why`
    `silent` or `empty`); the run decides whether it is started again;
  - `:waiting`: no result yet (no lease, or a live one).
  """
  def outcome(fact, checked?) do
    v = (fact || %{})["values"] || %{}

    cond do
      why = empty(v) ->
        {:empty, why, v["attempt"]}

      v["lease_state"] != "done" ->
        :waiting

      no_result?(v) ->
        :retry

      v["result_kind"] == "refused" ->
        {:result, "stuck", %{"reason" => "refused: #{v["reason"]}", "kind" => "refused"}}

      v["result_kind"] == "completed" ->
        check = check(v)
        {:result, completed(check, checked?), %{"kind" => "completed", "check" => check}}

      true ->
        {:result, "stuck",
         %{"reason" => v["reason"] || v["result_kind"], "kind" => v["result_kind"]}}
    end
  end

  defp check(v) do
    if Map.has_key?(v, "check_exit_status") or Map.has_key?(v, "check_ending"),
      do: %{
        "exit_status" => v["check_exit_status"],
        "ending" => v["check_ending"],
        "tail" => v["check_output_tail"]
      }
  end

  defp completed(_check, false), do: "completed"
  defp completed(nil, true), do: "check_failed"
  defp completed(%{"exit_status" => 0, "ending" => nil}, true), do: "completed"
  defp completed(_check, true), do: "check_failed"

  defp text?(v), do: is_binary(v) and String.trim(v) != ""
  defp sha256(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
end
