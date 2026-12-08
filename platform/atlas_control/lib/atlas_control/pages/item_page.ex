defmodule AtlasControl.Pages.ItemPage do
  @moduledoc false

  require AtlasControl.Blocks, as: Blocks

  alias AtlasControl.Pages.AnswerPage
  alias AtlasControl.Pages.Decision
  alias AtlasControl.Pages.Frame
  alias AtlasControl.Pages.ItemDetails
  alias AtlasControl.Pages.Kinds
  alias AtlasControl.Pages.Links
  alias AtlasControl.Pages.Panel
  alias AtlasControl.Pages.RelatedLists
  alias AtlasControl.Pages.Supervision
  alias AtlasControl.Pages.Todo
  alias AtlasControl.Pages.Values
  @doc false
  def page({:item, kind, key}, kind, k, m, [answer | child_answers], form) do
    case answer do
      %{"fact" => nil} ->
        Frame.missing(
          "#{k.label} #{key}",
          "#{key} does not exist (any more).",
          AtlasControl.Pages.path({:list, kind})
        )

      %{"fact" => fact} ->
        back =
          AtlasControl.Pages.path(
            AtlasControl.Pages.owner(m, kind, answer) || AtlasControl.Pages.up(m, kind, fact)
          )

        relations = Kinds.child_relations(m, kind)
        parts = AtlasControl.Pages.item_parts(m, kind, child_answers)
        work = Supervision.work_presentation(m, kind, fact, parts)

        todo =
          m.module.todo(
            kind,
            fact,
            AtlasControl.Pages.parts_by_kind(parts),
            AtlasControl.Pages.viewer(form)
          )

        {next, more} = offered(m, kind, k, fact, child_answers, form)

        next =
          readable_item_actions(m, kind, fact, parts, form, todo, [answer | child_answers], next)

        {child_answers, rest} = Enum.split(child_answers, length(relations))
        {cause_answers, _part_answers} = Enum.split(rest, length(Kinds.cause_fields(m)))

        target_map = RelatedLists.related_targets([answer | child_answers] ++ rest)

        fields =
          [Blocks.pair(label: "Id", value: key)] ++
            ItemDetails.own_fields(k, fact, k.hidden) ++
            Enum.flat_map(parts, fn {_part_kind, part_k, part, made} ->
              ItemDetails.own_fields(part_k, part, made ++ part_k.hidden)
            end) ++
            Enum.map(RelatedLists.parents(m, kind, fact), fn {label, keys} ->
              Blocks.pair(label: label, value: Enum.join(keys, ", "))
            end) ++
            Values.progress_pair(m, k, fact) ++
            Values.review_pair(fact) ++
            RelatedLists.linked(m, kind, fact) ++
            Enum.flat_map(parts, fn {part_kind, _k, part, _made} ->
              RelatedLists.linked(m, part_kind, part)
            end) ++
            Supervision.supervisor_pair(m, kind, work) ++
            Supervision.waiting_pair(work) ++
            Values.copy(answer["copy"])

        # Beside what its owner decides, only what says something about the fact:
        # its title says its key; then its own fields that are filled but its title, who it
        # is for and from whom since when, and what it reaches. Agents read the rest with
        # `atlas get`.
        details_fields =
          Enum.reject(
            ItemDetails.own_fields(k, fact, [k.primary | k.hidden]),
            &(&1["value"] == "—")
          ) ++
            Values.progress_pair(m, k, fact) ++
            Values.review_pair(fact) ++
            RelatedLists.linked(m, kind, fact) ++
            Enum.flat_map(parts, fn {part_kind, _k, part, _made} ->
              RelatedLists.linked(m, part_kind, part)
            end) ++
            Supervision.supervisor_pair(m, kind, work) ++
            Supervision.waiting_pair(work) ++
            Values.copy(answer["copy"])

        # The flow's next step, the page's actions, which a client shows with the page's
        # title; everything else (`offered/6`) in an `actions` block of its own.
        item =
          Blocks.item(
            title: "#{k.label} #{key}: #{Values.label(k, fact)}",
            fields: fields,
            actions: AtlasControl.Pages.page_actions(next),
            links: RelatedLists.links(k, fact)
          )

        # Where its owner decides (the to-do has answers, or a panel), what is judged is
        # what is under it that anyone may put there (not what only a layer links, such as
        # its runs): those lists say what each one is about.
        panel = todo && Map.get(todo, :panel)
        deciding = todo != nil and (todo.answers != [] or panel != nil)

        {judged, lists} =
          relations
          |> Enum.zip(child_answers)
          |> Enum.zip(RelatedLists.create_keys(m, kind))
          # A list of what points here through an association shows only when it has some;
          # where its owner decides, never the fact's own components (its Assignment).
          |> Enum.reject(fn {{{_relation, from, _r}, answer}, create_key} ->
            (create_key == nil and match?(%{"facts" => []}, answer)) or
              (deciding and Enum.any?(parts, &(elem(&1, 0) == from)))
          end)
          |> Enum.map(fn {{{relation, from, r}, child_answer}, _create_key} ->
            judged = deciding and r.parent and r.set_by == nil

            {judged,
             {Kinds.list_id(relation, from, r),
              RelatedLists.child_list(m, {relation, from, r}, child_answer, judged, form[:by])}}
          end)
          |> Enum.split_with(&elem(&1, 0))

        judged = Enum.map(judged, &elem(&1, 1))

        # Two parts, by what they hold, never how they look: the main part (the fact
        # itself, and later what is said about it) and the related part (the related
        # lists, what names it as its cause, then the facts it points at). Each list in a
        # section that carries its title. A client lays the parts out as it sees fit.
        # Where its owner decides, not the fact's own components (its Assignment, and whom
        # that names): its details say for whom it is.
        component = fn "parent:" <> name ->
          deciding and
            Enum.all?(Kinds.rel(m, name).to, fn to -> Enum.any?(parts, &(elem(&1, 0) == to)) end)
        end

        parents = RelatedLists.parent_lists(m, kind, fact, target_map, form[:by])

        references =
          Enum.map(lists, &elem(&1, 1)) ++
            RelatedLists.cause_lists(m, key, cause_answers, form[:by]) ++
            Enum.reject(parents, &component.(elem(&1, 0))) ++
            if(deciding,
              do: [],
              else:
                Enum.flat_map(parts, fn {part_kind, _k, part, _made} ->
                  RelatedLists.parent_lists(m, part_kind, part, target_map, form[:by])
                end)
            )

        sections =
          for {id, {title, _list}} <- references, do: Blocks.section(id, id, title: title)

        lists = for {id, {_title, list}} <- references, do: {id, list}

        # Where its owner decides: the fact as its details (`details_fields`), with what it
        # refers to, in a part of role details after what is decided; a client shows it
        # beside that when there is room, else under it. The part is titled Details; the
        # item no title of its own (the header has key and title), and no field whose text
        # a main block already shows (`head`).
        details = fn item, head ->
          shown = Values.shown_texts(head)

          item
          |> put_in(["props", "title"], "")
          |> put_in(
            ["props", "fields"],
            Enum.reject(details_fields, &(Values.normalize_text(&1["value"]) in shown))
          )
        end

        carried = carried_step(m, key, form)

        cond do
          carried != nil ->
            # A To-Do that carries a step of another fact's work (`carried_step/3`): the
            # To-Do (its key and title), then where its owner decides on that fact, as that
            # fact's own page shows it, each answer given on that fact; never the To-Do's own
            # answers, which Flow gives as the step ends. Then the To-Do's other actions and
            # its details (its instructions among them).
            own = ["0" | Enum.map((todo && todo.answers) || [], & &1.key)]

            others =
              Enum.reject(
                Enum.reject(next, &(&1["key"] in own)) ++ more,
                &(&1["key"] in carried.keys)
              )

            head =
              [
                {"to_do",
                 Blocks.header(
                   eyebrow: String.upcase(k.label),
                   key: key,
                   title: Values.label(k, fact),
                   icon: Kinds.kind_icon(m, kind)
                 )}
              ] ++ carried.head

            detail_content =
              [{"item", item |> put_in(["props", "actions"], []) |> details.(head)}] ++
                for({id, {_title, list}} <- judged, do: {id, list}) ++ lists

            Frame.page(
              "#{k.label} #{key}",
              back,
              head ++ others_block(others) ++ detail_content,
              ItemDetails.details_part(detail_content) ++ sections
            )

          is_map(Map.get(k, :page)) and Map.drop(k.page, ["details"]) != %{} ->
            spec = k.page

            {_tone, since} =
              Values.status(fact, for({_, _, part, _} <- parts, do: part) ++ [fact], form[:by])

            state =
              for name <- List.wrap(spec["state"]),
                  f = Kinds.field(k, name),
                  f != nil,
                  value = fact["values"][name],
                  value not in [nil, ""],
                  do: Values.show(f, value)

            intro = get_in(spec, ["intro", "field"])
            text = if intro, do: Values.to_text(fact["values"][intro]), else: ""
            related = Enum.zip(relations, child_answers)
            item_relation = get_in(spec, ["items", "relation"])

            item_state =
              if Supervision.in_span?(m, kind, work) and Supervision.supervisor(work) == [] and
                   work["waiting_for"] == nil,
                 do: "pick_up",
                 else: work["state"]

            {primary, remaining} =
              related
              |> Enum.map(fn {{relation, from, r} = rel, child_answer} ->
                {title, list} = RelatedLists.child_list(m, rel, child_answer, false, form[:by])
                id = Kinds.list_id(relation, from, r)
                rows = list["props"]["rows"]

                list =
                  if relation == item_relation do
                    empty =
                      if match?(%{"facts" => facts} when is_list(facts), child_answer),
                        do:
                          get_in(spec, ["items", "empty", item_state]) || list["props"]["empty"],
                        else: list["props"]["empty"]

                    list
                    |> put_in(["props", "title"], title)
                    |> put_in(["props", "empty"], empty)
                    |> put_in(
                      ["props", "aside"],
                      if(rows == [],
                        do: nil,
                        else:
                          "#{Enum.count(rows, &(&1["tone"] == "done"))} of #{length(rows)} done"
                      )
                    )
                  else
                    list
                  end

                {relation == item_relation, {id, {title, list}}}
              end)
              |> Enum.split_with(&elem(&1, 0))

            primary = Enum.map(primary, &elem(&1, 1))

            remaining =
              Enum.map(remaining, &elem(&1, 1)) ++
                RelatedLists.cause_lists(m, key, cause_answers, form[:by]) ++
                RelatedLists.parent_lists(m, kind, fact, target_map, form[:by]) ++
                Enum.flat_map(parts, fn {part_kind, _k, part, _made} ->
                  RelatedLists.parent_lists(m, part_kind, part, target_map, form[:by])
                end)

            header =
              Blocks.header(
                eyebrow: String.upcase(k.label),
                key: key,
                title: Values.label(k, fact),
                icon: Kinds.kind_icon(m, kind),
                detail: if(state == [], do: nil, else: Enum.join(state, " · ")),
                since: since
              )

            {panel_blocks, remaining_next} =
              Panel.readable_panel_blocks(
                {AnswerPage.items_problem(m, kind, [answer | child_answers]), m},
                kind,
                key,
                fact,
                todo,
                panel,
                related,
                next
              )

            todo_blocks = if todo && !panel, do: [{"todo", Todo.todo_item(todo)}], else: []

            answer_blocks =
              Todo.page_answer_blocks(
                remaining_next,
                todo,
                offers(m, kind, fact, parts, form),
                panel_blocks
              )

            item =
              item
              |> ItemDetails.without_page_content(k, spec, fact)
              |> ItemDetails.without_page_answers(panel, remaining_next)

            detail_blocks = ItemDetails.page_details_with_actions(m, k, spec, item)

            content =
              [{"header", header}] ++
                if(text == "",
                  do: [],
                  else: [
                    {"intro",
                     Blocks.text(
                       text: text,
                       syntax: Map.get(Kinds.field(k, intro) || %{}, :syntax)
                     )}
                  ]
                ) ++
                for(
                  name <- List.wrap(spec["sections"]),
                  f = Kinds.field(k, name),
                  f != nil,
                  value = fact["values"][name],
                  value not in [nil, ""],
                  do:
                    {"section-" <> name,
                     Blocks.text(
                       label: f.label,
                       text: Values.to_text(value),
                       syntax: Map.get(f, :syntax)
                     )}
                ) ++
                todo_blocks ++
                for({id, {_title, list}} <- primary, do: {id, list}) ++
                panel_blocks ++
                answer_blocks ++
                others_block(more) ++
                detail_blocks ++
                for({id, {_title, list}} <- remaining, do: {id, list})

            markup =
              ItemDetails.details_part(
                detail_blocks ++ for({id, {_title, list}} <- remaining, do: {id, list})
              ) ++
                for({id, {title, _list}} <- remaining, do: Blocks.section(id, id, title: title))

            Frame.page("#{k.label} #{key}", back, content, markup)

          deciding and todo.section[:steps] != nil ->
            # A to-do with steps, as a stack of simple blocks: its header, why, each step,
            # its answers and the page's next steps; what is judged; then the details,
            # without what the steps already show.
            %{steps: %{from: from}} = todo.section
            shown = for f <- k.fields, f.name == from, do: f.label

            head =
              Todo.todo_blocks(todo, key, Values.label(k, fact), next)
              |> Frame.iconed(Kinds.kind_icon(m, kind))

            item =
              item
              |> details.(head)
              |> update_in(["props", "fields"], fn fields ->
                Enum.reject(fields, &(&1["label"] in shown))
              end)
              |> put_in(["props", "actions"], [])

            detail_blocks =
              if is_list(get_in(k, [:page, "details"])),
                do: ItemDetails.page_detail_blocks(m, k, k.page, item),
                else: [{"item", item}]

            detail_markup = ItemDetails.details_part(detail_blocks ++ lists) ++ sections

            content =
              head ++
                others_block(more) ++
                for({id, {_title, list}} <- judged, do: {id, list}) ++
                detail_blocks ++ lists

            markup =
              for({id, {title, _list}} <- judged, do: Blocks.section(id, id, title: title)) ++
                detail_markup

            Frame.page("#{k.label} #{key}", back, content, markup)

          deciding ->
            # A page where its owner decides is one stretch, top down: the to-do and its
            # answers, the panel the model declares for its state, or a choice as a stack
            # of simple blocks (`Decision.decision_blocks/3`) with the page's other next steps as
            # its answers; the page's other actions; what is judged (the section of the
            # fact the state names, the facts under it, but those the panel lists); then the
            # details.
            choice = Map.get(todo, :choice)

            {head, judged, item} =
              deciding_head(
                {m, kind, key, fact, todo, k},
                {panel, choice},
                relations,
                child_answers,
                next,
                judged,
                item
              )

            detail_item = details.(item, head)

            {detail_item, detail_blocks, technical} =
              Decision.decision_details(m, k, fact, detail_item, panel == nil and is_map(choice))

            groups = panel && panel["detail_groups"]

            detail_content =
              if is_list(groups),
                do:
                  ItemDetails.panel_detail_blocks(m, k, groups, detail_item) ++
                    detail_blocks ++ lists ++ technical,
                else: [{"item", detail_item}] ++ detail_blocks ++ lists ++ technical

            detail_markup = ItemDetails.details_part(detail_content) ++ sections

            content =
              Frame.iconed(head, Kinds.kind_icon(m, kind)) ++
                others_block(more) ++
                for({id, {_title, list}} <- judged, do: {id, list}) ++
                detail_content

            markup =
              for({id, {title, _list}} <- judged, do: Blocks.section(id, id, title: title)) ++
                detail_markup

            Frame.page("#{k.label} #{key}", back, content, markup)

          true ->
            head =
              Decision.decision_read_blocks(k, fact, key)
              |> Frame.iconed(Kinds.kind_icon(m, kind))

            {content, markup} =
              read_item_page(m, k, fact, item, head, others_block(more), lists, sections)

            # Its owner's part first: what to do (IS-Atlas-54).
            {content, markup} =
              case todo do
                nil ->
                  {content, markup}

                todo ->
                  {[{"todo", Todo.todo_item(todo)} | content],
                   [Blocks.part("todo", "todo", title: todo.words.title, role: "todo") | markup]}
              end

            Frame.page("#{k.label} #{key}", back, content, markup)
        end

      %{"error" => _} = failed ->
        Frame.unavailable(failed, AtlasControl.Pages.path({:list, kind}))
    end
  end

  # Deprecated (contract 0.34.0, no page links here): a fact's secondary menu, what its
  # page offers besides the flow's next step, which the page now shows itself.
  def page({:more, kind, key}, kind, k, m, [answer | rest], form) do
    title = "More… #{key}"

    case answer do
      %{"fact" => nil} ->
        Frame.missing(
          title,
          "#{key} does not exist (any more).",
          AtlasControl.Pages.path({:list, kind})
        )

      %{"fact" => fact} ->
        {_next, more} = offered(m, kind, k, fact, rest, form)

        Frame.page(title, AtlasControl.Pages.path({:item, kind, key}), [
          Blocks.item(
            title: "#{k.label} #{key}: #{Values.label(k, fact)}",
            fields: [],
            actions: more
          )
        ])

      %{"error" => _} = failed ->
        Frame.unavailable(failed, AtlasControl.Pages.path({:item, kind, key}))
    end
  end

  defp readable_item_actions(m, kind, fact, parts, form, todo, answers, next) do
    if AnswerPage.items_problem(m, kind, answers) do
      blocked =
        Enum.map((todo && todo.answers) || [], & &1.key) ++
          Enum.map(offers(m, kind, fact, parts, form), & &1.key)

      Enum.reject(next, &(&1["key"] in blocked))
    else
      next
    end
  end

  # What a fact's page offers, `{next, more}`, as the page's reads answered it (the fact's
  # answer is not among `rest`): the flow's next step (the owner's answers, the restart,
  # Pick up and Retry), and everything else (`others_block/1`). Nothing raw
  # where the flow covers it: no Delete where Remove ends the run instead, no change of
  # who has a supervised flow's work while nobody picked it up (D-0099), and no Create of
  # what a flow makes under it, nor on a page its kind declares (`page`: its list's own
  # create is the only one). An action on the same key as a next step gives way to it,
  # and Pick up or Retry to an owner's answer of the same label: a state's own Retry
  # (back to the step that failed, IS-Atlas-134) stands for the span's. An answer that
  # hands the work over (Delegate, D-0106) stands for the page's own hand-over. The next
  # steps include the answers the state offers the viewer as whom the fact links (`offers/4`).
  defp offered(m, kind, k, fact, rest, form) do
    parts = AtlasControl.Pages.item_parts(m, kind, rest)
    work = Supervision.work_presentation(m, kind, fact, parts)

    todo =
      m.module.todo(
        kind,
        fact,
        AtlasControl.Pages.parts_by_kind(parts),
        AtlasControl.Pages.viewer(form)
      )

    part_answers =
      Enum.drop(rest, length(Kinds.child_relations(m, kind)) + length(Kinds.cause_fields(m)))

    {picks, supervising} =
      Supervision.supervision_actions(
        m,
        kind,
        fact,
        work,
        Supervision.candidates(m, kind, part_answers),
        form
      )

    span? = kind in Supervision.span_kinds(m)

    handing =
      if span? and Supervision.supervisor(work) == [],
        do: [],
        else:
          Enum.flat_map(parts, fn {part_kind, _k, part, _made} ->
            link_actions(m, part_kind, part, form)
          end)

    offered_answers = picked_up_offers(m, kind, fact, parts, form, work)

    answers =
      AnswerPage.answer_actions(kind, fact, todo, handing) ++
        AnswerPage.answer_actions(kind, fact, %{answers: offered_answers}, [])

    answered = Enum.map(answers, & &1["label"])

    next =
      answers ++
        AnswerPage.restart_actions(m, kind, fact, parts, form) ++
        Enum.reject(picks, &(&1["label"] in answered))

    delegating? = todo != nil and Enum.any?(todo.answers, &Map.get(&1, :hand_over))
    creates = if Map.get(k, :page), do: [], else: create_actions(m, kind, fact["key"])

    more =
      supervising ++
        fact_actions(m, k, fact, form, span? and is_binary(work["run"])) ++
        link_actions(m, kind, fact, form) ++
        if(delegating?, do: [], else: handing) ++ creates

    keys = Enum.map(next, & &1["key"])
    {next, Enum.reject(more, &(&1["key"] in keys))}
  end

  defp picked_up_offers(m, kind, fact, parts, form, work) do
    if Supervision.in_span?(m, kind, work) and Supervision.supervisor(work) == [] and
         work["waiting_for"] == nil,
       do: [],
       else: offers(m, kind, fact, parts, form)
  end

  # The answers the state of the work on the fact offers the viewer as whom it links.
  @doc false
  def offers(m, kind, fact, parts, form),
    do:
      m.module.offers(
        kind,
        fact,
        AtlasControl.Pages.parts_by_kind(parts),
        AnswerPage.answer_viewer(m, form)
      )

  # Everything a fact's page offers besides the flow's next step, below its answers and
  # quieter than they are; nothing when there is nothing.
  defp others_block([]), do: []

  defp others_block(more), do: [{"actions", Blocks.actions(actions: more)}]

  # The operations and actions the model offers on a fact's page, for this client; no
  # Delete when the fact is `removed?` instead (Remove). On its own page a button needs
  # not name the kind: Update, Delete (the label, for menus and tools, keeps it).
  defp fact_actions(m, k, fact, form, removed?) do
    for action <- m.module.actions(k.name, fact, AtlasControl.Pages.viewer(form)),
        not (removed? and action == %{op: :delete}) do
      case action do
        %{op: :update} ->
          own_page(
            AtlasControl.Pages.action(
              :update,
              k,
              AtlasControl.Pages.path({:edit, k.name, fact["key"]})
            ),
            :update
          )

        %{op: :delete} ->
          own_page(
            AtlasControl.Pages.action(
              :delete,
              k,
              AtlasControl.Pages.path({:delete, k.name, fact["key"]})
            ),
            :delete
          )

        %{label: label, key: key, to: to} = a ->
          Blocks.action(
            label: label,
            key: key,
            to: to,
            icon: "open",
            button: Supervision.button(label),
            help: a[:help] || label
          )
      end
    end
  end

  defp own_page(action, op),
    do: Map.put(action, "button", elem(AtlasControl.Pages.operation(op, nil), 0))

  # A Create in each related list a fact of the kind may be made by hand in: not under a
  # relation marked to add nothing, nor an association (no create key), nor of a kind a
  # flow on `kind` makes: what its tasks create (a span's `creates`) and the subjects of
  # the runs its span holds (`with_subjects`).
  defp create_actions(m, kind, key) do
    made =
      for s <- Supervision.spans(m),
          s.subject == kind,
          made <- (s[:creates] || []) ++ (s[:with_subjects] || []),
          do: made

    for {{relation, from, r}, create_key} <-
          Enum.zip(Kinds.child_relations(m, kind), RelatedLists.create_keys(m, kind)),
        create_key != nil and r.add and AtlasControl.Pages.by_hand?(m, from, :create),
        from not in made,
        do:
          AtlasControl.Pages.action(
            :create,
            Kinds.kind(m, from) || Kinds.unknown_kind(from),
            AtlasControl.Pages.path({:new, from, {relation, key}}),
            create_key
          )
  end

  # Set or remove, as the model names them, for a client that may.
  defp link_actions(m, kind, fact, form) do
    for r <- Kinds.associations(m, kind),
        r.set != nil or r.remove != nil or r.change != nil,
        Links.may_link?(m, r.name, form[:by], form[:by_kind]),
        {action, page} <-
          [
            cond do
              r.change != nil -> {r.change, :links}
              (get_in(fact, ["links", r.name]) || []) == [] -> {r.set, :set}
              true -> {r.remove, :remove}
            end
          ],
        %{label: label, key: key} <- [action],
        do:
          Blocks.action(
            label: label,
            key: key,
            to: AtlasControl.Pages.path({page, kind, fact["key"], r.name}),
            icon: "hand_over",
            button: Supervision.button(label),
            help: action[:help] || label
          )
  end

  defp deciding_head(
         {m, kind, key, fact, todo, k},
         {panel, choice},
         relations,
         answers,
         next,
         judged,
         item
       ) do
    case panel do
      %{"choose" => true} = spec ->
        related = Enum.zip(relations, answers)

        {Panel.stuck_blocks(m, kind, key, fact, todo, spec, related, next), judged,
         put_in(item, ["props", "actions"], [])}

      %{} = spec ->
        related = Enum.zip(relations, answers)
        {block, listed} = Panel.panel_block(m, kind, key, fact, todo, spec, related)
        keys = for link <- block["props"]["links"] || [], do: link["key"]

        {[{"panel", block}], Enum.reject(judged, &(elem(&1, 0) in listed)),
         update_in(item, ["props", "links"], fn links ->
           links && Enum.reject(links, &(&1["key"] in keys))
         end)}

      nil when is_map(choice) ->
        {Decision.choice_blocks(todo, choice, key, next), judged,
         put_in(item, ["props", "actions"], [])}

      nil ->
        {Decision.fallback_decide_blocks(k, fact, key, todo, next), judged,
         put_in(item, ["props", "actions"], [])}
    end
  end

  # The step the fact `key` carries, as a To-Do Flow opens for a step of another fact's
  # work: the page of that fact, read (`form[:carried]`: its route and answers, as
  # `AtlasControl.Pages.carrier/3` named it), while Facts presents the work on it (on the
  # fact or a part) with `key` as its To-Do. `%{head, keys}`: where the viewer decides on
  # it, as its own page shows that (`deciding_head/7`: each answer given on that fact, to
  # its routes), else what it asks, read-only; and the keys of those answers. Nil else.
  defp carried_step(m, key, %{carried: {{:item, kind, carrier}, answers}} = form) do
    with [%{"fact" => %{} = fact} | rest] <- answers,
         %{} = k <- Kinds.kind(m, kind),
         parts = AtlasControl.Pages.item_parts(m, kind, rest),
         true <-
           Enum.any?(
             [fact | for({_, _, part, _} <- parts, do: part)],
             &(get_in(&1, ["presentation", "to_do"]) == key)
           ) do
      todo =
        m.module.todo(
          kind,
          fact,
          AtlasControl.Pages.parts_by_kind(parts),
          AtlasControl.Pages.viewer(form)
        )

      panel = todo && Map.get(todo, :panel)

      if todo != nil and (todo.answers != [] or panel != nil) do
        {next, _more} = offered(m, kind, k, fact, rest, form)
        next = readable_item_actions(m, kind, fact, parts, form, todo, answers, next)
        relations = Kinds.child_relations(m, kind)

        {head, _judged, _item} =
          deciding_head(
            {m, kind, carrier, fact, todo, k},
            {panel, Map.get(todo, :choice)},
            relations,
            Enum.take(rest, length(relations)),
            next,
            [],
            Blocks.item(title: "", fields: [])
          )

        %{head: Frame.iconed(head, Kinds.kind_icon(m, kind)), keys: Enum.map(next, & &1["key"])}
      else
        head =
          Decision.decision_read_blocks(k, fact, carrier)
          |> Frame.iconed(Kinds.kind_icon(m, kind))

        %{head: head, keys: []}
      end
    else
      _ -> nil
    end
  end

  defp carried_step(_m, _key, _form), do: nil

  defp read_item_page(m, %{decision_options: %{}} = k, fact, item, head, others, lists, sections),
    do: Decision.decision_read_page(m, k, fact, item, head, others, lists, sections)

  defp read_item_page(m, k, fact, item, head, others, lists, sections) do
    main =
      Blocks.part(Decision.decision_start(head), if(others == [], do: "item", else: "actions"),
        title: "Content",
        role: "main"
      )

    markup =
      case lists do
        [] ->
          [main]

        [{first, _} | _] ->
          {last, _} = List.last(lists)
          [main, Blocks.part(first, last, title: "References", role: "related")] ++ sections
      end

    {item, detail_blocks, technical} = Decision.decision_details(m, k, fact, item, false)

    {head ++ [{"item", item} | others] ++ lists ++ detail_blocks ++ technical,
     markup ++ ItemDetails.details_part(detail_blocks ++ technical)}
  end
end
