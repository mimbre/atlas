defmodule AtlasFlow.WorkSource.Leases do
  @moduledoc """
  The task fact as the work source's lease record (plan m3 §2.3, §3.3): reading it by
  lease, and the fenced write every lease change goes through.

  **Lease id.** `<task key>~<attempt>~<22 base64url characters of 16 random bytes>`:
  opaque to the Runtime, unguessable, and it names its task fact without an index (a task
  key never holds `~`).

  **Fenced write (§2.3).** A change that must hold only while lease `L` is current:

  - sets `lease_id: L` (unchanged, or the new lease at a grant) with its other fields;
  - sends the `version` it read, and `was` with every field and link it sets at its read
    value, so Facts applies it on a later version only when none of them changed meanwhile;
  - for Delivery's writes, also sets `lease_state` (unchanged or new), so a Dispatch
    `expired` or `lost` write in between refuses it.

  On a refusal the writer reads the fact again and decides again, at most 3 times
  (`update/3`).

  **Fenced lease (§3.2).** A lease is fenced for a caller when the fact's `lease_id` is not
  the request's, its `runtime` is not the caller's, or its `lease_state` is `expired` or
  `lost`.

  **Result writer (IS-Atlas-116).** Only a Runtime that holds a task's live lease writes the
  result ref its input names, and how (`result_write/5`), for Code's Git endpoint.

  **Capability.** A lease Dispatch granted with a capability (`AtlasFlow.WorkSource.Capability`)
  keeps its digest in `lease_proof`: its reports and result writes count only with it
  (`held?/4`, `result_write/5`). One granted without (an older Runtime's, or before
  capabilities) has none, and the bearer token alone holds it, as before.

  Every function here talks to Facts from the calling process, which must be attached to
  the Bus.
  """

  alias AtlasFlow.Talk
  alias AtlasFlow.WorkSource.{Capability, Translate}

  @task "task"
  @attempt "task_attempt"
  @tries 3
  @fenced_states ~w(expired lost)
  # A Runtime pushes its result before it reports `ended` (`done`), cancelled or not.
  @writing_states ~w(accepted started cancel_requested)

  @doc "The kind of the facts leases are kept on."
  def task_kind, do: @task

  @doc "The kind of the attempt records."
  def attempt_kind, do: @attempt

  @doc "A new lease id for attempt `attempt` of the task `task_key`."
  @spec new_id(String.t(), pos_integer()) :: String.t()
  def new_id(task_key, attempt) when is_binary(task_key) and is_integer(attempt) do
    random = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    Enum.join([task_key, attempt, random], "~")
  end

  @doc "The task key and attempt a lease id names: `{:ok, task_key, attempt}` or `:error`."
  @spec parse(term()) :: {:ok, String.t(), pos_integer()} | :error
  def parse(lease_id) when is_binary(lease_id) do
    with [task_key, attempt, random] when task_key != "" and byte_size(random) == 22 <-
           String.split(lease_id, "~"),
         {n, ""} when n > 0 <- Integer.parse(attempt) do
      {:ok, task_key, n}
    else
      _ -> :error
    end
  end

  def parse(_), do: :error

  @doc "The task fact (`{:ok, fact}`, `{:ok, nil}` when there is none) or `{:error, why}`."
  @spec read(String.t()) :: {:ok, map() | nil} | {:error, term()}
  def read(task_key) do
    case Talk.read(@task, %{"key" => task_key, "plain" => true}) do
      %{"fact" => %{"values" => values} = fact} when is_map(values) -> {:ok, fact}
      %{"fact" => nil} -> {:ok, nil}
      other -> {:error, {:unreadable, task_key, other}}
    end
  end

  @doc "Every task fact, or `{:error, why}`."
  @spec all() :: {:ok, [map()]} | {:error, term()}
  def all do
    case Talk.read(@task, %{"plain" => true}) do
      %{"facts" => facts} when is_list(facts) -> {:ok, facts}
      other -> {:error, {:unreadable, @task, other}}
    end
  end

  @doc "A value of the fact (nil when absent)."
  def value(nil, _field), do: nil
  def value(fact, field), do: (fact["values"] || %{})[field]

  @doc "The keys the fact links through `relation` (`[]` when none)."
  def links(nil, _relation), do: []
  def links(fact, relation), do: List.wrap((fact["links"] || %{})[relation])

  @doc """
  Whether lease `lease_id` is fenced for the Runtime `runtime_id` on `fact` (§3.2): no
  fact, another lease, another Runtime, or `lease_state` expired or lost.
  """
  @spec fenced?(map() | nil, String.t(), String.t()) :: boolean()
  def fenced?(nil, _lease_id, _runtime_id), do: true

  def fenced?(fact, lease_id, runtime_id) do
    value(fact, "lease_id") != lease_id or value(fact, "runtime") != runtime_id or
      value(fact, "lease_state") in @fenced_states
  end

  @doc """
  Whether the Runtime `runtime_id` holds lease `lease_id` on `fact` with `capability` (the
  one its request presented, or nil): the lease is not fenced for it (`fenced?/3`) and, when
  Dispatch granted it with a capability (`lease_proof`), `capability` is that one.
  """
  @spec held?(map() | nil, String.t(), String.t(), String.t() | nil) :: boolean()
  def held?(fact, lease_id, runtime_id, capability) do
    not fenced?(fact, lease_id, runtime_id) and
      Capability.admits?(value(fact, "lease_proof"), capability)
  end

  @doc """
  How the Runtime `runtime_id`, presenting `capability` (or nil), may now write `ref` on the
  base `base_id`, for Code's Git endpoint: only when it holds the live lease on `fact` whose
  input names `ref` as its result, on that base: the fact's `runtime` is it, its
  `lease_state` one the Runtime pushes its result in (`accepted`, `started`,
  `cancel_requested`: never `offered`, `done`, `expired` or `lost`), its `base_id` is
  `base_id`, its input's `result_ref` is `ref`, and `capability` is the lease's when it was
  granted with one (`lease_proof`). Then:

  - `:create` for that lease's own ref (`Translate.lease_ref/1` of the fact's `lease_id`):
    it is created once, and holds that commit (Code takes it again only re-dated);
  - `:update` for the legacy `refs/atlas/results/<key>` (`Translate.result_ref/1`), which
    only a lease Dispatch granted before leases had refs of their own names: as before
    then, it may be created or moved while that lease is live, never deleted. No lease
    granted since names it, so these end with the leases that hold them. What its `ended`
    recorded is settled then (`AtlasFlow.Delivery`), so a move applied later is never read.

  `nil` otherwise.
  """
  @spec result_write(map() | nil, String.t(), String.t(), String.t(), String.t() | nil) ::
          :create | :update | nil
  def result_write(nil, _runtime_id, _base_id, _ref, _capability), do: nil

  def result_write(fact, runtime_id, base_id, ref, capability) do
    if value(fact, "runtime") == runtime_id and value(fact, "lease_state") in @writing_states and
         value(fact, "base_id") == base_id and
         Translate.input_result_ref(value(fact, "input")) == ref and
         Capability.admits?(value(fact, "lease_proof"), capability),
       do: write_mode(value(fact, "lease_id"), ref)
  end

  defp write_mode(_lease_id, "refs/atlas/results/" <> _legacy), do: :update

  defp write_mode(lease_id, ref) do
    if parse(lease_id) != :error and ref == Translate.lease_ref(lease_id), do: :create
  end

  @doc """
  The fenced change of `fact` (§2.3): `values` and `links` with `lease_id` (the fact's own
  unless `values` names a new one), the read `version` and `was` for every field and link
  it sets.
  """
  @spec change(map(), map(), map(), String.t()) :: map()
  def change(fact, values, links \\ %{}, by \\ "flow") do
    values = Map.put_new(values, "lease_id", value(fact, "lease_id"))

    was =
      Map.merge(
        Map.new(Map.keys(values), &{&1, value(fact, &1)}),
        Map.new(Map.keys(links), &{&1, links(fact, &1)})
      )

    content = %{
      "op" => "change",
      "key" => fact["key"],
      "values" => values,
      "version" => fact["version"],
      "was" => was,
      "by" => by
    }

    if links == %{}, do: content, else: Map.put(content, "links", links)
  end

  @doc """
  Reads the task fact and lets `decide` answer on it, writing what it asks, at most 3
  times. `decide.(fact)` answers `{:write, values, links, reply}` (a fenced change of the
  fact read; `reply` once it is stored, or `reply.()` when it is a function) or `{:reply,
  reply}` (no write). A refused or unanswered write is read and decided again; after the
  last try the answer is `{:error, :fence_contended}`.
  """
  def update(task_key, decide, by \\ "flow"), do: update(task_key, decide, by, @tries)

  defp update(_task_key, _decide, _by, 0), do: {:error, :fence_contended}

  defp update(task_key, decide, by, tries) do
    with {:ok, fact} <- read(task_key) do
      case decide.(fact) do
        {:write, values, links, reply} ->
          case Talk.put(@task, change(fact, values, links, by)) do
            {:stored, _} -> if is_function(reply, 0), do: reply.(), else: reply
            _refused_or_lost -> update(task_key, decide, by, tries - 1)
          end

        {:reply, reply} ->
          reply
      end
    end
  end
end
