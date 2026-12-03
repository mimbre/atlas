defmodule AtlasControl.Pages.Panel do
  @moduledoc false

  require AtlasControl.Blocks, as: Blocks

  alias AtlasControl.Pages.Decision
  alias AtlasControl.Pages.Kinds
  alias AtlasControl.Pages.Supervision
  alias AtlasControl.Pages.Todo
  alias AtlasControl.Pages.Values

  @doc false
  def readable_panel_blocks({nil, m}, kind, key, fact, todo, panel, related, next),
    do: page_panel_blocks(m, kind, key, fact, todo, panel, related, next)

  def readable_panel_blocks({_problem, _m}, _kind, _key, _fact, _todo, _panel, _related, next),
    do: {[], next}

  defp page_panel_blocks(m, kind, key, fact, todo, %{"choose" => true} = panel, related, next) do
    blocks =
      stuck_blocks(m, kind, key, fact, todo, panel, related, next)
      |> Enum.map(fn
        {"header", block} -> {"decision-header", block}
        other -> other
      end)

    {blocks, []}
  end

  defp page_panel_blocks(m, kind, key, fact, todo, %{} = panel, related, next) do
    {block, _listed} = panel_block(m, kind, key, fact, todo, panel, related)
    keys = for answer <- block["props"]["answers"] || [], do: answer["key"]
    {[{"panel", block}], Enum.reject(next, &(&1["key"] in keys))}
  end

  defp page_panel_blocks(_m, _kind, _key, _fact, _todo, nil, _related, next), do: {[], next}

  # Stuck work, as the model's `panel` with `choose` declares it: its title as the
  # question, its byline, what went wrong (its `box`), then each answer as an option, the
  # first recommended, with what it does (`details`); its `actions` (the agent's log) go
  # with the page's other answers.
  @doc false
  def stuck_blocks(m, kind, key, fact, todo, spec, related, others) do
    k = Kinds.kind(m, kind) || Kinds.unknown_kind(kind)

    records =
      for {name, r} <- spec["records"] || %{}, into: %{} do
        {name, latest_record(m, related, r)}
      end

    scope = %{m: m, k: k, key: key, fact: fact, records: records}
    clauses = byline(scope, spec["byline"] || [], todo)
    details = spec["details"] || %{}
    keys = Enum.map(others, & &1["key"])

    options =
      todo.answers
      |> Enum.filter(&(&1.key in keys))
      |> Enum.with_index()
      |> Enum.map(fn {a, i} ->
        detail = details[a.key] || Map.get(a, :details)

        %{
          text: a.label,
          recommended: i == 0,
          answer: a,
          fields:
            if(detail,
              do: [
                Blocks.pair(label: if(a.note, do: "Details", else: "Consequences"), value: detail)
              ],
              else: []
            )
        }
      end)

    byline =
      case clauses do
        [] ->
          []

        _ ->
          text = Enum.map_join(clauses, " · ", & &1["text"])
          since = Enum.find_value(clauses, & &1["since"])
          [{"why", Blocks.text(text: text, since: since)}]
      end

    failure =
      case panel_box(scope, spec["box"]) do
        nil ->
          []

        box ->
          [{"failure", Blocks.text(label: box["title"], text: box["text"], role: box["tone"])}]
      end

    Decision.decision_blocks(
      [
        {"header",
         Blocks.header(
           eyebrow: spec["heading"],
           key: key,
           title: template(scope, spec["title"] || "") || "—"
         )}
      ] ++ byline ++ failure,
      options,
      panel_actions(scope, spec["actions"] || []) ++ others,
      todo
    )
  end

  # -- The panel its owner decides in --------------------------------------------------
  #
  # The model's `panel` for the state the work is in (`todo.panel`, as written) says what
  # the panel shows, in names of the kind's fields and relations; every word is the
  # model's or a fact's. Its texts are templates: `{name}` is the fact's key (`key`), one
  # of its fields (shown as the page shows it), the keys it links to through a relation,
  # or a record (`records`: the latest fact of a relation pointing at it, by key, with
  # `where` values): its key, or `{record.field}` its field. `{name|number}` keeps the
  # trailing number of a value, `{name|line}` the first line of a text. A text whose
  # values are not all there is not shown: a byline part is left out, anything else is
  # "—". `{panel block, ids of the lists it shows the items of}`.
  @doc false
  def panel_block(m, kind, key, fact, todo, spec, related) do
    k = Kinds.kind(m, kind) || Kinds.unknown_kind(kind)

    records =
      for {name, r} <- spec["records"] || %{}, into: %{} do
        {name, latest_record(m, related, r)}
      end

    scope = %{m: m, k: k, key: key, fact: fact, records: records}
    {items, aside, listed} = panel_items(m, spec["items"], related)

    block =
      Blocks.panel(
        heading: spec["heading"] || "",
        title: template(scope, spec["title"] || "") || "—",
        key: key,
        aside: aside,
        byline: byline(scope, spec["byline"] || [], todo),
        items: items,
        checks: for(c <- spec["checks"] || [], do: check(scope, c)),
        box: panel_box(scope, spec["box"]),
        answers: panel_answers(kind, key, todo),
        actions: panel_actions(scope, spec["actions"] || []),
        links: panel_links(scope, spec["links"] || [])
      )

    {block, listed}
  end

  # The latest fact (by key, its numbers compared as numbers) of the relation `r` names
  # that points at the fact, of those whose values `where` gives: `{kind, fact}` or nil.
  defp latest_record(m, related, r) do
    where = r["where"] || %{}

    related
    |> Enum.filter(fn {{relation, _from, _r}, _} -> relation == r["relation"] end)
    |> Enum.flat_map(fn {{_relation, from, _r}, answer} ->
      for fact <- answer["facts"] || [],
          Enum.all?(where, fn {field, value} ->
            Values.to_text(fact["values"][field]) in Enum.map(List.wrap(value), &Values.to_text/1)
          end),
          do: {from, fact}
    end)
    |> Enum.max_by(fn {_from, fact} -> natural(fact["key"]) end, fn -> nil end)
    |> case do
      nil -> nil
      {from, fact} -> {Kinds.kind(m, from) || Kinds.unknown_kind(from), fact}
    end
  end

  defp natural(key),
    do:
      for(
        part <- Regex.split(~r/(\d+)/, key || "", include_captures: true, trim: true),
        do: if(part =~ ~r/^\d+$/, do: {0, String.to_integer(part)}, else: {1, part})
      )

  # The items under the fact through `relation` (in `order`, those without one last), each
  # with its details; how many there are, in the model's words (`count: [one, many]`).
  defp panel_items(_m, nil, _related), do: {nil, nil, []}

  defp panel_items(m, spec, related) do
    found =
      for {{relation, from, r}, answer} <- related, relation == spec["relation"] do
        {Kinds.list_id(relation, from, r), from, answer["facts"] || []}
      end

    field = spec["order"]

    facts =
      for({_id, from, facts} <- found, fact <- facts, do: {from, fact})
      |> Enum.sort_by(fn {_from, fact} ->
        case step(fact, field) do
          nil -> {1, 0, natural(fact["key"])}
          n -> {0, n, natural(fact["key"])}
        end
      end)

    items =
      Enum.map(facts, fn {from, fact} ->
        item_k = Kinds.kind(m, from) || Kinds.unknown_kind(from)
        before = lower(facts, step(fact, field), field)

        Blocks.panel_item(
          key: fact["key"],
          label: Values.label(item_k, fact),
          to: AtlasControl.Pages.path({:item, from, fact["key"]}),
          details: for(d <- spec["details"] || [], do: item_detail(d, fact, before))
        )
      end)

    aside =
      case spec["count"] do
        [one, many] -> "#{length(items)} #{if length(items) == 1, do: one, else: many}"
        _ -> nil
      end

    {items, aside, for({id, _from, _facts} <- found, do: id)}
  end

  # An item's step: its `order` field as a whole number, or nil.
  defp step(fact, field) do
    case Integer.parse(Values.to_text(fact["values"][field])) do
      {n, ""} -> n
      _ -> nil
    end
  end

  # The keys of the items at a lower step than `own`, which an item at `own` waits for.
  defp lower(_facts, nil, _field), do: []

  defp lower(facts, own, field),
    do: for({_from, f} <- facts, n when is_integer(n) <- [step(f, field)], n < own, do: f["key"])

  # One detail of an item: the part of a field before or after a marker (all of it
  # without either), or (`earlier`) the items with a lower `order`, which it waits for.
  defp item_detail(%{"earlier" => true} = d, _fact, before),
    do: Blocks.pair(label: d["label"], value: Values.dash(Enum.join(before, ", ")))

  defp item_detail(d, fact, _before) do
    text = Values.to_text(fact["values"][d["field"]])

    value =
      case {d["before"], d["after"]} do
        {marker, _} when is_binary(marker) -> text |> String.split(marker, parts: 2) |> hd()
        {_, marker} when is_binary(marker) -> Enum.at(String.split(text, marker, parts: 2), 1)
        _ -> text
      end

    Blocks.pair(label: d["label"], value: Values.dash(String.trim(value || "")))
  end

  # Each part of the byline that has its values; an `age` part says since when the work
  # has been its owner's.
  defp byline(scope, parts, todo) do
    for part <- parts, clause = byline_part(scope, part, todo), clause != nil, do: clause
  end

  defp byline_part(_scope, %{"age" => text}, todo) do
    if since = todo.why.since, do: Blocks.clause(text: text, since: since)
  end

  defp byline_part(scope, text, _todo) when is_binary(text) do
    if shown = template(scope, text), do: Blocks.clause(text: shown)
  end

  defp check(scope, c) do
    state = c["state"] || %{}
    value = Values.to_text(raw(scope, state["field"]))

    found =
      Enum.find(~w(success error pending), fn s ->
        value != "" and value in Enum.map(List.wrap(state[s]), &Values.to_text/1)
      end)

    Blocks.check(
      label: c["label"],
      state: found || "none",
      text: template(scope, c["text"] || "") || "—"
    )
  end

  defp panel_box(_scope, nil), do: nil

  defp panel_box(scope, box) do
    text = String.trim(Values.to_text(raw(scope, box["field"])))
    text = if text in Enum.map(box["empty"] || [], &Values.to_text/1), do: "", else: text
    Blocks.box(title: box["title"], text: Values.dash(text), tone: box["tone"])
  end

  # The answers, as the page's actions of the same keys (`AnswerPage.answer_actions/3`) give them.
  defp panel_answers(kind, key, todo) do
    answers =
      Enum.filter(todo.answers, &(&1.change or is_binary(&1.set) or is_binary(&1.remove)))

    weights = Todo.with_main(Enum.map(answers, &(&1[:weight] || "other")), true)

    for {a, weight} <- Enum.zip(answers, weights) do
      name = Map.get(a, :name) || a.key

      to =
        cond do
          a.change -> AtlasControl.Pages.path({:answer, kind, key, name})
          is_binary(a.set) -> AtlasControl.Pages.path({:set, kind, key, a.set})
          true -> AtlasControl.Pages.path({:remove, kind, key, a.remove})
        end

      Blocks.panel_answer(
        label: a.label,
        key: a.key,
        to: to,
        submit_to:
          if((a.change and a[:name]) && !a.note,
            do: AtlasControl.Pages.call_to({:answer, kind, key, name})
          ),
        note: if(a.note, do: true),
        weight: weight,
        button: Supervision.button(a.label),
        help: Map.get(a, :help) || a.label
      )
    end
  end

  defp panel_actions(scope, actions) do
    for a <- actions, {record_k, fact} <- [scope.records[a["record"]]] do
      Blocks.action(
        label: a["label"],
        key: a["key"],
        to: AtlasControl.Pages.path({:item, record_k.name, fact["key"]}),
        button: Supervision.button(a["label"]),
        help: a["help"] || "Open #{String.downcase(record_k.label)} #{fact["key"]}"
      )
    end
  end

  defp panel_links(scope, links) do
    for l <- links,
        url = Values.to_text(raw(scope, l["field"])),
        String.match?(url, ~r{^https?://\S+$}i),
        do: Blocks.link(label: l["label"], key: l["key"], url: url)
  end

  # A template with each `{name}` filled in; nil when a value is not there.
  defp template(scope, text) do
    filled =
      Regex.scan(~r/\{([^{}|]+)(?:\|(\w+))?\}/, text)
      |> Enum.map(fn [whole | ref] -> {whole, filter(shown(scope, hd(ref)), Enum.at(ref, 1))} end)

    if Enum.all?(filled, fn {_, value} -> value not in [nil, ""] end),
      do: Enum.reduce(filled, text, fn {whole, value}, t -> String.replace(t, whole, value) end)
  end

  defp filter(nil, _), do: nil

  defp filter(value, nil), do: value

  defp filter(value, "number") do
    case Regex.run(~r/(\d+)\D*$/, value) do
      [_, n] -> n
      _ -> nil
    end
  end

  defp filter(value, "line") do
    value |> String.split("\n") |> Enum.map(&String.trim/1) |> Enum.find(&(&1 != ""))
  end

  defp filter(value, _), do: value

  # A name as the page shows it: the fact's key, field or links, a record's key or field.
  defp shown(scope, "key"), do: scope.key

  defp shown(scope, name) do
    case String.split(name, ".", parts: 2) do
      [record, field] ->
        case scope.records[record] do
          {record_k, fact} -> field_text(record_k, fact, field)
          nil -> nil
        end

      [name] ->
        case scope.records do
          %{^name => {_k, fact}} -> fact["key"]
          %{^name => nil} -> nil
          _ -> field_text(scope.k, scope.fact, name) || links_text(scope.fact, name)
        end
    end
  end

  defp field_text(k, fact, name) do
    value = fact["values"][name]

    case Enum.find(k.fields, &(&1.name == name)) do
      _ when value in [nil, ""] -> nil
      nil -> Values.to_text(value)
      f -> Values.show(f, value)
    end
  end

  defp links_text(fact, relation) do
    case get_in(fact, ["links", relation]) do
      [_ | _] = keys -> Enum.join(keys, ", ")
      _ -> nil
    end
  end

  # The stored value a name refers to, as stored (a check compares it).
  defp raw(_scope, nil), do: nil

  defp raw(scope, name) do
    case String.split(name, ".", parts: 2) do
      [record, field] ->
        case scope.records[record] do
          {_k, fact} -> fact["values"][field]
          nil -> nil
        end

      [field] ->
        scope.fact["values"][field]
    end
  end
end
