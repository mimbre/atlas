defmodule AtlasControl.Pages.Decision do
  @moduledoc false

  require AtlasControl.Blocks, as: Blocks

  alias AtlasControl.Pages.ItemDetails
  alias AtlasControl.Pages.Kinds
  alias AtlasControl.Pages.Todo
  alias AtlasControl.Pages.Values

  @doc false
  def decision_read_page(m, k, fact, item, head, others, lists, sections) do
    shown = Values.shown_texts(head)

    item =
      item
      |> put_in(["props", "title"], "Other details")
      |> update_in(["props", "fields"], fn fields ->
        Enum.reject(fields, fn pair ->
          pair["label"] == "Id" or
            (is_nil(pair["origin"]) and Values.normalize_text(pair["value"]) in ["", "—"]) or
            Values.normalize_text(pair["value"]) in shown
        end)
      end)

    choice_shown = Enum.any?(head, fn {id, _block} -> String.starts_with?(id, "option-") end)
    {item, groups, technical} = decision_details(m, k, fact, item, choice_shown)
    props = item["props"]

    other =
      if props["fields"] == [] and props["actions"] in [nil, []] and props["links"] in [nil, []],
        do: [],
        else: [{"item", item}]

    details = other ++ groups ++ technical ++ lists
    {head ++ others ++ details, ItemDetails.details_part(details) ++ sections}
  end

  # The model names the groups; full stored records remain available through Facts.
  @doc false
  def decision_details(m, k, fact, item, choice_shown) do
    case Map.get(k, :decision_options) do
      %{"details" => groups} = rule when is_list(groups) ->
        raw_names = Enum.map(~w(definition snapshot revision history), &rule[&1])
        raw_labels = for f <- k.fields, f.name in raw_names, do: f.label
        grouped_names = Enum.flat_map(groups, & &1["fields"]) ++ [rule["selected"]]

        absent_labels =
          for f <- k.fields,
              f.name in grouped_names,
              fact["values"][f.name] in [nil, ""],
              do: f.label

        fields =
          Enum.reject(
            item["props"]["fields"] || [],
            &(&1["label"] in (raw_labels ++ absent_labels))
          )

        groups =
          groups
          |> Enum.with_index()
          |> Enum.map(fn
            {first, 0} -> Map.update!(first, "fields", &(&1 ++ [rule["selected"]]))
            {group, _} -> group
          end)

        grouped_item = put_in(item, ["props", "fields"], fields)

        grouped =
          ItemDetails.page_detail_blocks(m, k, %{"details" => groups}, grouped_item)

        remaining =
          case List.keyfind(grouped, "item", 0) do
            nil -> []
            {_, block} -> block["props"]["fields"]
          end

        blocks = Enum.reject(grouped, &(elem(&1, 0) == "item"))

        history_blocks = decision_history(k, rule, fact)
        offer_blocks = decision_offer_blocks(k, rule, fact, choice_shown)

        technical =
          for name <- [rule["revision"]],
              value = get_in(fact, ["values", name]),
              value not in [nil, ""],
              field = Enum.find(k.fields, &(&1.name == name)),
              field != nil do
            {"decision-raw-#{name}",
             Blocks.item(
               title: field.label,
               fields: [Blocks.pair(label: field.label, value: value)]
             )}
          end

        {put_in(item, ["props", "fields"], remaining), blocks ++ offer_blocks ++ history_blocks,
         technical}

      _ ->
        {item, [], []}
    end
  end

  defp decision_offer_blocks(k, rule, fact, choice_shown) do
    definition = get_in(fact, ["values", rule["definition"]])
    snapshot = get_in(fact, ["values", rule["snapshot"]])

    if(choice_shown,
      do: [],
      else: offer_summary(k, definition, "decision-offer", "Options")
    ) ++
      if(snapshot == definition,
        do: [],
        else: offer_summary(k, snapshot, "decision-selected-offer", "Selected offer")
      )
  end

  defp offer_summary(_k, definition, _id, _title) when definition in [nil, ""], do: []

  defp offer_summary(k, definition, id, title) do
    fields = history_fields(k, %{"definition" => definition})
    fields = if fields == [], do: unavailable_offer(), else: fields
    [{id, Blocks.item(title: title, fields: fields)}]
  end

  defp unavailable_offer do
    [
      Blocks.pair(
        label: "Unavailable",
        value: "This stored record cannot be displayed here; read it through Facts."
      )
    ]
  end

  defp decision_history(k, rule, fact) do
    text = get_in(fact, ["values", rule["history"]])

    current = %{
      "definition" => get_in(fact, ["values", rule["definition"]]),
      "values" =>
        Map.take(fact["values"] || %{}, rule["content"] || [])
        |> Map.reject(fn {_, value} -> value in [nil, ""] end),
      "links" =>
        Map.new(rule["content_links"] || [], fn relation ->
          {relation, Enum.sort(get_in(fact, ["links", relation]) || [])}
        end)
    }

    selected_revision = get_in(fact, ["values", rule["revision"]])

    with true <- is_binary(text),
         {:ok, entries} when is_list(entries) <- JSON.decode(text) do
      entries
      |> Enum.with_index(1)
      |> Enum.flat_map(fn
        {%{} = entry, index} ->
          same =
            if is_binary(selected_revision) and selected_revision != "",
              do: entry["revision"] == selected_revision,
              else: Map.take(entry, ~w(definition values links)) == current

          if same do
            []
          else
            fields = history_fields(k, entry)
            fields = if fields == [], do: unavailable_offer(), else: fields

            [
              {"decision-history-#{index}",
               Blocks.item(title: "Earlier offer #{index}", fields: fields)}
            ]
          end

        {_entry, index} ->
          [
            {"decision-history-#{index}",
             Blocks.item(title: "Earlier offer #{index}", fields: unavailable_offer())}
          ]
      end)
    else
      _ ->
        if text in [nil, ""],
          do: [],
          else: [{"decision-history", Blocks.item(title: "History", fields: unavailable_offer())}]
    end
  end

  defp history_fields(k, entry) do
    offer =
      case entry["definition"] do
        text when is_binary(text) ->
          case JSON.decode(text) do
            {:ok, %{} = decoded} -> decoded
            _ -> %{}
          end

        _ ->
          %{}
      end

    intro = history_pairs([{"Question", offer["question"]}, {"Rationale", offer["rationale"]}])

    options =
      offer["options"]
      |> List.wrap()
      |> Enum.with_index(1)
      |> Enum.flat_map(fn
        {%{} = option, index} ->
          recommended = is_binary(offer["recommended"]) and option["id"] == offer["recommended"]
          label = "Option #{index}" <> if(recommended, do: " (recommended)", else: "")

          history_pairs([
            {label, option["text"]},
            {"Details", option["details"]},
            {"Rule", option["rule"]},
            {"Consequences", option["consequences"]}
          ])

        _ ->
          []
      end)

    values =
      for {name, value} <- Enum.sort(if(is_map(entry["values"]), do: entry["values"], else: %{})),
          is_binary(value) or is_number(value) or is_boolean(value),
          value not in [nil, ""] do
        field = Enum.find(k.fields, &(&1.name == name))
        Blocks.pair(label: if(field, do: field.label, else: name), value: Values.to_text(value))
      end

    links =
      for {name, keys} <- Enum.sort(if(is_map(entry["links"]), do: entry["links"], else: %{})),
          is_list(keys),
          keys != [],
          Enum.all?(keys, &is_binary/1) do
        relation = Enum.find(k.relations, &(&1.name == name))

        Blocks.pair(
          label: if(relation, do: String.capitalize(relation.label), else: name),
          value: Enum.join(keys, ", ")
        )
      end

    intro ++ options ++ values ++ links
  end

  defp history_pairs(pairs),
    do:
      for(
        {label, value} <- pairs,
        is_binary(value),
        value != "",
        do: Blocks.pair(label: label, value: value)
      )

  @doc false
  def fallback_decide_blocks(%{decision_options: rule} = k, fact, key, todo, next)
      when is_map(rule),
      do: legacy_decision_blocks(k, fact, key, todo, next)

  def fallback_decide_blocks(_k, _fact, _key, todo, next), do: Todo.decide_blocks(todo, next)

  # A pending decision made without an options document still has a rule to decide.
  defp legacy_decision_blocks(k, fact, key, todo, next) do
    rule = k.decision_options

    fields =
      for {label, property} <- [{"Rule", "rule"}, {"Consequences", "consequences"}],
          name = get_in(rule, ["adopt", property]),
          value = get_in(fact, ["values", name]),
          Values.normalize_text(Values.to_text(value)) not in ["", "—"],
          do: Blocks.pair(label: label, value: Values.to_text(value))

    context = get_in(fact, ["values", "context"])

    [{"header", Blocks.header(eyebrow: "YOUR DECISION", key: key, title: Values.label(k, fact))}] ++
      if(Values.normalize_text(Values.to_text(context)) in ["", "—"],
        do: [],
        else: [{"why", Blocks.text(text: context)}]
      ) ++
      if(fields == [],
        do: [],
        else: [{"decision", Blocks.item(title: "Decision", fields: fields)}]
      ) ++
      if(next == [], do: [], else: [{"answers", Todo.answers_block(next, todo.answers)}])
  end

  @doc false
  def decision_start([{id, _} | _]), do: id

  def decision_start([]), do: "item"

  # Read-only choices come from the stored offer, never from an answer or a fallback.
  @doc false
  def decision_read_blocks(%{decision_options: rule} = k, fact, key) when is_map(rule) do
    text = get_in(fact, ["values", rule["definition"]])

    case RelaDSL.DecisionOptions.decode_stored(rule, text) do
      {:ok, choice} ->
        options = RelaDSL.DecisionOptions.ordered(choice)
        alone? = length(options) == 1

        [
          {"header", Blocks.header(key: key, title: choice["question"])},
          {"why", Blocks.text(text: choice["rationale"])}
        ] ++
          for {option, n} <- Enum.with_index(options, 1),
              do: decision_read_option(option, n, choice["recommended"], alone?)

      _ ->
        [{"header", Blocks.header(key: key, title: Values.label(k, fact))}] ++
          decision_recorded_outcome(k, fact, rule)
    end
  end

  def decision_read_blocks(_k, _fact, _key), do: []

  defp decision_recorded_outcome(k, fact, rule) do
    for property <- ~w(rule consequences),
        name = get_in(rule, ["adopt", property]),
        f = Kinds.field(k, name),
        f != nil,
        value = get_in(fact, ["values", name]),
        Values.normalize_text(Values.to_text(value)) not in ["", "—"],
        do:
          {"decision-#{name}",
           Blocks.text(label: f.label, text: Values.to_text(value), syntax: Map.get(f, :syntax))}
  end

  defp decision_read_option(option, n, recommended, alone?) do
    fields =
      for {label, field} <- [{"Rule", "rule"}, {"Consequences", "consequences"}],
          is_binary(option[field]) and String.trim(option[field]) != "",
          do: Blocks.pair(label: label, value: option[field])

    {badge, _tone} = decision_read_badge(option, recommended, alone?, fields)
    fields = [Blocks.pair(label: "Details", value: option["details"]) | fields]
    fields = if badge, do: [Blocks.pair(label: "Note", value: badge) | fields], else: fields
    title = if alone?, do: option["text"], else: "#{n}. #{option["text"]}"

    {"option-#{n}", Blocks.item(title: title, fields: fields, actions: [])}
  end

  defp decision_read_badge(option, recommended, alone?, fields) do
    cond do
      alone? ->
        {nil, nil}

      option["id"] == recommended ->
        {"★ Recommended", "success"}

      is_binary(option["by"]) and fields == [] ->
        {"#{option["by"]}'s alternative, to be worked out by the proposer", nil}

      is_binary(option["by"]) ->
        {"#{option["by"]}'s alternative", nil}

      true ->
        {nil, nil}
    end
  end

  # A decision's choice (`todo.choice`): the question, why, then each alternative to adopt
  # with its rule and what follows from it, one added from whoever declined marked as
  # theirs (`by`, D-0106): until its proposer works it out it has neither, and shows none.
  # Declining is the page's own Decline (with an alternative).
  @doc false
  def choice_blocks(todo, choice, key, others) do
    adopts = choice["options"]
    chosen = Enum.filter(todo.answers, &Map.has_key?(&1, :name))

    options =
      for {option, a} <- Enum.zip(adopts, chosen) do
        %{
          text: option["text"],
          recommended: option["id"] == choice["recommended"],
          by: option["by"],
          answer: a,
          fields:
            for(
              {label, field} <- [{"Rule", "rule"}, {"Consequences", "consequences"}],
              is_binary(option[field]) and String.trim(option[field]) != "",
              do: Blocks.pair(label: label, value: option[field])
            )
        }
      end

    decision_blocks(
      [
        {"header", Blocks.header(eyebrow: "YOUR DECISION", key: key, title: choice["question"])},
        {"why", Blocks.text(text: choice["rationale"])}
      ],
      options,
      others,
      todo
    )
  end

  # A decision as a stack of simple blocks (D-0104): `intro` (its header, why, what went
  # wrong), then its adopt options as `option` blocks, the recommended one first (one an
  # earlier decider added, marked as theirs), and below them the page's answers. With one
  # adopt option its card shows no answer (`alone`): the answers start with Accept (main,
  # its answer). With more, each card has its own Choose (the recommended main, the rest
  # other). Then the decline: a decision's own Decline (D-0106: always, with an
  # alternative), or stuck work's declining option (the one given with a note); Decline
  # all when several alternatives are offered. Each answer is the page's action of the
  # same key (`others`), its call unchanged, with what it does in full (`help`: the
  # action's, else these words); the rest of `others` follow in the answers, each
  # weighing other, with its icon (Ask, Delegate).
  @doc false
  def decision_blocks(intro, options, others, todo) do
    by_key = Map.new(others, &{&1["key"], &1})
    options = Enum.filter(options, &Map.has_key?(by_key, &1.answer.key))

    {declines, adopts} = Enum.split_with(options, & &1.answer.note)
    adopts = Enum.sort_by(adopts, &(!&1.recommended))
    alone? = match?([_], adopts)

    # The decline: stuck work's declining option, else the page's own answer weighing
    # decline that is no option (a decision's Decline).
    option_keys = Enum.map(options, & &1.answer.key)

    decline =
      List.first(declines) ||
        Enum.find_value(todo.answers, fn a ->
          if a.weight == "decline" and not Map.has_key?(a, :name) and
               a.key not in option_keys and Map.has_key?(by_key, a.key),
             do: %{answer: a}
        end)

    taken = option_keys ++ if(decline, do: [decline.answer.key], else: [])

    answer = fn o, label, weight, icon, help ->
      action = by_key[o.answer.key]

      Blocks.panel_answer(
        label: label,
        key: action["key"],
        to: action["to"],
        submit_to: action["submit_to"],
        note: if(o.answer.note, do: true),
        weight: weight,
        icon: icon,
        help: action["help"] || help,
        role: action["role"]
      )
    end

    option_blocks =
      adopts
      |> Enum.with_index(1)
      |> Enum.map(fn {o, n} ->
        {badge, tone} =
          cond do
            alone? ->
              {nil, nil}

            o.recommended ->
              {"★ Recommended", "success"}

            # Not yet worked out (no Rule, no Consequences): the note says who does that.
            is_binary(o[:by]) and o.fields == [] ->
              {"#{o.by}'s alternative, to be worked out by the proposer", nil}

            is_binary(o[:by]) ->
              {"#{o.by}'s alternative", nil}

            true ->
              {nil, nil}
          end

        {"option-#{n}",
         Blocks.option(
           n: n,
           text: o.text,
           badge: badge,
           tone: tone,
           fields: o.fields,
           answer:
             answer.(
               o,
               "Choose",
               if(n == 1, do: "main", else: "other"),
               nil,
               "Choose this alternative: it becomes the decision, decided by you"
             ),
           alone: if(alone?, do: true)
         )}
      end)

    # Under several alternatives Decline all is a quiet action with its icon; under one
    # proposal Decline stands next to Accept, as a decline.
    decline_all? = not (alone? or adopts == [])

    decided =
      if(alone?,
        do: [
          answer.(
            hd(adopts),
            "Accept",
            "main",
            nil,
            "Accept it as proposed: it becomes the decision, decided by you"
          )
        ],
        else: []
      ) ++
        cond do
          decline == nil ->
            []

          decline_all? ->
            [
              answer.(decline, "Decline all", "decline", "decline", nil)
              |> Map.put(
                "help",
                "Decline every alternative and give your own: it goes back to its proposer"
              )
            ]

          true ->
            [answer.(decline, "Decline", "decline", nil, nil)]
        end

    # `0` answers the recommended option again (`AnswerPage.answer_actions/4`); its option shows it.
    rest = Enum.reject(others, &(&1["key"] in ["0" | taken]))

    answers =
      if(rest == [],
        do: [],
        else: Todo.answers_block(rest, todo.answers, false)["props"]["answers"]
      )

    intro ++
      option_blocks ++
      if(decided ++ answers == [],
        do: [],
        else: [{"answers", Blocks.answers(answers: decided ++ answers)}]
      )
  end
end
