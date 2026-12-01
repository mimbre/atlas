defmodule AtlasControl.Pages.RelatedLists do
  @moduledoc false

  require AtlasControl.Blocks, as: Blocks

  alias AtlasControl.Pages.Kinds
  alias AtlasControl.Pages.Values

  # A page with more than one related list: the first creates with c, the others with
  # these (a and r are kept for Accept and Reopen).
  @more_create_keys ~w(s x z)

  # Routes

  # The key that creates a fact in each related list, in order; a list of the facts that
  # point at this one through an association creates nothing (nil).
  @doc false
  def create_keys(m, kind) do
    {keys, _} =
      Enum.map_reduce(
        Kinds.child_relations(m, kind),
        [AtlasControl.Pages.key_of(:create) | @more_create_keys],
        fn {_, _, r}, free ->
          case {r.parent, free} do
            {true, [key | rest]} -> {key, rest}
            _ -> {nil, free}
          end
        end
      )

    keys
  end

  # A judged list (its owner decides on what is under it) says what each fact is about:
  # its label, then the first line of its first text of several lines. Each row says where
  # it stands for the viewer `by` as far as the fact itself says (`Values.status/4`).
  @doc false
  def child_list(m, {_relation, from, r}, answer, judged, by) do
    from_k = Kinds.kind(m, from) || Kinds.unknown_kind(from)
    title = String.capitalize(r.inverse_label || from_k.plural)

    # One list per kind for a relation from several: the kind says which.
    title = if length(r.from) > 1, do: "#{title}: #{from_k.plural}", else: title

    rows =
      case answer do
        %{"facts" => facts} ->
          facts
          |> Values.sort_facts(from_k)
          |> Enum.map(fn fact ->
            {tone, since} = Values.status(fact, [fact], by)

            Blocks.row(
              id: fact["key"],
              label: if(judged, do: Values.about(from_k, fact), else: Values.label(from_k, fact)),
              detail: Values.detail(from_k, fact),
              kind: from_k && from_k.label,
              icon: Kinds.kind_icon(m, from),
              to: AtlasControl.Pages.path({:item, from, fact["key"]}),
              links: links(from_k, fact),
              tone: tone,
              since: since
            )
          end)

        _ ->
          []
      end

    empty =
      case answer do
        %{"error" => error} -> "#{error}."
        _ -> "No #{String.downcase(title)} yet."
      end

    {title, Blocks.list(rows: rows, empty: empty)}
  end

  # The facts whose cause field holds this fact's key, one list per such field; only those
  # with rows. They follow the related lists in the references part.
  @doc false
  def cause_lists(m, key, answers, by) do
    for {{from, name, title}, %{"facts" => facts}} <- Enum.zip(Kinds.cause_fields(m), answers),
        naming = Enum.filter(facts, &(Values.to_text(&1["values"][name]) == key)),
        naming != [] do
      from_k = Kinds.kind(m, from)

      rows =
        for fact <- Values.sort_facts(naming, from_k) do
          {tone, since} = Values.status(fact, [fact], by)

          Blocks.row(
            id: fact["key"],
            label: Values.label(from_k, fact),
            detail: Values.detail(from_k, fact),
            kind: from_k && from_k.label,
            icon: Kinds.kind_icon(m, from),
            to: AtlasControl.Pages.path({:item, from, fact["key"]}),
            tone: tone,
            since: since
          )
        end

      {"cause:#{from}:#{name}", {title, Blocks.list(rows: rows)}}
    end
  end

  # The facts this one belongs under: `[{label, keys}]`.
  @doc false
  def parents(m, kind, fact) do
    for r <- Kinds.relations(m),
        r.parent,
        kind in r.from,
        keys = get_in(fact, ["links", r.name]) || [],
        keys != [],
        do: {String.capitalize(r.label), keys}
  end

  # Its associations, each with the fact that set it (since, by, cause) when Facts knows
  # it. One that was removed shows as removed while that is the latest fact about it.
  @doc false
  def linked(m, kind, fact) do
    for r <- Kinds.associations(m, kind),
        not is_map(r.component),
        keys = get_in(fact, ["links", r.name]) || [],
        origin = [get_in(fact, ["origins", r.name])],
        keys != [] or origin != [nil] do
      origin = hd(origin)

      Blocks.pair(
        label: String.capitalize(r.label),
        value: if(keys == [], do: "—", else: Enum.join(keys, ", ")),
        origin:
          origin &&
            Blocks.origin(since: origin["since"], by: origin["by"], cause: origin["cause"])
      )
    end
  end

  # The facts this one points at, as lists to open them from: `[{id, {title, list}}]`.
  @doc false
  def parent_lists(m, kind, fact, related, by) do
    for r <- Kinds.relations(m),
        kind in r.from,
        r.to != [],
        keys = get_in(fact, ["links", r.name]) || [],
        keys != [] do
      # A relation that points at several kinds: Facts says which kind each key is.
      kind_of = fn key ->
        case r.to do
          [to] -> to
          _ -> get_in(fact, ["link_kinds", r.name, key])
        end
      end

      rows =
        for key <- Enum.sort_by(keys, &Values.key_order/1), to = kind_of.(key), to != nil do
          parent_row(m, to, key, related[{to, key}], by)
        end

      {"parent:" <> r.name, {String.capitalize(r.label), Blocks.list(rows: rows)}}
    end
  end

  @doc false
  def related_targets(answers) do
    for answer <- answers,
        target <- answer["related"] || [],
        into: %{},
        do: {{target["kind"], target["key"]}, target["answer"]}
  end

  defp parent_row(m, to, key, target, by) do
    to_kind = Kinds.kind(m, to) || Kinds.unknown_kind(to)
    fact = if is_map(target), do: target["fact"]
    {tone, since} = if is_map(fact), do: Values.status(fact, [fact], by), else: {nil, nil}

    Blocks.row(
      id: key,
      label: if(is_map(fact), do: Values.label(to_kind, fact), else: Values.singular(m, to)),
      detail: parent_detail(to_kind, fact, target),
      kind: Values.singular(m, to),
      icon: Kinds.kind_icon(m, to),
      to: AtlasControl.Pages.path({:item, to, key}),
      tone: tone,
      since: since || if(is_map(target), do: target["work_since"])
    )
  end

  defp parent_detail(k, %{} = fact, target),
    do: Values.join_detail(Values.detail(k, fact), if(is_map(target), do: target["work_error"]))

  defp parent_detail(_k, _fact, %{"error" => error}) when is_binary(error), do: error

  defp parent_detail(_k, _fact, %{"fact" => nil}), do: "Not found"

  defp parent_detail(_k, _fact, _target), do: nil

  # The fact's web address, opened outside the client: its first field the model marks as
  # a URL, when it has a value. A client opens only http and https, and Control offers
  # nothing else. Nil when there is none.
  @doc false
  def links(k, fact) do
    urls =
      for f <- k.fields,
          f.url,
          value = fact["values"][f.name],
          is_binary(value) and String.match?(value, ~r{^https?://\S+$}i),
          do: value

    case urls do
      [url | _] -> [Blocks.link(label: "Open in browser", key: "o", url: url)]
      [] -> nil
    end
  end
end
