defmodule AtlasControl.Pages.Kinds do
  @moduledoc false

  require AtlasControl.Blocks, as: Blocks

  alias AtlasControl.Pages.Values

  @doc """
  The kinds whose ids have no prefix (made from a name, say). A key no prefix claims is of
  one of them; when there are several, Control asks Facts which one has it.
  """
  def unprefixed_kinds(m), do: for(k <- kinds(m), k.id.prefixes == [], do: k.name)

  @doc "The kind whose id prefix `key` has (the longest wins), or nil (`AtlasControl.Pages.resolve/2`)."
  def kind_of_key(m, key) do
    matches =
      for k <- kinds(m),
          prefix <- k.id.prefixes,
          String.starts_with?(key, prefix),
          do: {String.length(prefix), k.name}

    case matches |> Enum.uniq() |> Enum.sort(:desc) do
      [{longest, kind} | rest] ->
        if Enum.any?(rest, fn {length, other} -> length == longest and other != kind end),
          do: nil,
          else: kind

      # A key no prefix claims belongs to the one kind without a prefix, if there is one.
      [] ->
        case unprefixed_kinds(m) do
          [kind] -> kind
          _ -> nil
        end
    end
  end

  # The model's kinds, sorted by name; one kind, or nil; one relation, or nil.
  @doc false
  def kinds(m), do: m.kinds |> Map.values() |> Enum.sort_by(& &1.name)

  @doc false
  def kind(m, kind), do: is_binary(kind) && Map.get(m.kinds, kind)

  @doc false
  def rel(m, relation), do: is_binary(relation) && Map.get(m.relations, relation)

  @doc false
  def relations(m), do: m.relations |> Map.values() |> Enum.sort_by(& &1.name)

  @doc "Whether the model has `kind`."
  def kind?(m, kind), do: is_map(kind(m, kind))

  @doc """
  The icon the model names for `kind`, a semantic name (`scales`, `checklist`) a client draws
  as it likes; nil when the model names none, or has no such kind. One kind has one icon
  everywhere: on its rows, on its page's header and on its tab or group.
  """
  def kind_icon(m, kind) do
    case kind(m, kind) do
      %{} = k -> Map.get(k, :icon)
      _ -> nil
    end
  end

  @doc """
  The relations by which a fact of `kind` belongs to a parent: those that start at the
  kind and the model marks as `parent` (at most one), sorted. A change form offers each,
  to move the fact. An association is never one.
  """
  def parent_relations(m, kind) do
    case kind(m, kind) do
      %{} = k -> for r <- k.relations, r.parent, do: r.name
      _ -> []
    end
  end

  @doc "The associations that start at `kind`: its other relations."
  def associations(m, kind) do
    case kind(m, kind) do
      %{} = k -> for r <- k.relations, not r.parent, do: r
      _ -> []
    end
  end

  @doc """
  Whether a client that is `by` may set `relation`: an association, unless the model
  says only a migration or a connector sets it (`set_by`), and `by` is not that.
  """
  def settable_relation?(m, relation, by \\ nil) do
    case rel(m, relation) do
      %{} = r -> not r.parent and (r.set_by == nil or by in r.set_by)
      _ -> false
    end
  end

  @doc """
  The relations whose facts point at `kind`, from one kind each: `[{relation, from kind,
  relation}]`. A fact's page lists those facts; under a parent relation it can add one.
  """
  def child_relations(m, kind) do
    # A relation from several kinds (what is assigned to someone, say) is one list per kind.
    for r <- relations(m), kind in r.to, from <- r.from, do: {r.name, from, r}
  end

  # The id of a related list on a page; one per kind for a relation from several.
  @doc false
  def list_id(relation, from, %{from: [_, _ | _]}), do: "list:#{relation}:#{from}"

  def list_id(relation, _from, _r), do: "list:" <> relation

  # The component relations of `kind` (as `components/2`) whose kind's work Facts presents.
  @doc false
  def presented_components(m, kind) do
    for {_relation, part_kind, _component} = c <- components(m, kind),
        match?(%{presented: true}, kind(m, part_kind)),
        do: c
  end

  # What a list row of `kind` counts: `[%{relation, from, text}]`, one per kind the
  # relation starts at.
  @doc false
  def counts(m, kind) do
    case kind(m, kind) do
      %{} = k -> k.counts
      _ -> []
    end
  end

  @doc """
  The component relations that start at `kind`: the one fact each points at is made and
  deleted with the fact (its Assignment), and the fact's page shows its fields and
  associations as the fact's own. `[{relation, kind, component}]`.
  """
  def components(m, kind) do
    case kind(m, kind) do
      %{} = k ->
        for r <- k.relations,
            %{"key" => _} = component <- [r.component],
            [to] <- [r.to],
            do: {r.name, to, component}

      _ ->
        []
    end
  end

  # The kinds whose facts a fact of `kind` is made and deleted with, as their component.
  @doc false
  def made_with(m, kind) do
    for r <- relations(m),
        is_map(r.component),
        r.to == [kind],
        from <- r.from,
        uniq: true,
        do: from
  end

  @doc "The key of the component a fact with `key` has, as `component` makes it."
  def part_key(%{"key" => template}, key), do: String.replace(template, "{key}", key)

  @doc """
  Where an association of `kind` is set: on the fact itself, or, when it starts at the kind
  of one of its components and not at `kind`, on that component: `{kind, key}`.
  """
  def link_holder(m, kind, key, relation) do
    from = (rel(m, relation) || %{from: []}).from

    found =
      if kind in from,
        do: nil,
        else:
          Enum.find_value(components(m, kind), fn {_rel, part_kind, component} ->
            if part_kind in from, do: {part_kind, part_key(component, key)}
          end)

    found || {kind, key}
  end

  @doc """
  The fields that name the fact that caused them (`cause`: the title of the list):
  `[{kind, field, title}]`. An item page lists the facts whose such field holds its key.
  """
  def cause_fields(m) do
    for k <- kinds(m),
        f <- Enum.sort_by(k.fields, & &1.name),
        f.cause != nil,
        do: {k.name, f.name, f.cause}
  end

  def top_kinds(m), do: for(k <- kinds(m), k.top, do: k.name)

  # A relation a route names that the model does not have: nothing to set or show.
  @doc false
  def missing_relation(relation),
    do: %{
      name: relation,
      label: relation,
      from: [],
      to: [],
      one: false,
      parent: false,
      set_by: nil,
      only_target: nil,
      set: nil,
      remove: nil,
      change: nil,
      requires_completed_children: nil
    }

  # A kind a relation names that the model does not have: named by its own name.
  @doc false
  def unknown_kind(kind),
    do: %{
      name: kind,
      label: Values.humanize(kind),
      plural: Values.humanize(kind <> "s"),
      primary: nil,
      id: %{from: nil},
      fields: [],
      newest_first: false,
      progress: nil,
      late: nil,
      hidden: []
    }

  # The kinds a fact of `kind` may be delegated to (a Delegate's other one).
  @doc false
  def delegate_kinds(m, kind), do: Map.get(kind(m, kind) || %{}, :delegate_kinds, [])

  @doc false
  def field(k, name), do: Enum.find(k.fields, &(&1.name == name))

  @doc """
  The fields a change from the form of the kind `k` is made over (the model's `guard`):
  Facts stores it only while they still have the values the form was read with.
  """
  def guards(nil), do: []

  def guards(k), do: for(f <- k.fields, f.guard, do: f.name)

  @doc "The kind as pages show it (`AtlasControl.Model.kinds/0`), or nil."
  def kind_view(m, kind), do: kind(m, kind) || nil

  @doc false
  def parent_of(m, relation),
    do: (rel(m, relation) || missing_relation(relation)).to |> Enum.join(" or ")
end
