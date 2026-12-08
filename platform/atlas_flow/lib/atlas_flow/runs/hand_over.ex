defmodule AtlasFlow.Runs.HandOver do
  @moduledoc """
  The To-Do a hand-over gives the holder it is handed to (work acquisition decision
  2026-11-17, decision 4; M3 S3): nothing runs until the holder picks it up
  themselves. A checked hand-over (`AtlasFlow.Runs.Inputs.supervision/4`) clears the
  run's supervisor and keeps `pending.hand_over`; this module builds the writes that
  give the chosen holder their To-Do, which join the run's pending writes and are sent
  under their stable ids once the run holding them is stored (`AtlasFlow.Runs.Store`).

  Flow names no kind here. What it writes is configured (`config :atlas_flow,
  :hand_over`) and checked against the model's relations when the runs are activated
  (`resolve/3`):

    * `kind`, `id_prefix`, `digits`: the To-Do's kind and its manual ids (`<prefix><n>`,
      `n` at least `digits` long);
    * `assignment`: the component relation from the To-Do to the part that names who it
      is assigned to (made with the To-Do, key from the relation's own template);
    * `assigned_to`: that part's relation to the holder;
    * `context`: the To-Do's relation to what it acts on, the handed-over subject;
    * `inbox`: the To-Do's relation to the one fact whose inbox it is in, found by
      walking the subject's parent relations up to that relation's kind (`inbox/5`);
      each is written only when the model has it from the To-Do's kind;
    * `title`, `instructions` (`{subject}`: the handed-over subject's key, `{from}`: the
      supervisor who handed it over) and `values`, the rest of the create;
    * `closed` and `closed_note` (`field`, `text`): how Flow closes the To-Do it opens for
      a step of a run (`AtlasFlow.Runs.StepToDo`, which takes this same To-Do
      configuration), never a hand-over's.

  Two writes, in order: the To-Do's create, then the link from its part to the holder.
  Flow writes both (`by` Flow: Flow never writes in anyone else's name), and each names its cause:
  the hand-over input and the supervisor who sent it, so Facts' history says truthfully
  who sent each write and why. That the To-Do's own run keeps the holder as its owner is
  the model's owner rule (its assignee), not who wrote the link. Flow never closes a
  hand-over's To-Do.
  """

  @doc """
  The hand-over configuration `config` (a keyword list or map, as configured), checked
  against `relations` (`AtlasFlow.Model` `relations/0`) for `holders` (the kinds a
  supervisor is a fact of): a map the other functions take, or nil when it is not
  configured or the model has no part for it to write (no component relation from the
  kind, or a part whose relation cannot name every holder kind).
  """
  def resolve(nil, _relations, _holders), do: nil

  def resolve(config, relations, holders) when is_list(config) or is_map(config) do
    c = Map.new(config, fn {k, v} -> {to_string(k), v} end)
    part = relations[to_string(c["assignment"])] || %{}
    owner = relations[to_string(c["assigned_to"])] || %{}
    context = relations[to_string(c["context"])] || %{}
    inbox = relations[to_string(c["inbox"])] || %{}

    with kind when is_binary(kind) and kind != "" <- c["kind"],
         prefix when is_binary(prefix) and prefix != "" <- c["id_prefix"],
         %{"key" => template} when is_binary(template) <- part["component"],
         true <- kind in (part["from"] || []),
         [part_kind] <- part["to"],
         true <- part_kind in (owner["from"] || []),
         true <- holders != [] and Enum.all?(holders, &(&1 in (owner["to"] || []))),
         true <- is_binary(c["title"]) and is_binary(c["instructions"]) do
      %{
        "kind" => kind,
        "prefix" => prefix,
        "digits" => c["digits"] || 1,
        "values" => Map.new(c["values"] || %{}, fn {k, v} -> {to_string(k), v} end),
        "closed" => Map.new(c["closed"] || %{}, fn {k, v} -> {to_string(k), v} end),
        "closed_note" => Map.new(c["closed_note"] || %{}, fn {k, v} -> {to_string(k), v} end),
        "title" => c["title"],
        "instructions" => c["instructions"],
        "part" => %{"kind" => part_kind, "key" => template},
        "owner_relation" => to_string(c["assigned_to"]),
        "context" => if(kind in (context["from"] || []), do: to_string(c["context"])),
        "inbox" =>
          case inbox do
            %{"from" => from, "to" => [inbox_kind]} ->
              if kind in from, do: %{"relation" => to_string(c["inbox"]), "kind" => inbox_kind}

            _ ->
              nil
          end
      }
    else
      _ -> nil
    end
  end

  def resolve(_config, _relations, _holders), do: nil

  @doc "The To-Do's key for `number`: the prefix and the number, at least `digits` long."
  def key(spec, number),
    do: spec["prefix"] <> String.pad_leading(Integer.to_string(number), spec["digits"], "0")

  @doc "The first number after every one of `keys` (the To-Dos there are) that is a To-Do id."
  def next_number(spec, keys) do
    pattern = ~r/\A#{Regex.escape(spec["prefix"])}([0-9]+)\z/

    keys
    |> Enum.flat_map(fn key ->
      case is_binary(key) && Regex.run(pattern, key) do
        [_, n] -> [String.to_integer(n)]
        _ -> []
      end
    end)
    |> Enum.max(fn -> 0 end)
    |> Kernel.+(1)
  end

  @doc """
  The key of the fact whose inbox a hand-over's To-Do goes in: the subject `key` of `kind`
  itself when it is of the inbox kind, else the nearest one up its parent relations
  (`parents`: `%{kind => [[relation, parent kind]]}`), at most 8 up, each read with
  `read` (`Talk.read/2`). `{:ok, key}` (`{:ok, nil}` when the model gives a To-Do no
  inbox), `:none` when the subject is in none, or `:unavailable` when a read failed.
  """
  def inbox(%{"inbox" => nil}, _parents, _kind, _key, _read), do: {:ok, nil}

  def inbox(spec, parents, kind, key, read),
    do: up(spec["inbox"]["kind"], parents, kind, key, read, 8)

  defp up(kind, _parents, kind, key, _read, _depth), do: {:ok, key}
  defp up(_target, _parents, _kind, _key, _read, 0), do: :none

  defp up(target, parents, kind, key, read, depth) do
    case read.(kind, %{"key" => key, "plain" => true}) do
      %{"fact" => %{} = fact} ->
        next =
          Enum.find_value(parents[kind] || [], fn [relation, to] ->
            case List.wrap(get_in(fact, ["links", relation])) do
              [parent | _] when is_binary(parent) -> {to, parent}
              _ -> nil
            end
          end)

        case next do
          {to, parent} -> up(target, parents, to, parent, read, depth - 1)
          nil -> :none
        end

      %{"fact" => nil} ->
        :none

      _ ->
        :unavailable
    end
  end

  @doc """
  The writes that give the holder `hand_over["to"]` the To-Do for `run`'s hand-over by
  `from`, numbered `number`, in the inbox `hand_over["inbox"]` (`inbox/5`): the To-Do's
  create, with its context (the run's subject) and inbox, then the link from its part to
  the holder. Each has a stable id, a digest of the run, the input, `"hand_over"` and the
  To-Do's key, so a resend is stored once; each is marked (`"hand_over"`) with the input
  and the number, so a taken number can be replaced (`renumber/5`).
  """
  def writes(spec, run, %{"to" => to, "input" => input} = hand_over, from, number) do
    key = key(spec, number)
    part = String.replace(spec["part"]["key"], "{key}", key)
    inbox = hand_over["inbox"]
    mark = %{"input" => input, "number" => number, "from" => from, "to" => to, "inbox" => inbox}
    cause = cause(input, from)

    links =
      for {relation, target} <- [
            {spec["context"], run["subject_key"]},
            {spec["inbox"] && spec["inbox"]["relation"], inbox}
          ],
          is_binary(relation) and is_binary(target),
          into: %{},
          do: {relation, [target]}

    text =
      &(&1 |> String.replace("{subject}", run["subject_key"]) |> String.replace("{from}", from))

    values =
      Map.merge(spec["values"], %{
        "title" => text.(spec["title"]),
        "instructions" => text.(spec["instructions"])
      })

    create =
      %{"op" => "create", "key" => key, "values" => values, "by" => "flow", "cause" => cause}

    [
      %{
        "id" => AtlasBus.Digest.of_term([run["key"], input, "hand_over", key]),
        "kind" => spec["kind"],
        "hand_over" => Map.put(mark, "write", "create"),
        "content" => if(links == %{}, do: create, else: Map.put(create, "links", links))
      },
      %{
        "id" =>
          AtlasBus.Digest.of_term([run["key"], input, "hand_over", key, spec["owner_relation"]]),
        "kind" => spec["part"]["kind"],
        "hand_over" => Map.put(mark, "write", "owner"),
        "content" => %{
          "op" => "change",
          "key" => part,
          "values" => %{},
          "links" => %{spec["owner_relation"] => [to]},
          "by" => "flow",
          "cause" => cause
        }
      }
    ]
  end

  # Why Flow sends a hand-over's writes: the input of the supervisor who handed it over.
  defp cause(input, from), do: "Flow hand-over: input #{input} by #{from}"

  @doc "Whether `write` is the create of a hand-over's To-Do."
  def create?(write), do: match?(%{"hand_over" => %{"write" => "create"}}, write)

  @doc """
  `writes` with the hand-over To-Do of `input` numbered `number` instead: both of its
  writes are rebuilt, in their place, under the ids of the new key.
  """
  def renumber(spec, run, writes, input, number) do
    case Enum.find(writes, &(create?(&1) and &1["hand_over"]["input"] == input)) do
      nil ->
        writes

      %{"hand_over" => mark} ->
        [create, owner] =
          writes(
            spec,
            run,
            %{"to" => mark["to"], "input" => input, "inbox" => mark["inbox"]},
            mark["from"],
            number
          )

        Enum.map(writes, fn
          %{"hand_over" => %{"input" => ^input, "write" => "create"}} -> create
          %{"hand_over" => %{"input" => ^input, "write" => "owner"}} -> owner
          other -> other
        end)
    end
  end

  @doc """
  What a refused create of a To-Do met at its key (`fact`, as Facts holds it, or nil):
  `:ours` when it is the To-Do this create makes (its answer was lost), `:taken` when
  another fact holds the key, `:unknown` when there is none (the refusal was for
  something else: the create is sent again later). A key Facts holds back after a delete
  (`"reserved"`) is taken without reading it (`AtlasFlow.Runs.Store`).
  """
  def met(_write, nil), do: :unknown

  def met(%{"content" => %{"values" => values}}, %{} = fact) do
    if Enum.all?(values, fn {f, v} -> (fact["values"] || %{})[f] == v end),
      do: :ours,
      else: :taken
  end

  @doc "Whether `writes` hold the To-Do of the hand-over of `input`."
  def holds?(writes, input),
    do: Enum.any?(writes, &(create?(&1) and &1["hand_over"]["input"] == input))
end
