defmodule RelaDSL.Description.Check do
  @moduledoc """
  The checks of a composition's description, on its plain data: every name a rule
  gives resolves to a kind, field, relation or value the schema describes, and each
  rule has the shape its readers expect. `check/2` returns `[{path, problem}]`, with
  `path` the keys of `atlas.json` at fault, so the composition can name the file and
  line that wrote them, and `problem` a `RelaDSL.Problem` (what is wrong, and the
  names it is about).

  These are the assembler's checks (D-0083 slice 2 moved them here).
  """

  @guidance %{
    "execution" =>
      ~w(environment worker turn attempt machine harness harness_version configured_model reported_model capability_version queued_input durable_accept_query consumption_evidence recorded_at recorded_position),
    "interaction" =>
      ~w(environment actor client_key body body_digest worker turn attempt mode execution cause recorded_at recorded_position),
    "receipt" =>
      ~w(environment interaction worker turn attempt execution stage evidence_id admission_id consumption_id reason writer cause recorded_at recorded_position)
  }

  alias RelaDSL.Problem

  # The start page's screens a tab may open (work acquisition design 2026-11-17 §5.8),
  # each only when its start entry is there: the path, and the entry under `start`.
  @screens %{"/_open" => "open_for_you", "/_supervised" => "supervised_by_you"}

  @doc "Problems of `extension` against `schema` (both plain): `[{path, RelaDSL.Problem}]`."
  def check(schema, extension) do
    ctx = %{
      entities: schema["entities"] || %{},
      relations: schema["relations"] || %{},
      types: schema["types"] || %{},
      x: extension
    }

    guidance(ctx) ++
      keyed(ctx, "todo", ~w(title why instructions answers reopened restart)) ++
      restart_words(ctx) ++
      shell(ctx) ++
      start(ctx) ++
      types(ctx) ++
      entities(ctx) ++
      relations(ctx) ++
      progress(ctx) ++ read_first(ctx) ++ runtime(ctx) ++ machines(ctx) ++ scope(ctx)
  end

  @doc "Problems requiring the final assembled runtime and its installed write guards."
  def composition(description) do
    for {kind, spec} <- description["entities"] || %{},
        name <- get_in(spec, ["frozen", "tallied"]) || [],
        guard <- [get_in(RelaDSL.Facts.Writes.rules(description, kind), ["field_writers", name])],
        not match?(
          %{"by" => "flow", "sender" => sender} when is_binary(sender) and sender != "",
          guard
        ) do
      {["entities", kind, "frozen"],
       problem(
         :tallied_guard,
         [kind, name],
         "#{kind}.frozen.tallied: #{name} requires the final flow_runtime.writer to install its sole Flow field guard"
       )}
    end
  end

  # -- References ---------------------------------------------------------------------

  defp p(path, tag, names, text), do: [{path, problem(tag, names, text)}]
  defp problem(tag, names, text), do: Problem.new(tag, names, text)

  defp keys(value, allowed, path) when is_map(value) do
    case Map.keys(value) -- allowed do
      [] ->
        []

      unknown ->
        unknown = Enum.sort(unknown)

        p(
          path,
          :unknown_keys,
          unknown,
          "#{Enum.join(path, ".")}: unknown keys #{Enum.join(unknown, ", ")}"
        )
    end
  end

  defp keys(_value, _allowed, path),
    do: p(path, :expected_map, path, "#{Enum.join(path, ".")}: expected a map")

  defp entity(ctx, kind, path) do
    if is_binary(kind) and Map.has_key?(ctx.entities, kind),
      do: [],
      else: p(path, :unknown_kind, [kind], "unknown kind: #{inspect(kind)}")
  end

  defp field(ctx, kind, name, path) do
    cond do
      not (is_binary(kind) and Map.has_key?(ctx.entities, kind)) ->
        p(path, :unknown_kind, [kind], "unknown kind: #{inspect(kind)}")

      Map.has_key?(ctx.entities[kind]["properties"] || %{}, name) ->
        []

      true ->
        p(path, :unknown_field, [kind, name], "#{kind}: unknown field #{inspect(name)}")
    end
  end

  defp prop(ctx, kind, name), do: get_in(ctx.entities, [kind, "properties", name])

  defp rel(ctx, name), do: is_binary(name) && ctx.relations[name]

  defp relation(ctx, name, kind \\ nil, direction \\ "from", path) do
    case rel(ctx, name) do
      nil ->
        p(path, :unknown_relation, [name], "unknown relation: #{inspect(name)}")

      false ->
        p(path, :unknown_relation, [name], "unknown relation: #{inspect(name)}")

      spec ->
        if kind == nil or kind in (spec[direction] || []),
          do: [],
          else:
            p(
              path,
              :relation_end,
              [name, direction, kind],
              "#{name}: #{direction} does not contain #{kind}"
            )
    end
  end

  defp values(ctx, kind, mapping, path) when is_map(mapping) do
    Enum.flat_map(mapping, fn {name, allowed} ->
      case field(ctx, kind, name, path) do
        [] ->
          enum = get_in(ctx.types, [prop(ctx, kind, name)["type"], "values"])
          given = List.wrap(allowed)

          if enum && Enum.any?(given, &(&1 not in enum)),
            do:
              p(
                path,
                :unknown_value,
                [kind, name],
                "#{kind}.#{name}: unknown value in #{inspect(given)}"
              ),
            else: []

        problems ->
          problems
      end
    end)
  end

  defp values(_ctx, _kind, nil, _path), do: []

  defp values(_ctx, kind, _other, path),
    do: p(path, :expected_values, [kind], "#{kind}: expected {field: values}")

  defp text?(v), do: is_binary(v) and String.trim(v) != ""

  defp page_rule(_ctx, _kind, nil, _path), do: []

  defp page_rule(ctx, kind, page, path) when is_map(page) do
    keys(page, ~w(state intro sections items details), path) ++
      page_names(ctx, kind, page["state"], path ++ ["state"]) ++
      page_intro(ctx, kind, page["intro"], path ++ ["intro"]) ++
      page_names(ctx, kind, page["sections"], path ++ ["sections"]) ++
      page_items(ctx, kind, page["items"], path ++ ["items"]) ++
      page_detail_groups(ctx, kind, page["details"], path ++ ["details"])
  end

  defp page_rule(_ctx, kind, _page, path),
    do: p(path, :page, [kind], "#{kind}.page: expected a map")

  defp page_names(_ctx, _kind, nil, _path), do: []

  defp page_names(ctx, kind, names, path) when is_list(names),
    do: Enum.flat_map(names, &field(ctx, kind, &1, path))

  defp page_names(_ctx, kind, _names, path),
    do: p(path, :page, [kind], "#{Enum.join(path, ".")}: expected a list")

  defp page_detail_groups(_ctx, _kind, nil, _path), do: []

  defp page_detail_groups(ctx, kind, groups, path) when is_list(groups) do
    Enum.flat_map(groups, fn group ->
      if is_map(group) do
        keys(group, ~w(title fields relations), path) ++
          if(text?(group["title"]), do: [], else: p(path, :page, [kind], "details need a title")) ++
          page_names(ctx, kind, group["fields"], path ++ ["fields"]) ++
          page_detail_relations(ctx, kind, group["relations"], path ++ ["relations"])
      else
        p(path, :page, [kind], "details must be a list of groups")
      end
    end)
  end

  defp page_detail_groups(_ctx, kind, _groups, path),
    do: p(path, :page, [kind], "details must be a list of groups")

  defp page_detail_relations(_ctx, _kind, nil, _path), do: []

  defp page_detail_relations(ctx, kind, names, path) when is_list(names) do
    Enum.flat_map(names, fn name ->
      if rel(ctx, name), do: [], else: p(path, :page, [kind, name], "unknown relation")
    end)
  end

  defp page_detail_relations(_ctx, kind, _names, path),
    do: p(path, :page, [kind], "details relations must be a list")

  defp page_intro(_ctx, _kind, nil, _path), do: []

  defp page_intro(ctx, kind, intro, path) when is_map(intro) do
    keys(intro, ~w(field), path) ++
      field(ctx, kind, intro["field"], path ++ ["field"])
  end

  defp page_intro(_ctx, kind, _intro, path),
    do: p(path, :page, [kind], "page intro must be a map")

  defp page_items(_ctx, _kind, nil, _path), do: []

  defp page_items(ctx, kind, items, path) when is_map(items) do
    keys(items, ~w(relation empty), path) ++
      relation(ctx, items["relation"], kind, "to", path ++ ["relation"]) ++
      page_empty(kind, items["empty"], path ++ ["empty"])
  end

  defp page_items(_ctx, kind, _items, path),
    do: p(path, :page, [kind], "page items must be a map")

  defp page_empty(_kind, nil, _path), do: []

  defp page_empty(kind, empty, path) when is_map(empty) do
    Enum.flat_map(empty, fn {state, label} ->
      if text?(state) and text?(label),
        do: [],
        else: p(path, :page, [kind], "page empty states and labels must be text")
    end)
  end

  defp page_empty(kind, _empty, path),
    do: p(path, :page, [kind], "page empty must be a map")

  # -- Root constructs -----------------------------------------------------------------

  defp guidance(%{x: %{"guidance" => g}} = ctx) do
    path = ["guidance"]

    shape =
      keys(g, Map.keys(@guidance), path) ++
        if(is_map(g) and Enum.sort(Map.keys(g)) == Enum.sort(Map.keys(@guidance)),
          do: [],
          else: p(path, :guidance_roles, [], "guidance: all three durable roles required")
        )

    roles =
      for {role, slots} <- @guidance, mapping = is_map(g) && g[role], is_map(mapping) do
        at = path ++ [role]
        fields = mapping["fields"] || %{}

        keys(mapping, ~w(kind fields), at) ++
          entity(ctx, mapping["kind"], at) ++
          if(Enum.sort(Map.keys(fields)) == Enum.sort(slots),
            do: [],
            else: p(at, :guidance_fields, [role], "guidance.#{role}: incomplete field mapping")
          ) ++
          if(length(Enum.uniq(Map.values(fields))) == map_size(fields),
            do: [],
            else:
              p(at, :guidance_fields_twice, [role], "guidance.#{role}: duplicate field mapping")
          ) ++
          Enum.flat_map(Map.values(fields), &field(ctx, mapping["kind"], &1, at))
      end
      |> List.flatten()

    kinds = for {role, _} <- @guidance, is_map(g) and is_map(g[role]), do: g[role]["kind"]
    turn = get_in(ctx.x, ["runtime", "turn"]) || %{}

    shape ++
      roles ++
      if(length(Enum.uniq(kinds)) == 3,
        do: [],
        else: p(path, :guidance_kinds, [], "guidance: roles must use separate kinds")
      ) ++
      field(ctx, turn["kind"], turn["attempt"], path)
  end

  defp guidance(_ctx), do: []

  # The words of the explicit restart's action: its label, the key that takes it and, if
  # given, what it does in full (`help`).
  defp restart_words(%{x: %{"todo" => %{"restart" => restart}}}) do
    if is_map(restart) and Map.keys(restart) -- ~w(label key help) == [] and
         (is_nil(restart["help"]) or text?(restart["help"])) and
         text?(restart["label"]) and is_binary(restart["key"]) and
         String.length(restart["key"]) == 1,
       do: [],
       else:
         p(
           ["todo", "restart"],
           :restart_words,
           [],
           "todo.restart: expected label, a one-character key and, if given, help"
         )
  end

  defp restart_words(_ctx), do: []

  defp keyed(ctx, key, allowed) do
    case ctx.x[key] do
      nil -> []
      value -> keys(value, allowed, [key])
    end
  end

  defp shell(%{x: %{"shell" => shell}} = ctx) do
    path = ["shell"]
    tabs = is_map(shell) && shell["tabs"]

    keys(shell, ~w(title tabs default), path) ++
      if(is_map(shell) and text?(shell["title"]) and byte_size(shell["title"]) <= 128,
        do: [],
        else: p(path, :shell_title, [], "shell.title: expected nonempty text")
      ) ++
      if(is_list(tabs) and tabs != [] and length(tabs) <= 64,
        do: tabs(ctx, tabs, path),
        else: p(path, :shell_tabs, [], "shell.tabs: expected nonempty list")
      ) ++ default_tab(shell, tabs, path)
  end

  defp shell(_ctx), do: []

  # The tab a client opens on without a target (`default`, optional): one of the tabs.
  defp default_tab(shell, tabs, path) do
    case is_map(shell) && Map.fetch(shell, "default") do
      {:ok, id} ->
        ids = if is_list(tabs), do: for(%{"id" => i} <- tabs, do: i), else: []

        if is_binary(id) and id in ids,
          do: [],
          else: p(path, :shell_default, [id], "shell.default: names no tab")

      _ ->
        []
    end
  end

  defp tabs(ctx, tabs, path) do
    {problems, _, _} =
      Enum.reduce(tabs, {[], MapSet.new(), MapSet.new()}, fn tab, {ps, ids, targets} ->
        at = path ++ ["tabs"]

        texts =
          if is_map(tab) and Enum.all?(~w(id label to), &text?(tab[&1])) do
            for {k, limit} <- [{"id", 64}, {"label", 128}, {"to", 2048}],
                byte_size(tab[k]) > limit,
                do: {at, problem(:tab_size, [k], "shell.tabs: text exceeds size limit")}
          else
            p(at, :tab_texts, [], "shell.tabs: id, label and to require nonempty text")
          end

        tab = if is_map(tab), do: tab, else: %{}
        target = tab["to"]

        destination =
          cond do
            not is_binary(target) ->
              []

            target == "/" ->
              if tab["assigned"] == true and get_in(ctx.x, ["start", "assigned"]),
                do: [],
                else: p(at, :tab_root, [], "shell.tabs: root requires an assigned start")

            Map.has_key?(@screens, target) ->
              entry = @screens[target]

              if is_map(get_in(ctx.x, ["start", entry])),
                do: [],
                else:
                  p(
                    at,
                    :tab_screen,
                    [target, entry],
                    "shell.tabs: #{target} requires start.#{entry}"
                  )

            target == "/_blocks" ->
              []

            target == "/machines" ->
              if Map.has_key?(ctx.x, "machines"),
                do: [],
                else: p(at, :tab_machines, [], "shell.tabs: /machines requires machines")

            String.starts_with?(target, "/k/") and length(String.split(target, "/")) == 3 ->
              entity(ctx, String.slice(target, 3..-1//1), at)

            true ->
              p(at, :tab_destination, [target], "shell.tabs: destination must be an index page")
          end

        twice =
          if MapSet.member?(ids, tab["id"]) or MapSet.member?(targets, target),
            do: p(at, :tab_twice, [tab["id"]], "shell.tabs: duplicate id or destination"),
            else: []

        {ps ++
           keys(tab, ~w(id label to assigned icon section key), at) ++
           texts ++
           if(is_boolean(Map.get(tab, "assigned", false)),
             do: [],
             else: p(at, :tab_assigned, [], "shell.tabs.assigned: expected boolean")
           ) ++
           if(is_nil(tab["icon"]) or (text?(tab["icon"]) and byte_size(tab["icon"]) <= 64),
             do: [],
             else: p(at, :tab_icon, [], "shell.tabs.icon: expected a name of at most 64 bytes")
           ) ++
           if(Map.get(tab, "section", "work") in ["work", "browse"],
             do: [],
             else: p(at, :tab_section, [], "shell.tabs.section: expected work or browse")
           ) ++
           if(
             is_nil(tab["key"]) or
               (tab["section"] == "browse" and is_binary(tab["key"]) and
                  String.match?(tab["key"], ~r/^[[:graph:]] [[:graph:]]$/u)),
             do: [],
             else:
               p(at, :tab_key, [], "shell.tabs.key: a browse tab's two-key sequence, as \"g s\"")
           ) ++
           destination ++ twice, MapSet.put(ids, tab["id"]), MapSet.put(targets, target)}
      end)

    problems
  end

  defp start(%{x: %{"start" => start}} = ctx) do
    path = ["start"]

    keys(start, ~w(assigned open open_for_you supervised_by_you), path) ++
      Enum.flat_map(~w(open_for_you supervised_by_you), fn entry ->
        case is_map(start) && start[entry] do
          spec when is_map(spec) -> keys(spec, ~w(title count empty), path ++ [entry])
          _ -> []
        end
      end) ++
      case is_map(start) && start["assigned"] do
        spec when is_map(spec) ->
          keys(spec, ~w(relation title count empty greeting), path ++ ["assigned"]) ++
            if(spec["relation"], do: relation(ctx, spec["relation"], path), else: []) ++
            greeting(spec["greeting"], path ++ ["assigned", "greeting"])

        _ ->
          []
      end ++
      case is_map(start) && start["open"] do
        spec when is_map(spec) -> keys(spec, ~w(title empty), path ++ ["open"])
        _ -> []
      end
  end

  defp start(_ctx), do: []

  # The words a client greets the viewer with (`{name}`: the viewer's name), when given.
  defp greeting(nil, _path), do: []

  defp greeting(text, path) do
    if is_binary(text) and String.trim(text) != "",
      do: [],
      else: p(path, :greeting_text, [], "#{Enum.join(path, ".")}: expected text")
  end

  defp types(ctx) do
    for {name, spec} <- ctx.x["types"] || %{}, at = ["types", name] do
      if(Map.has_key?(ctx.types, name),
        do: [],
        else: p(at, :unknown_type, [name], "unknown type: #{name}")
      ) ++
        keys(spec, ["format"], at) ++
        if(is_map(spec) and spec["format"] == "url",
          do: [],
          else: p(at, :type_format, [name], "unknown type format")
        )
    end
    |> List.flatten()
  end

  # -- Kinds ----------------------------------------------------------------------------

  defp entities(ctx) do
    specs = ctx.x["entities"] || %{}

    shortcuts = for {_k, %{"start" => %{"key" => key}}} <- specs, do: key

    Enum.flat_map(specs, fn {kind, spec} -> kind_problems(ctx, kind, spec, ["entities", kind]) end) ++
      if(length(shortcuts) == length(Enum.uniq(shortcuts)),
        do: [],
        else: p(["entities"], :shortcut_twice, [], "duplicate navigation shortcut")
      )
  end

  defp kind_problems(ctx, kind, spec, path) do
    case entity(ctx, kind, path) do
      [] ->
        if is_map(spec),
          do: kind_rules(ctx, kind, spec, path),
          else: p(path, :expected_map, [kind], "#{kind}: expected a map")

      problems ->
        problems
    end
  end

  defp kind_rules(ctx, kind, spec, path) do
    at = &(path ++ [&1])

    keys(
      spec,
      ~w(top primary plural_label icon start create properties completion progress connector agent order by_hand late actions counts requires authority frozen replaces layering sealed delete_error decision_options panel page),
      path
    ) ++
      navigation(spec["start"], at.("start")) ++
      if(spec["primary"], do: field(ctx, kind, spec["primary"], at.("primary")), else: []) ++
      if(Map.has_key?(spec, "plural_label") and not text?(spec["plural_label"]),
        do:
          p(
            at.("plural_label"),
            :plural_label,
            [kind],
            "#{kind}.plural_label: expected the name a list of them has"
          ),
        else: []
      ) ++
      if(
        Map.has_key?(spec, "icon") and
          not (text?(spec["icon"]) and byte_size(spec["icon"]) <= 64),
        do: p(at.("icon"), :icon, [kind], "#{kind}.icon: expected a name of at most 64 bytes"),
        else: []
      ) ++
      if(Map.has_key?(spec, "delete_error") and not text?(spec["delete_error"]),
        do:
          p(
            at.("delete_error"),
            :delete_error,
            [kind],
            "#{kind}.delete_error: expected the sentence a refused delete says"
          ),
        else: []
      ) ++
      create(ctx, kind, spec["create"], at.("create")) ++
      Enum.flat_map(spec["properties"] || %{}, fn {name, note} ->
        field(ctx, kind, name, at.("properties")) ++
          property_notes(kind, name, note, at.("properties") ++ [name])
      end) ++
      late(ctx, kind, spec["late"], at.("late")) ++
      Enum.flat_map(List.wrap(spec["counts"]), fn c ->
        keys(c, ~w(relation text), at.("counts")) ++
          relation(ctx, c["relation"], kind, "to", at.("counts"))
      end) ++
      Enum.flat_map(
        List.wrap(spec["completion"]),
        &condition(ctx, kind, &1, at.("completion"), false)
      ) ++
      if(spec["progress"],
        do: condition(ctx, kind, spec["progress"], at.("progress"), true),
        else: []
      ) ++
      connector(ctx, kind, spec["connector"], at.("connector")) ++
      Enum.flat_map(List.wrap(spec["actions"]), fn a ->
        keys(a, ~w(key label to when help), at.("actions")) ++
          values(ctx, kind, a["when"], at.("actions"))
      end) ++
      Enum.flat_map(List.wrap(spec["requires"]), fn r ->
        keys(r, ~w(when fields error), at.("requires")) ++
          values(ctx, kind, r["when"], at.("requires")) ++
          Enum.flat_map(List.wrap(r["fields"]), &field(ctx, kind, &1, at.("requires")))
      end) ++
      decision_options(ctx, kind, spec["decision_options"], at.("decision_options")) ++
      panels(ctx, kind, spec["panel"], at.("panel")) ++
      page_rule(ctx, kind, spec["page"], at.("page")) ++
      authority(ctx, kind, spec["authority"], at.("authority")) ++
      layering(ctx, kind, spec["layering"], at.("layering")) ++
      frozen(ctx, kind, spec["frozen"], at.("frozen")) ++
      sealed(ctx, kind, spec["sealed"], at.("sealed")) ++
      replaces(ctx, kind, spec["replaces"], at.("replaces"))
  end

  # A field's notes; `guard` is `true` or absent.
  defp property_notes(kind, name, note, path) do
    keys(note, ~w(set_by multiline label cause syntax guard), path) ++
      if(is_map(note) and note["guard"] not in [nil, true],
        do: p(path, :guard, [kind, name], "#{kind}.#{name}.guard: expected true"),
        else: []
      )
  end

  # A kind's panels, per state of its work: their keys and texts. The relations they read
  # may be another composition's (a kind is shared): one a composition lacks shows nothing.
  defp panels(_ctx, _kind, nil, _path), do: []

  defp panels(ctx, kind, panels, path) when is_map(panels) do
    Enum.flat_map(panels, fn {state, panel} ->
      at = path ++ [state]

      keys(
        panel,
        ~w(heading title records byline items checks box choose details detail_groups actions links),
        at
      ) ++
        if(text?(panel["heading"]) and text?(panel["title"]),
          do: [],
          else: p(at, :panel, [kind], "#{kind}.panel.#{state}: expected its heading and title")
        ) ++
        page_detail_groups(ctx, kind, panel["detail_groups"], at ++ ["detail_groups"]) ++
        Enum.flat_map(
          panel["records"] || %{},
          &keys(elem(&1, 1), ~w(relation where), at ++ ["records"])
        ) ++
        if(panel["items"],
          do: keys(panel["items"], ~w(relation order count details), at ++ ["items"]),
          else: []
        ) ++
        Enum.flat_map(
          List.wrap(panel["checks"]),
          &keys(&1, ~w(label text state), at ++ ["checks"])
        ) ++
        if(panel["box"],
          do:
            keys(panel["box"], ~w(title field tone empty), at ++ ["box"]) ++
              field(ctx, kind, panel["box"]["field"], at ++ ["box"]),
          else: []
        ) ++
        Enum.flat_map(List.wrap(panel["actions"]), fn a ->
          keys(a, ~w(key label record help), at ++ ["actions"]) ++
            if(Map.has_key?(panel["records"] || %{}, a["record"]),
              do: [],
              else: p(at, :panel, [kind], "#{kind}.panel.#{state}: an action names no record")
            )
        end) ++
        Enum.flat_map(List.wrap(panel["links"]), fn l ->
          keys(l, ~w(key label field), at ++ ["links"]) ++
            field(ctx, kind, l["field"], at ++ ["links"])
        end)
    end)
  end

  defp panels(_ctx, kind, _panels, path),
    do: p(path, :panel, [kind], "#{kind}.panel: expected a panel per state")

  defp decision_options(_ctx, _kind, nil, _path), do: []

  defp decision_options(ctx, kind, rule, path) when is_map(rule) do
    names = ~w(definition selected snapshot revision history)
    status = rule["status"]
    adopt = rule["adopt"]
    legacy = rule["legacy_fingerprint"]

    keys(
      rule,
      names ++
        ~w(answered_at answered_by status adopt delegated content content_links legacy_fingerprint errors details),
      path
    ) ++
      Enum.flat_map(names, &field(ctx, kind, rule[&1], path)) ++
      decision_details(ctx, kind, rule["details"], path ++ ["details"]) ++
      Enum.flat_map(names, fn key ->
        if get_in(ctx.entities, [kind, "properties", rule[key], "type"]) == "string",
          do: [],
          else: p(path, :decision_options, [kind], "decision_options fields must be strings")
      end) ++
      if(Enum.uniq(Enum.map(names, &rule[&1])) == Enum.map(names, &rule[&1]),
        do: [],
        else: p(path, :decision_options, [kind], "decision_options fields must be distinct")
      ) ++
      field(ctx, kind, rule["answered_at"], path) ++
      relation(ctx, rule["answered_by"], kind, path ++ ["answered_by"]) ++
      keys(
        status,
        ~w(field open adopt superseded replaceable),
        path ++ ["status"]
      ) ++
      if(is_map(status), do: field(ctx, kind, status["field"], path), else: []) ++
      if(rule["delegated"] == nil,
        do: [],
        else: relation(ctx, rule["delegated"], kind, path ++ ["delegated"])
      ) ++
      keys(adopt, ~w(rule consequences), path ++ ["adopt"]) ++
      if(is_map(adopt),
        do: Enum.flat_map(Map.values(adopt), &field(ctx, kind, &1, path)),
        else: []
      ) ++
      Enum.flat_map(rule["content"] || [], &field(ctx, kind, &1, path)) ++
      Enum.flat_map(rule["content_links"] || [], &relation(ctx, &1, path)) ++
      if(legacy == nil,
        do: [],
        else:
          keys(legacy, ~w(fields relations), path ++ ["legacy_fingerprint"]) ++
            Enum.flat_map(
              if(is_map(legacy), do: legacy["fields"] || [], else: []),
              &field(ctx, kind, &1, path)
            ) ++
            Enum.flat_map(
              if(is_map(legacy), do: legacy["relations"] || [], else: []),
              &relation(ctx, &1, path)
            )
      ) ++
      if(rule["errors"] == nil,
        do: [],
        else:
          keys(
            rule["errors"],
            ~w(invalid no_option not_json removed unselected changed selection unworded),
            path ++ ["errors"]
          ) ++
            if(is_map(rule["errors"]) and Enum.all?(Map.values(rule["errors"]), &text?/1),
              do: [],
              else: p(path, :decision_options, [kind], "decision_options errors must be texts")
            )
      )
  end

  defp decision_options(_ctx, kind, _rule, path),
    do:
      p(
        path,
        :decision_options,
        [kind],
        "decision_options requires its definition, selection, snapshot and revision fields"
      )

  defp decision_details(_ctx, _kind, nil, _path), do: []

  defp decision_details(ctx, kind, groups, path) when is_list(groups) do
    Enum.flat_map(groups, fn group ->
      if is_map(group) and text?(group["title"]) and is_list(group["fields"]) and
           Enum.all?(group["fields"], &text?/1) do
        keys(group, ~w(title fields), path) ++
          Enum.flat_map(group["fields"], &field(ctx, kind, &1, path))
      else
        p(path, :decision_details, [kind], "detail groups need a title and a list of field names")
      end
    end)
  end

  defp decision_details(_ctx, kind, _groups, path),
    do: p(path, :decision_details, [kind], "details must be a list of groups")

  defp navigation(nil, _path), do: []

  defp navigation(spec, path) do
    keys(spec, ~w(key label), path) ++
      if(is_map(spec) and is_binary(spec["key"]) and String.length(spec["key"]) == 1,
        do: [],
        else: p(path, :shortcut, path, "#{Enum.join(path, ".")}: shortcut must be one character")
      )
  end

  defp create(_ctx, _kind, nil, _path), do: []

  defp create(ctx, kind, create, path) do
    id = (is_map(create) && create["id"]) || %{}

    keys(create, ~w(ask id defaults producer proposer replay_identity required_relations), path) ++
      Enum.flat_map(List.wrap(is_map(create) && create["ask"]), &field(ctx, kind, &1, path)) ++
      create_producer(ctx, kind, is_map(create) && create["producer"], path ++ ["producer"]) ++
      create_producer(ctx, kind, is_map(create) && create["proposer"], path ++ ["proposer"]) ++
      Enum.flat_map(List.wrap(is_map(create) && create["required_relations"]), fn relation ->
        spec = ctx.relations[relation]

        if is_map(spec) and kind in (spec["from"] || []) and spec["max_outgoing"] == 1,
          do: [],
          else:
            p(
              path ++ ["required_relations"],
              :required_relation,
              [kind, relation],
              "#{kind}.create: #{inspect(relation)} must be a relation from #{kind} to at most one fact"
            )
      end) ++
      if(is_map(create) and Map.has_key?(create, "replay_identity"),
        do: field(ctx, kind, create["replay_identity"], path ++ ["replay_identity"]),
        else: []
      ) ++
      Enum.flat_map((is_map(create) && create["defaults"]) || %{}, fn {name, value} ->
        values(ctx, kind, %{name => [value]}, path ++ ["defaults"])
      end) ++
      keys(id, ~w(prefix digits first from pattern template replace lower error), path ++ ["id"]) ++
      if(is_map(id) and id["from"], do: field(ctx, kind, id["from"], path ++ ["id"]), else: [])
  end

  # The relation a create links to who puts the fact in (`producer`), or to the person who
  # proposes it (`proposer`): one from the kind, to one fact at most, that nobody sets by
  # hand (`set_by`), so the create is its one other writer.
  defp create_producer(_ctx, _kind, value, _path) when value in [nil, false], do: []

  defp create_producer(ctx, kind, relation, path) do
    spec = is_binary(relation) && ctx.relations[relation]
    key = List.last(path)

    cond do
      not is_map(spec) or kind not in (spec["from"] || []) ->
        p(
          path,
          :create_producer,
          [kind, relation],
          "#{kind}.create.#{key}: #{inspect(relation)} is no relation from #{kind}"
        )

      spec["max_outgoing"] != 1 or get_in(ctx.x, ["relations", relation, "set_by"]) in [nil, []] ->
        p(
          path,
          :create_producer,
          [kind, relation],
          "#{kind}.create.#{key}: #{relation} must lead to one fact at most (max_outgoing 1) and be set by nobody by hand (set_by)"
        )

      true ->
        []
    end
  end

  defp late(_ctx, _kind, nil, _path), do: []

  defp late(ctx, kind, late, path) do
    keys(late, ~w(after while label), path) ++
      field(ctx, kind, is_map(late) && late["after"], path) ++
      field(ctx, kind, is_map(late) && late["while"], path)
  end

  defp condition(ctx, kind, rule, path, progress?) do
    allowed =
      if progress?, do: ~w(over field own while), else: ~w(by over through field value shows)

    rule = if is_map(rule), do: rule, else: %{}

    target =
      cond do
        rule["over"] -> (rel(ctx, rule["over"]) || %{})["from"] || []
        rule["through"] -> (rel(ctx, rule["through"]) || %{})["to"] || []
        true -> [kind]
      end

    keys(rule, allowed, path) ++
      if(rule["own"], do: field(ctx, kind, rule["own"], path), else: []) ++
      Enum.flat_map(List.wrap(rule["while"]), &condition(ctx, kind, &1, path ++ ["while"], false)) ++
      if(rule["by"], do: relation(ctx, rule["by"], kind, path), else: []) ++
      if(rule["over"], do: relation(ctx, rule["over"], kind, "to", path), else: []) ++
      if(rule["through"], do: relation(ctx, rule["through"], kind, path), else: []) ++
      if rule["field"] do
        Enum.flat_map(target, fn k ->
          field(ctx, k, rule["field"], path) ++
            if(Map.has_key?(rule, "value"),
              do: values(ctx, k, %{rule["field"] => [rule["value"]]}, path),
              else: []
            )
        end)
      else
        []
      end
  end

  defp connector(_ctx, _kind, nil, _path), do: []

  defp connector(ctx, kind, c, path) do
    names = is_map(c) && c["names"]

    keys(c, ~w(system address fields until names), path) ++
      if(c["address"], do: field(ctx, kind, c["address"], path), else: []) ++
      Enum.flat_map(Map.keys(c["fields"] || %{}), &field(ctx, kind, &1, path)) ++
      values(ctx, kind, c["until"], path) ++
      if is_map(names) do
        keys(names, ~w(field relation when), path ++ ["names"]) ++
          field(ctx, kind, names["field"], path ++ ["names"]) ++
          relation(ctx, names["relation"], kind, "to", path ++ ["names"]) ++
          values(ctx, kind, names["when"], path ++ ["names"])
      else
        []
      end
  end

  defp authority(_ctx, _kind, nil, _path), do: []

  defp authority(ctx, kind, rule, path) do
    by = rel(ctx, rule["by"]) || %{}
    decider = rule["decider"]

    keys(
      rule,
      ~w(when by kind agent_kind decider only_kind_when delegated_by error writes writer_error also),
      path
    ) ++
      values(ctx, kind, rule["writes"], path) ++
      values(ctx, kind, rule["when"], path) ++
      relation(ctx, rule["by"], kind, path) ++
      if(rule["kind"] in (by["to"] || []),
        do: [],
        else:
          p(
            path,
            :authority_kind,
            [kind, rule["by"], rule["kind"]],
            "#{kind}.authority: #{rule["by"]} does not point at #{rule["kind"]}"
          )
      ) ++
      Enum.flat_map(List.wrap(rule["only_kind_when"]), &values(ctx, kind, &1, path)) ++
      if(Map.has_key?(rule, "agent_kind") and rule["agent_kind"] not in (by["to"] || []),
        do:
          p(
            path,
            :authority_agent_kind,
            [kind, rule["agent_kind"]],
            "#{kind}.authority: invalid agent kind"
          ),
        else: []
      ) ++
      decider(ctx, kind, decider, path ++ ["decider"]) ++
      if(rule["delegated_by"], do: relation(ctx, rule["delegated_by"], kind, path), else: [])
  end

  defp decider(_ctx, _kind, nil, _path), do: []

  defp decider(ctx, kind, d, path) do
    via = rel(ctx, d["relation"]) || %{}
    fingerprint = d["fingerprint"] || %{}

    keys(d, ~w(gate relation kind fingerprint), path) ++
      if(text?(d["gate"]), do: [], else: p(path, :decider_gate, [], "decider needs a gate")) ++
      relation(ctx, d["relation"], kind, "to", path) ++
      entity(ctx, d["kind"], path) ++
      if(d["kind"] in (via["from"] || []),
        do: [],
        else:
          p(
            path,
            :decider_relation,
            [d["relation"], d["kind"]],
            "decider relation must come from its verdict kind"
          )
      ) ++
      keys(fingerprint, ~w(fields relations), path ++ ["fingerprint"]) ++
      Enum.flat_map(List.wrap(fingerprint["fields"]), &field(ctx, kind, &1, path)) ++
      Enum.flat_map(List.wrap(fingerprint["relations"]), &relation(ctx, &1, kind, path))
  end

  defp layering(_ctx, _kind, nil, _path), do: []

  defp layering(ctx, kind, rule, path) do
    banned = rule["not"] || %{}

    keys(rule, ~w(relation field not error), path) ++
      if((rel(ctx, rule["relation"]) || %{})["to"] == [kind],
        do: [],
        else:
          p(
            path,
            :layering_relation,
            [kind, rule["relation"]],
            "#{kind}.layering: #{rule["relation"]} must point at #{kind}"
          )
      ) ++
      field(ctx, kind, rule["field"], path) ++
      values(ctx, kind, %{rule["field"] => Map.keys(banned)}, path) ++
      Enum.flat_map(Map.values(banned), &values(ctx, kind, %{rule["field"] => &1}, path))
  end

  defp frozen(_ctx, _kind, nil, _path), do: []

  defp frozen(ctx, kind, rule, path) do
    keys(rule, ~w(when only tallied error), path) ++
      values(ctx, kind, rule["when"], path) ++
      values(ctx, kind, rule["only"], path) ++
      Enum.flat_map(List.wrap(rule["tallied"]), fn name ->
        case get_in(ctx.x, ["entities", kind, "properties", name, "set_by"]) do
          ["flow"] -> []
          _ -> tallied(kind, name, path)
        end
      end)
  end

  # Only a field Flow alone writes may change on a frozen fact without a listed value.
  defp tallied(kind, name, path),
    do:
      p(
        path,
        :tallied_writer,
        [kind, name],
        "#{kind}.frozen.tallied: #{name} is no field only Flow writes (set_by: [:flow])"
      )

  defp sealed(_ctx, _kind, nil, _path), do: []

  defp sealed(ctx, kind, rule, path) do
    keys(rule, ~w(once links error once_error), path) ++
      if(Map.get(rule, "links", "once") == "once",
        do: [],
        else: p(path, :sealed_links, [kind], "#{kind}.sealed.links: expected once")
      ) ++
      Enum.flat_map(List.wrap(rule["once"]), fn name ->
        if prop(ctx, kind, name), do: [], else: relation(ctx, name, kind, path)
      end)
  end

  defp replaces(_ctx, _kind, nil, _path), do: []

  defp replaces(ctx, kind, rule, path) do
    keys(rule, ~w(relation when of set error), path) ++
      if((rel(ctx, rule["relation"]) || %{})["to"] == [kind],
        do: [],
        else:
          p(
            path,
            :replaces_relation,
            [kind, rule["relation"]],
            "#{kind}.replaces: #{rule["relation"]} must point at #{kind}"
          )
      ) ++
      values(ctx, kind, rule["when"], path) ++
      values(ctx, kind, rule["of"], path) ++ values(ctx, kind, rule["set"], path)
  end

  # -- Relations ------------------------------------------------------------------------

  defp relations(ctx) do
    {problems, _parents} =
      Enum.reduce(ctx.x["relations"] || %{}, {[], %{}}, fn {name, note}, {ps, parents} ->
        path = ["relations", name]

        case rel(ctx, name) do
          spec when is_map(spec) and is_map(note) ->
            {parent_ps, parents} =
              if note["parent"] do
                Enum.reduce(spec["from"] || [], {[], parents}, fn kind, {pp, acc} ->
                  if Map.has_key?(acc, kind),
                    do:
                      {pp ++ p(path, :parent_twice, [kind], "ambiguous parent for #{kind}"), acc},
                    else: {pp, Map.put(acc, kind, name)}
                end)
              else
                {[], parents}
              end

            {ps ++ parent_ps ++ relation_rules(ctx, name, spec, note, path), parents}

          _ ->
            {ps ++ relation(ctx, name, path), parents}
        end
      end)

    problems
  end

  defp relation_rules(ctx, name, spec, note, path) do
    component = note["component"]
    limit = note["limit"]
    review = note["review"]

    keys(
      note,
      ~w(parent add component set_by limit actions only_target requires_completed_children closes_parent review guard),
      path
    ) ++
      if is_map(component) do
        template = component["key"]

        keys(component, ~w(key values), path ++ ["component"]) ++
          if(text?(template) and byte_size(template) <= 2048,
            do: [],
            else:
              p(
                path,
                :component_key,
                [name],
                "#{name}: component key template must be nonempty text within 2048 bytes"
              )
          ) ++
          case spec["to"] do
            [target] ->
              Enum.flat_map(Map.keys(component["values"] || %{}), &field(ctx, target, &1, path))

            _ ->
              p(path, :component_target, [name], "#{name}: component needs one target kind")
          end
      else
        if(Map.has_key?(note, "component"),
          do:
            p(
              path,
              :component_key,
              [name],
              "#{name}: component key template must be nonempty text within 2048 bytes"
            ),
          else: []
        )
      end ++
      if is_map(limit) do
        keys(limit, ~w(max field values error), path ++ ["limit"]) ++
          Enum.flat_map(
            spec["from"] || [],
            &values(ctx, &1, %{limit["field"] => limit["values"]}, path)
          )
      else
        []
      end ++
      if is_map(review) do
        keys(review, ~w(field value label), path ++ ["review"]) ++
          Enum.flat_map(
            spec["to"] || [],
            &values(ctx, &1, %{review["field"] => [review["value"]]}, path)
          )
      else
        []
      end ++
      only_target(ctx, spec, note["only_target"], path ++ ["only_target"]) ++
      if(Map.has_key?(note, "guard"),
        do: relation_guard(ctx, spec, note["guard"], path ++ ["guard"]),
        else: []
      ) ++
      actions(ctx, spec, note["actions"] || %{}, path ++ ["actions"])
  end

  defp relation_guard(ctx, spec, guard, path) when is_map(guard) do
    kind = guard["kind"]
    equal = guard["equal"]

    keys(guard, ~w(kind equal not_false error), path) ++
      entity(ctx, kind, path) ++
      if(kind in (spec["from"] || []),
        do: [],
        else: p(path, :guard_kind, [kind], "guard kind must be a source of the relation")
      ) ++
      case equal do
        [left, right] ->
          field(ctx, kind, left, path) ++ field(ctx, kind, right, path)

        _ ->
          p(path, :guard_equal, [], "guard equal needs exactly two fields")
      end ++
      field(ctx, kind, guard["not_false"], path) ++
      if((prop(ctx, kind, guard["not_false"]) || %{})["type"] == "boolean",
        do: [],
        else: p(path, :guard_boolean, [], "guard not_false needs a boolean field")
      ) ++
      if(text?(guard["error"]), do: [], else: p(path, :guard_error, [], "guard needs an error"))
  end

  defp relation_guard(_ctx, _spec, _guard, path),
    do: p(path, :guard_shape, [], "guard needs kind, equal, not_false and error")

  defp only_target(_ctx, _spec, nil, _path), do: []

  defp only_target(ctx, spec, only, path) do
    keys(
      only,
      ~w(error also delegated proposer mover fields fields_error senders sender_error),
      path
    ) ++
      Enum.flat_map(spec["from"] || [], fn kind ->
        case is_map(only) && only["mover"] do
          mover when is_binary(mover) -> relation(ctx, mover, kind, path ++ ["mover"])
          _ -> []
        end
      end) ++
      only_proposer(ctx, spec, is_map(only) && only["proposer"], path ++ ["proposer"]) ++
      target_fields(ctx, spec, only, path ++ ["fields"]) ++
      case is_map(only) && only["delegated"] do
        nil ->
          []

        false ->
          []

        %{"owner" => %{} = owner} = delegated ->
          at = path ++ ["delegated"]

          keys(delegated, ~w(by owner), at) ++
            keys(owner, ~w(via relation), at ++ ["owner"]) ++
            Enum.flat_map(spec["from"] || [], fn kind ->
              relation(ctx, delegated["by"], kind, at) ++
                relation(ctx, owner["via"], kind, at)
            end) ++
            Enum.flat_map((rel(ctx, owner["via"]) || %{})["to"] || [], fn kind ->
              relation(ctx, owner["relation"], kind, at ++ ["owner"])
            end)

        _ ->
          p(
            path ++ ["delegated"],
            :only_target_delegated,
            path,
            "#{Enum.join(path, ".")}.delegated: needs by and owner (via, relation)"
          )
      end
  end

  # The proposer takes the relation only when handed it: `by` (the proposer relation, from
  # the kinds the relation starts at), `delegated` (the old delegation, same kinds),
  # `owner` (`via` from those kinds; `relation`, the holder, `forwarded` and `sender` from
  # where `via` leads), `error`.
  defp only_proposer(_ctx, _spec, falsy, _path) when falsy in [nil, false], do: []

  defp only_proposer(ctx, spec, %{"owner" => %{} = owner} = rule, path) do
    keys(rule, ~w(by delegated owner error), path) ++
      keys(owner, ~w(via relation forwarded sender), path ++ ["owner"]) ++
      Enum.flat_map(spec["from"] || [], fn kind ->
        Enum.flat_map(
          Enum.reject([rule["by"], rule["delegated"], owner["via"]], &is_nil/1),
          &relation(ctx, &1, kind, path)
        )
      end) ++
      Enum.flat_map((rel(ctx, owner["via"]) || %{})["to"] || [], fn kind ->
        Enum.flat_map(
          [owner["relation"], owner["forwarded"], owner["sender"]],
          &relation(ctx, &1, kind, path ++ ["owner"])
        )
      end)
  end

  defp only_proposer(_ctx, _spec, _rule, path),
    do:
      p(
        path,
        :only_target_proposer,
        path,
        "#{Enum.join(path, ".")}: needs by and owner (via, relation, forwarded, sender)"
      )

  # The fields only the target sets are fields of the kinds the relation starts at.
  defp target_fields(ctx, spec, %{"fields" => fields}, path) do
    for name <- List.wrap(fields),
        kind <- spec["from"] || [],
        problem <- field(ctx, kind, name, path),
        do: problem
  end

  defp target_fields(_ctx, _spec, _only, _path), do: []

  # A relation's page actions: `set`, `remove` (label, key, help), and on an assignment's
  # holder relation `forward` (to whom: `to`, kinds it leads to; `with` fields of the kinds
  # it starts at; `sender`, the relation from those kinds that records who moved it) and
  # `back` (to that `sender`, with `reasons`, each a `value` and `label`, `message: true`
  # when one is required, `options: true` when offered only on a single choice open to an
  # answer).
  defp actions(ctx, spec, actions, path) do
    keys(actions, ~w(set remove forward back), path) ++
      Enum.flat_map(if(is_map(actions), do: actions, else: %{}), fn {action_name, action} ->
        at = path ++ [action_name]

        keys(action, action_keys(action_name), at) ++
          for(
            prop <- List.wrap(is_map(action) && action["with"]),
            kind <- spec["from"] || [],
            problem <- field(ctx, kind, prop, path),
            do: problem
          ) ++
          for(
            to <- List.wrap(is_map(action) && action["to"]),
            to not in (spec["to"] || []),
            problem <- p(at, :action_to, [to], "#{to} is not a kind the relation leads to"),
            do: problem
          ) ++
          for(
            sender <-
              List.wrap(is_map(action) && action["sender"]) ++
                List.wrap(is_map(action) && action["forwarded"]),
            kind <- spec["from"] || [],
            problem <- relation(ctx, sender, kind, at),
            do: problem
          ) ++
          Enum.flat_map(List.wrap(is_map(action) && action["reasons"]), fn reason ->
            keys(reason, ~w(value label message options), at ++ ["reasons"]) ++
              if(is_map(reason) and text?(reason["value"]) and text?(reason["label"]),
                do: [],
                else: p(at, :reason, [], "a reason needs a value and a label")
              )
          end)
      end)
  end

  defp action_keys("forward"), do: ~w(key label to with sender forwarded cause help)
  defp action_keys("back"), do: ~w(key label sender reasons cause help)
  defp action_keys(_), do: ~w(key label help)

  defp progress(%{x: %{"progress" => progress}} = ctx) do
    path = ["progress"]
    order = (is_map(progress) && progress["order"]) || []

    known =
      for({_, spec} <- ctx.types, v <- spec["values"] || [], do: v) ++
        [get_in(progress, ["to_test", "value"])]

    keys(progress, ~w(order done_label to_test), path) ++
      if(length(order) == length(Enum.uniq(order)) and Enum.all?(order, &(&1 in known)),
        do: [],
        else: p(path, :progress_order, [], "progress order has duplicate or unknown values")
      ) ++
      if(is_map(progress) and progress["to_test"],
        do: keys(progress["to_test"], ~w(value label), path ++ ["to_test"]),
        else: []
      )
  end

  defp progress(_ctx), do: []

  defp read_first(%{x: %{"read_first" => spec}} = ctx) do
    path = ["read_first"]
    anchors = (rel(ctx, spec["through"]) || %{})["to"] || []

    keys(spec, ~w(title through then standing tags text), path) ++
      relation(ctx, spec["through"], path) ++
      case anchors do
        [anchor] ->
          relation(ctx, spec["then"], anchor, path) ++
            Enum.flat_map(List.wrap(spec["standing"]), fn group ->
              keys(group, ~w(title first when), path ++ ["standing"]) ++
                values(ctx, anchor, group["when"], path)
            end) ++
            Enum.flat_map(
              List.wrap(spec["tags"]) ++ [spec["text"]],
              &field(ctx, anchor, &1, path)
            )

        _ ->
          p(
            path,
            :read_first_through,
            [spec["through"]],
            "read_first.through: must point at one kind"
          )
      end
  end

  defp read_first(_ctx), do: []

  defp runtime(ctx) do
    runtime = ctx.x["runtime"] || %{}
    path = ["runtime"]

    keys(runtime, ~w(turn agent), path) ++
      if(
        runtime != %{} and not (Map.has_key?(runtime, "turn") and Map.has_key?(runtime, "agent")),
        do: p(path, :runtime_mappings, [], "runtime requires both turn and agent mappings"),
        else: []
      ) ++
      if(runtime["agent"],
        do: keys(runtime["agent"], ~w(cannot_run), path ++ ["agent"]),
        else: []
      ) ++
      turn(ctx, runtime, path)
  end

  defp turn(ctx, %{"turn" => turn} = runtime, path) do
    path = path ++ ["turn"]
    kind = turn["kind"]

    missing =
      for k <- ~w(state machine lease activity why ended_at outcome),
          not Map.has_key?(turn, k),
          do: k

    keys(
      turn,
      ~w(kind key on by state running ended machine lease activity why ended_at outcome attempt title model),
      path
    ) ++
      entity(ctx, kind, path) ++
      Enum.flat_map(missing, &p(path, :turn_missing, [&1], "runtime.turn: missing #{&1}")) ++
      for(
        k <- ~w(state machine lease activity why ended_at outcome title model),
        Map.has_key?(turn, k),
        problem <- field(ctx, kind, turn[k], path),
        do: problem
      ) ++
      values(ctx, kind, %{turn["state"] => [turn["running"], turn["ended"]]}, path) ++
      relation(ctx, turn["on"], kind, path) ++
      relation(ctx, turn["by"], kind, path) ++
      for agent <- (rel(ctx, turn["by"]) || %{})["to"] || [],
          runtime["agent"],
          problem <- field(ctx, agent, runtime["agent"]["cannot_run"], path),
          do: problem
  end

  defp turn(_ctx, _runtime, _path), do: []

  defp scope(%{x: %{"scope" => value}} = ctx) do
    path = ["scope"]
    spec = if is_map(value), do: value, else: %{}
    through = spec["through"]
    names = if is_list(through), do: through, else: []
    relations = Enum.map(names, &rel(ctx, &1)) |> Enum.filter(&is_map/1)
    anchors = Enum.map(~w(product project program), &spec[&1])
    reachable = scope_reachable(relations, MapSet.new(anchors))

    keys(value, ~w(product project program through), path) ++
      Enum.flat_map(anchors, &entity(ctx, &1, path)) ++
      if(is_list(through) and through != [] and Enum.uniq(through) == through,
        do: [],
        else:
          p(
            path,
            :scope_through,
            [],
            "scope.through must be a non-empty list of distinct relations"
          )
      ) ++
      Enum.flat_map(names, &relation(ctx, &1, path)) ++
      for(
        name <- names,
        spec = rel(ctx, name),
        is_map(spec),
        not Enum.any?(spec["to"] || [], &MapSet.member?(reachable, &1)),
        problem <-
          p(path, :scope_ancestry, [name], "scope relation #{name} does not reach a scope kind"),
        do: problem
      )
  end

  defp scope(_ctx), do: []

  defp scope_reachable(relations, known) do
    next =
      Enum.reduce(relations, known, fn relation, acc ->
        if Enum.any?(relation["to"] || [], &MapSet.member?(acc, &1)),
          do: Enum.reduce(relation["from"] || [], acc, &MapSet.put(&2, &1)),
          else: acc
      end)

    if MapSet.equal?(known, next), do: known, else: scope_reachable(relations, next)
  end

  # The machines a Runtime runs work on (`machines`): the machine's kind and its fields;
  # its upgrades, each of one machine (`of`), with the step it is at, the steps it ends
  # in, and the step and reason it failed at; the attempts at work, each on one machine
  # (`on`) and of a piece of work (`of`, to a kind whose `work.of` names what it is
  # part of, and whose `work.stage` field, when given, says the stage it is at), with the
  # slot, machine, start, end and result fields.
  defp machines(%{x: %{"machines" => m}} = ctx) do
    path = ["machines"]
    m = if is_map(m), do: m, else: %{}
    kind = m["kind"]
    part = fn key -> if is_map(m[key]), do: m[key], else: %{} end
    {up, at, work} = {part.("upgrades"), part.("attempts"), part.("work")}
    {up_path, at_path, work_path} = {path ++ ["upgrades"], path ++ ["attempts"], path ++ ["work"]}
    work_kinds = (rel(ctx, work["of"]) || %{})["from"] || []

    keys(ctx.x["machines"], ~w(kind configuration policy_version upgrades attempts work), path) ++
      entity(ctx, kind, path) ++
      Enum.flat_map(~w(configuration policy_version), &field(ctx, kind, m[&1], path)) ++
      keys(m["upgrades"], ~w(kind of build step ended failed_step reason), up_path) ++
      entity(ctx, up["kind"], up_path) ++
      Enum.flat_map(~w(build failed_step reason), &field(ctx, up["kind"], up[&1], up_path)) ++
      values(ctx, up["kind"], %{up["step"] => up["ended"]}, up_path) ++
      relation(ctx, up["of"], up["kind"], up_path) ++
      relation(ctx, up["of"], kind, "to", up_path) ++
      keys(m["attempts"], ~w(kind on of slot machine started ended result), at_path) ++
      entity(ctx, at["kind"], at_path) ++
      Enum.flat_map(
        ~w(slot machine started ended result),
        &field(ctx, at["kind"], at[&1], at_path)
      ) ++
      relation(ctx, at["on"], at["kind"], at_path) ++
      relation(ctx, at["on"], kind, "to", at_path) ++
      relation(ctx, at["of"], at["kind"], at_path) ++
      if(Enum.any?((rel(ctx, at["of"]) || %{})["to"] || [], &(&1 in work_kinds)),
        do: [],
        else:
          p(
            at_path,
            :machines_work,
            [at["of"], work["of"]],
            "machines.attempts.of: #{inspect(at["of"])} must lead to a kind that has work.of #{inspect(work["of"])}"
          )
      ) ++
      keys(m["work"], ~w(of stage), work_path) ++
      relation(ctx, work["of"], work_path) ++
      for(
        target <- (rel(ctx, at["of"]) || %{})["to"] || [],
        Map.has_key?(work, "stage"),
        problem <- field(ctx, target, work["stage"], work_path),
        do: problem
      )
  end

  defp machines(_ctx), do: []
end
