defmodule AtlasControl.Pages.WorkScreens do
  @moduledoc false

  require AtlasControl.Blocks, as: Blocks

  alias AtlasControl.Pages.Forms
  alias AtlasControl.Pages.Frame
  alias AtlasControl.Pages.Kinds
  alias AtlasControl.Pages.Supervision
  alias AtlasControl.Pages.Values

  @doc """
  The start page of what is assigned to the client (the model's `start_page().assigned`),
  or nil when the model has none: `relation` (whose inverse it reads), and the words it
  shows (`title`, `empty`, `count`).
  """
  def assigned_rule(m), do: m.start[:assigned]

  @doc """
  Whether a client that is `by` (a fact of `by_kind`) opens on what is assigned to it: the
  model has a start page of assignments, and `by_kind` is a kind the relation points at.
  An agent or a migration on the command line opens on the plan, as before.
  """
  def assigned_start?(m, by_kind) do
    case assigned_rule(m) do
      nil -> false
      rule -> by_kind in (Kinds.rel(m, rule.relation) || %{to: []}).to
    end
  end

  @doc """
  What is assigned, among the answers to `AtlasControl.Pages.reads({:assigned, by})`: `[{kind, fact, link}]`,
  newest link first. `link` is the fact that points at the client (the Assignment, with
  what is expected and the origin of the link); `fact` is what it is the component of (or
  itself, when it is no component), left out once completed, and left out while Facts'
  presentation of the work on it has nothing to do and nobody set its owner by hand: a
  run that ended leaves nothing to act on, whatever is still written. A row whose fact
  this session just wrote (`marked`, the keys it marks until Flow settles) stays. Only
  those in `scope` (nil: all), and not one whose step a To-Do of the same rows carries
  (`without_carried/1`).
  """
  def assigned_facts(m, answers, marked \\ [], scope \\ nil),
    do: m |> work_facts(answers, marked) |> scoped(scope) |> without_carried()

  defp work_facts(m, answers, marked) do
    relation = assigned_rule(m).relation
    froms = (Kinds.rel(m, relation) || %{from: []}).from
    owners = owner_kinds(m, froms)
    {linked, owned} = Enum.split(answers, length(froms))
    whose = by_component(owners, owned)

    for {from, %{"facts" => links}} <- Enum.zip(froms, linked),
        link <- links,
        {kind, fact} = Map.get(whose, link["key"], {from, link}),
        not completed?(fact),
        current?(link, fact, marked) do
      {kind, fact, link}
    end
    |> Enum.sort_by(
      fn {_, _, link} -> get_in(link, ["origins", relation, "since"]) || "" end,
      :desc
    )
  end

  defp scoped(rows, scope),
    do: Enum.filter(rows, fn {kind, fact, _} -> in_scope?(scope, kind, fact) end)

  # One entry, not two: a row whose work Facts presents with the To-Do that carries its
  # step (`to_do`, the To-Do's key) leaves while that To-Do is a row of the same list; once
  # no row is that To-Do (none, closed, or someone else's), it is listed as itself.
  defp without_carried(rows) do
    keys = MapSet.new(rows, fn {_, fact, _} -> fact["key"] end)

    Enum.reject(rows, fn {_, fact, link} ->
      Enum.any?([link, fact], &(get_in(&1, ["presentation", "to_do"]) in keys))
    end)
  end

  # Each component's fact, by the component's key: `%{key => {owner kind, fact}}`, from the
  # answers (`owned`) to the reads of the owner kinds (`owners`: `[{relation, owner
  # kind}]`, as `owner_kinds/2` gives them), in the same order.
  @doc false
  def by_component(owners, owned) do
    for {{component, owner}, %{"facts" => facts}} <- Enum.zip(owners, owned),
        fact <- facts,
        part <- get_in(fact, ["links", component]) || [],
        into: %{},
        do: {part, {owner, fact}}
  end

  # The component relations that point at one of `kinds`, with each kind they start at:
  # `[{relation, owner kind}]`.
  @doc false
  def owner_kinds(m, kinds) do
    for r <- Kinds.relations(m),
        is_map(r.component),
        [to] <- [r.to],
        to in kinds,
        owner <- r.from,
        do: {r.name, owner}
  end

  @doc false
  def completed?(fact), do: get_in(fact, ["completion", "done"]) == true

  # Work to show: its presentation has something to do, or someone set its owner by hand;
  # a fact no presenter presents is shown as it is. A row this session just wrote (one
  # it marks, `marked`: Flow has not settled past the write) stays as it was, flagged
  # pending, until Flow settles; then it leaves or changes as Flow decided (page
  # freshness, F7).
  defp current?(link, fact, marked) do
    case link["presentation"] do
      %{} = shown ->
        shown["actionable"] == true or shown["manual"] == true or
          link["key"] in marked or fact["key"] in marked

      _ ->
        true
    end
  end

  # The keys of the facts this session wrote that Flow has not settled yet (`marked` in
  # the form, the session's marks).
  @doc false
  def marked(form), do: (is_map(form) && form[:marked]) || []

  @doc """
  Open work (the model's `start_page().open`: `title`, `empty`): the list of a kind the
  start's relation starts at shows every open fact with whoever it is assigned to, what is
  expected and its deadline; what is assigned to one client is the same list, filtered on
  it. Nil when the model has none.
  """
  def open_rule(m), do: m.start[:open]

  @doc "Whether the list of `kind` is Open work: a kind the start's relation starts at."
  def open_work?(m, kind) do
    open_rule(m) != nil and kind in (Kinds.rel(m, assigned_rule(m).relation) || %{from: []}).from
  end

  @doc """
  Open work among the answers to `AtlasControl.Pages.reads({:list, kind})` of such a kind: as
  `assigned_facts/4`, for everyone, of the facts someone is assigned to or something is
  expected of; late first, then the newest link.
  """
  def open_facts(m, answers, marked \\ [], scope \\ nil) do
    relation = assigned_rule(m).relation

    m
    |> work_facts(answers, marked)
    |> Enum.filter(fn {_kind, fact, link} ->
      (get_in(link, ["links", relation]) || []) != [] or expected(fact, link) != nil
    end)
    |> scoped(scope)
    |> without_carried()
    |> Enum.sort_by(fn {_, _, link} -> if link["late"] == true, do: 0, else: 1 end)
  end

  @doc false
  def in_scope?(nil, _kind, _fact), do: true
  def in_scope?(scope, kind, fact), do: scope.(kind, fact)

  # What is assigned to the client, calm (platform/atlas_control/backend/README.md): its
  # groups (per kind) and the list, each row with its key, without technical noise, in
  # work order (`work_order/1`); on a group's page (`active`, a kind) only that kind's. No
  # Overview: the tab and the groups carry the count. The technical details are an agent's
  # or developer's (`atlas get`).
  @doc false
  def assigned(m, by, answers, marked, active, scope) do
    rule = assigned_rule(m)

    all = assigned_facts(m, answers, marked, scope)

    items = Enum.filter(all, &(active in [nil, elem(&1, 0)]))

    list =
      Blocks.list(
        rows:
          work_order(
            for {from, fact, link} = item <- items do
              {calm_row(m, rule.relation, item, by),
               deadline(m, [{link_kind(m, rule.relation), link}, {from, fact}])}
            end
          ),
        empty: rule.empty,
        actions: start_actions(m)
      )

    grouped_page(
      m,
      {:assigned, by},
      Enum.frequencies_by(all, &elem(&1, 0)),
      active,
      rule.title || "",
      [{"list", list}]
    )
  end

  # Work order, the one order of every work list (Assigned to you, Open for you, Supervised
  # by you; browse lists keep theirs): `[{row, deadline}]` to rows, those with a deadline
  # first, soonest at the top; then by how long each has waited (the row's `since`), oldest
  # first, undated last; ties by key. Clients show rows in the order they get them.
  defp work_order(rows) do
    rows
    |> Enum.sort_by(fn {row, deadline} ->
      since = instant(row["since"])
      {deadline == nil, deadline, since == nil, since, Values.key_order(row["id"])}
    end)
    |> Enum.map(&elem(&1, 0))
  end

  # A work row's deadline: the first of `written` (`[{kind, fact}]`) that sets one, as
  # Facts' presentation of the work says it (`deadline`), else in the field its kind's late
  # rule names (`after`); nil when none does.
  defp deadline(m, written) do
    Enum.find_value(written, fn {kind_name, fact} ->
      instant(get_in(fact, ["presentation", "deadline"])) ||
        case kind_name && Kinds.kind(m, kind_name) do
          %{late: %{after: name}} -> instant(get_in(fact, ["values", name]))
          _ -> nil
        end
    end)
  end

  # An ISO 8601 time as microseconds since the epoch, to compare; nil when it is none.
  defp instant(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _} -> DateTime.to_unix(at, :microsecond)
      _ -> nil
    end
  end

  defp instant(_), do: nil

  # Open work's Overview: how many (`main`), and how many of those are late or blocked, and
  # any `more` counts (only when some are).
  defp overview(items, main, more) do
    late = Enum.count(items, fn {_, fact, link} -> true in [link["late"], fact["late"]] end)

    blocked =
      Enum.count(items, fn {_, fact, link} -> Values.shown(fact, link, "status") == "blocked" end)

    summary([{main, length(items)}, {"Late", late}, {"Blocked", blocked} | more])
  end

  @doc """
  A calm page's Overview (platform/atlas_control/backend/README.md): an `item` titled "Overview" with one pair per
  `{label, count}`; the first, the main count, always, the others only when some are.
  `actions`, when given, are the page's (`AtlasControl.Pages.page_actions/1`): the Workers page's Health.
  """
  def summary([main | more], actions \\ []) do
    fields =
      for {label, n} <- [main | Enum.filter(more, fn {_, n} -> n > 0 end)],
          do: Blocks.pair(label: label, value: Integer.to_string(n))

    case actions do
      [] ->
        Blocks.item(title: "Overview", fields: fields)

      actions ->
        Blocks.item(
          title: "Overview",
          fields: fields,
          actions: AtlasControl.Pages.page_actions(actions)
        )
    end
  end

  # One calm row of what is assigned: the fact's key, the fact, who it is with (`owner?`, on
  # Open work), why it is to be reviewed (the rule's label), what is to be done (its
  # state's short name, `Merge it`; on Open work the flow its work is in; never the long
  # sentence of what is expected), whether it is blocked, and its deadline (late first);
  # where it stands for the viewer `by`, since when (`Values.status/4`).
  defp calm_row(m, relation, {from, fact, link}, by, owner? \\ false) do
    link_k = Kinds.kind(m, link_kind(m, relation))

    detail =
      [
        owner? && owner_text(link, relation),
        get_in(fact, ["review", "label"]),
        if(owner?, do: flow_name(m, fact, link), else: todo_name(m, fact, link)),
        Values.shown(fact, link, "status") == "blocked" && "blocked",
        Values.late_detail(link_k, link)
      ]
      |> Enum.reject(&(&1 in [nil, "", false]))
      |> Enum.join(" · ")

    {tone, since} =
      Values.status(fact, [link, fact], by,
        owners: owners(link, relation),
        since: get_in(link, ["origins", relation, "since"])
      )

    Blocks.row(
      id: fact["key"],
      label: Values.label(Kinds.kind(m, from), fact),
      kind: Values.singular(m, from),
      icon: Kinds.kind_icon(m, from),
      detail: detail,
      to: AtlasControl.Pages.path({:item, from, fact["key"]}),
      tone: tone,
      since: since
    )
  end

  # Who an Open work row is with: the keys its link points at, or "unassigned".
  defp owner_text(link, relation) do
    case owners(link, relation) do
      [] -> "unassigned"
      keys -> Enum.join(keys, ", ")
    end
  end

  defp owners(link, relation), do: get_in(link, ["links", relation]) || []

  # The kind the start's relation starts at (the Assignment), when it is one.
  defp link_kind(m, relation) do
    case Kinds.rel(m, relation) do
      %{from: [kind]} -> kind
      _ -> nil
    end
  end

  # Open work: the list of a kind the start's relation starts at, for everyone; calm by
  # default as what is assigned (`assigned/4`), each row with who it is with.
  @doc false
  def open_work(m, kind, answers, marked, by, scope) do
    case Enum.find(answers, &match?(%{"error" => _}, &1)) do
      nil ->
        rule = open_rule(m)
        relation = assigned_rule(m).relation

        items = open_facts(m, answers, marked, scope)

        unassigned = Enum.count(items, fn {_, _, link} -> owners(link, relation) == [] end)

        list =
          Blocks.list(
            title: rule.title || Kinds.kind(m, kind).plural,
            rows: for(item <- items, do: calm_row(m, relation, item, by, true)),
            empty: rule.empty,
            actions: []
          )

        Frame.page(rule.title || "", "/", [
          {"summary", overview(items, "Open", [{"Unassigned", unassigned}])},
          {"list", list}
        ])

      failed ->
        Frame.unavailable(failed, "/")
    end
  end

  # What the fact's owner is expected to do, as Facts' presentation of the work says: on
  # the component it is presented on (`link`), or on the fact itself.
  defp expected(fact, link) do
    Enum.find_value([link, fact], fn written ->
      case Values.to_text(get_in(written, ["presentation", "expected"])) do
        "" -> nil
        value -> value
      end
    end)
  end

  # The short name of the flow the work is in, as the model names its subflow (`flows`),
  # while something is expected of its owner: what a list row says of the work, in place of
  # the sentence of what is expected, which the item's page says.
  defp flow_name(m, fact, link) do
    if expected(fact, link) do
      names = m.start[:flows] || %{}
      Enum.find_value([link, fact], &names[get_in(&1, ["presentation", "flow"])])
    end
  end

  # The short name of the state the work is in (the model's `label:` of the subflow's
  # state, `Merge it`), while something is expected of its owner: what is to be done, as
  # Assigned to you says it; the flow's short name when the state has none.
  defp todo_name(m, fact, link) do
    if expected(fact, link) do
      Enum.find_value([link, fact], fn written ->
        presentation = written["presentation"] || %{}
        get_in(m.start, [:states, presentation["flow"], presentation["state"]])
      end) || flow_name(m, fact, link)
    end
  end

  # The start page's ways to the kinds kept off it: an action that opens the kind's list.
  @doc false
  def start_actions(m, except \\ nil) do
    AtlasControl.Pages.page_actions(
      for a <- m.start.actions,
          a.kind != except,
          do:
            Blocks.action(
              label: a.label,
              key: a.key,
              to: AtlasControl.Pages.path({:list, a.kind}),
              help:
                "Open the list of #{String.downcase((Kinds.kind(m, a.kind) || %{plural: a.label}).plural)}"
            )
    )
  end

  @doc """
  Open for you (the model's `start_page().open_for_you`), or nil: its words (`title`,
  `count`, `empty`), the supervision `relation` and the kind a pickup is sent as
  (`inputs`), and the supervised spans: `%{subflow, subject, span, label, states, with,
  with_subjects}`.
  """
  def open_for_you_rule(m), do: m.start[:open_for_you]

  @doc """
  Supervised by you (the model's `start_page().supervised_by_you`), or nil: its words,
  the supervision `relation`, `inputs`, and the client's running work (`work`: `kind`,
  `of`, `for`, `ended`), or nil.
  """
  def supervised_rule(m), do: m.start[:supervised_by_you]

  # A supervision screen's start entry, or nil when the model has none.
  @doc false
  def screen_rule(m, :open_for_you), do: open_for_you_rule(m)

  def screen_rule(m, :supervised_by_you), do: supervised_rule(m)

  @doc """
  The groups of a screen, from the model alone, each a filter of it: `[{key, label}]`.
  What is assigned (`:assigned`) per kind of the facts the assignments are components of
  (else per kind they start at); Open for you and Supervised by you per supervised span,
  keyed `{subflow, span}`. A group's page is `{:group, screen, key, by}`; list pages
  expose these destinations in their `groups` blocks.
  """
  def groups(m, :assigned) do
    case assigned_rule(m) do
      nil ->
        []

      rule ->
        froms = (Kinds.rel(m, rule.relation) || %{from: []}).from

        kinds =
          case for({_component, owner} <- owner_kinds(m, froms), uniq: true, do: owner) do
            [] -> froms
            owners -> owners
          end

        for k <- kinds, do: {k, (Kinds.kind(m, k) || Kinds.unknown_kind(k)).plural}
    end
  end

  def groups(m, screen) when screen in [:open_for_you, :supervised_by_you] do
    if screen_rule(m, screen),
      do:
        for(
          s <- Supervision.spans(m),
          Kinds.kind?(m, s.subject),
          do: {{s.subflow, s.span}, span_title(m, s)}
        ),
      else: []
  end

  def groups(_m, _screen), do: []

  # The whole page a group of it filters.
  @doc false
  def whole({:group, :assigned, _key, by}), do: {:assigned, by}

  def whole({:group, screen, _key, by}), do: {screen, by}

  @doc """
  The rows of Open for you among the answers to `AtlasControl.Pages.reads({:open_for_you, by})`, per span in
  the declared order: `[{span, [{kind, fact, work}]}]`, `work` the fact the work on `fact`
  is written on (`Supervision.span_work/3`). A fact is open for you while its work is presented by the
  span's subflow, active, in one of the span's states, without a human supervisor, waiting
  for no other (its flow takes its subjects in steps, Facts' `waiting_for`), and the fact
  is not completed.
  """
  def open_for_you_facts(m, answers) do
    {rows, _lookups} = Supervision.span_reads(m)
    {rows_answers, lookup_answers} = Enum.split(answers, length(rows))

    for {s, items} <- Supervision.span_work(m, rows_answers, lookup_answers) do
      open =
        for {_kind, fact, work} = item <- items,
            p = work["presentation"] || %{},
            p["flow"] == s.subflow,
            p["status"] == "active",
            p["state"] in s.states,
            Supervision.supervisors(work) == [],
            p["waiting_for"] == nil,
            not completed?(fact),
            do: item

      {s, open}
    end
  end

  @doc """
  The rows of Supervised by you among the answers to `AtlasControl.Pages.reads({:supervised_by_you, by})`:
  `[{kind, fact, work}]` (as `open_for_you_facts/2`), the facts whose presented supervisor
  is `by` while their work is still in a span (until Flow clears the supervisor as it
  leaves one, F-2), and the running work done for `by` (`[fact]`).
  """
  def supervised_facts(m, by, answers) do
    {rows, lookups} = Supervision.span_reads(m)
    {rows_answers, rest} = Enum.split(answers, length(rows))
    {work, lookup_answers} = Enum.split(rest, max(length(rest) - length(lookups), 0))

    supervised =
      for {_s, items} <- Supervision.span_work(m, rows_answers, lookup_answers),
          {kind, _fact, w} = item <- items,
          is_binary(by) and by in Supervision.supervisors(w),
          Supervision.span_of(m, kind, w["presentation"]) != nil,
          uniq: true,
          do: item

    running =
      case {supervised_rule(m)[:work], work} do
        {%{} = w, [%{"facts" => facts}]} -> Enum.filter(facts, &Supervision.running?(w, &1))
        _ -> []
      end

    {supervised, running}
  end

  # Open for you is one list; its groups filter the work rather than adding sections.
  @doc false
  def open_for_you(m, by, answers, active, scope) do
    case Enum.find(answers, &match?(%{"error" => _}, &1)) do
      nil ->
        rule = open_for_you_rule(m)

        per_span =
          Enum.map(open_for_you_facts(m, answers), fn {span, facts} ->
            {span, Enum.filter(facts, fn {kind, fact, _} -> in_scope?(scope, kind, fact) end)}
          end)

        counts = Map.new(per_span, fn {s, facts} -> {{s.subflow, s.span}, length(facts)} end)
        shown = for {s, _} = group <- per_span, active in [nil, {s.subflow, s.span}], do: group

        rows =
          Enum.flat_map(shown, fn {s, facts} ->
            for {kind, fact, work} <- facts do
              {screen_row(m, kind, fact, work, by, false),
               deadline(m, [{Supervision.written_on(s), work}, {kind, fact}])}
            end
          end)
          |> work_order()

        list = Blocks.list(rows: rows, empty: rule.empty)
        grouped_page(m, {:open_for_you, nil}, counts, active, rule.title || "", [{"list", list}])

      failed ->
        Frame.unavailable(failed, "/")
    end
  end

  # A screen, `{screen, by}`, with its groups first (`groups/2`): All, then each group
  # that has items with its count (`counts`, by key), the one shown (`active`; nil: All)
  # marked, and shown even when empty. A group's page is titled with the group's name too
  # and goes back to the whole page. `[` and `]` open the previous and the next group.
  defp grouped_page(m, {screen, by} = whole, counts, active, title, blocks) do
    named = groups(m, screen)

    groups = [
      Blocks.group(
        label: "All",
        count: Enum.sum(Map.values(counts)),
        to: AtlasControl.Pages.path(whole),
        active: active == nil
      )
      | for {key, label} <- named, (counts[key] || 0) > 0 or active == key do
          Blocks.group(
            label: label,
            count: counts[key] || 0,
            to: AtlasControl.Pages.path({:group, screen, key, by}),
            active: active == key
          )
        end
    ]

    {title, back} =
      case List.keyfind(named, active, 0) do
        {_key, label} -> {"#{title} · #{label}", AtlasControl.Pages.path(whole)}
        nil -> {title, nil}
      end

    {blocks, actions} =
      case groups do
        [_] -> {blocks, []}
        _ -> {[{"groups", Blocks.groups(groups: groups)} | blocks], group_actions(groups)}
      end

    title
    |> Frame.page(back, blocks)
    |> Map.put(:console_actions, actions)
    |> Map.put(:group_total, Enum.sum(Map.values(counts)))
  end

  # The Console's way through a page's groups: `[` opens the previous, `]` the next.
  defp group_actions(groups) do
    at = Enum.find_index(groups, & &1["active"]) || 0

    for {label, key, step} <- [{"Previous group", "[", -1}, {"Next group", "]", 1}] do
      to = Enum.at(groups, Integer.mod(at + step, length(groups)))["to"]

      %{
        label: label,
        keys: [key],
        operation: %{"name" => "open", "to" => to},
        on: nil,
        row: nil,
        available: true,
        reason: nil
      }
    end
  end

  # A span's name on the screens: its label; when another span has that label too, with
  # the plural of the kind its work is on, so each one is told apart.
  defp span_title(m, s) do
    label = s.label || s.span

    if Enum.count(Supervision.spans(m), &((&1.label || &1.span) == label)) > 1,
      do:
        "#{label} #{String.downcase((Kinds.kind(m, s.subject) || Kinds.unknown_kind(s.subject)).plural)}",
      else: label
  end

  # Supervised by you, calm: its groups (per span the flows are in) and the flows it
  # supervises (state, who it waits on); on a group's page (`active`) only those in that span.
  @doc false
  def supervised_by_you(m, by, answers, active, scope) do
    case Enum.find(answers, &match?(%{"error" => _}, &1)) do
      nil ->
        rule = supervised_rule(m)
        {all, running} = supervised_facts(m, by, answers)
        all = Enum.filter(all, fn {kind, fact, _} -> in_scope?(scope, kind, fact) end)

        span_key = fn {kind, _fact, w} ->
          s = Supervision.span_of(m, kind, w["presentation"])
          {s.subflow, s.span}
        end

        items = Enum.filter(all, &(active in [nil, span_key.(&1)]))

        doing =
          case rule[:work] do
            %{kind: kind, of: of} ->
              for t <- running,
                  key <- get_in(t, ["links", of]) || [],
                  into: %{},
                  do: {key, {kind, t}}

            _ ->
              %{}
          end

        list =
          Blocks.list(
            title: rule.title || "",
            rows:
              work_order(
                for {kind, fact, work} <- items do
                  {screen_row(m, kind, fact, work, by, active == nil, doing[fact["key"]]),
                   deadline(m, [
                     {Supervision.written_on(Supervision.span_of(m, kind, work["presentation"])),
                      work},
                     {kind, fact}
                   ])}
                end
              ),
            empty: rule.empty
          )

        counts = Enum.frequencies_by(all, span_key)

        grouped_page(m, {:supervised_by_you, by}, counts, active, rule.title || "", [
          {"list", list}
        ])

      failed ->
        Frame.unavailable(failed, "/")
    end
  end

  # One calm row of a screen: the fact's key, the fact, the flow its work is in (its short
  # name, when no heading says it: `flow?`), whom it waits on (the owner keys Facts presents
  # on the `work`, only once someone supervises it or set it by hand: Flow's default holder
  # of unpicked work is not news), whether it is blocked; the rest is on its page. Where a
  # heading or group says the flow, the row says what it belongs under (its parents' keys)
  # instead. While the client's running work is on it (`doing`, `{kind, fact}`), the row
  # says that work (its kind and detail) in place of the flow: an agent is at it. Where it
  # stands for the viewer `by`, since when: `Values.status/4`.
  defp screen_row(m, kind, fact, work, by, flow?, doing \\ nil) do
    parents = if flow?, do: [], else: Map.values(Forms.parent_values(m, kind, fact))
    p = work["presentation"] || %{}

    todo =
      case doing do
        {work_kind, t} ->
          Enum.join(
            [Values.singular(m, work_kind), Values.detail(Kinds.kind(m, work_kind), t)] -- [nil],
            " · "
          )

        nil ->
          if flow?, do: flow_name(m, fact, work)
      end

    detail =
      (parents ++
         [
           todo,
           case p["owner"] do
             [_ | _] = keys ->
               if p["supervisor"] not in [nil, []] or p["manual"] == true,
                 do: Enum.join(keys, ", ")

             _ ->
               nil
           end,
           Values.shown(fact, work, "status") == "blocked" && "blocked"
         ])
      |> Enum.reject(&(&1 in [nil, "", false]))
      |> Enum.join(" · ")

    {tone, since} = Values.status(fact, [work, fact], by, doing: doing)

    Blocks.row(
      id: fact["key"],
      label: Values.label(Kinds.kind(m, kind), fact),
      kind: Values.singular(m, kind),
      icon: Kinds.kind_icon(m, kind),
      detail: detail,
      to: AtlasControl.Pages.path({:item, kind, fact["key"]}),
      tone: tone,
      since: since
    )
  end

  # Pages
end
