defmodule AtlasControl.Pages.AnswerPage do
  @moduledoc false

  require AtlasControl.Blocks, as: Blocks

  alias AtlasControl.Pages.Frame
  alias AtlasControl.Pages.Kinds
  alias AtlasControl.Pages.Links
  alias AtlasControl.Pages.Supervision
  alias AtlasControl.Pages.Values

  @doc false
  def page({:answer, kind, key, name} = route, kind, _k, m, answers, form) do
    back = AtlasControl.Pages.path({:item, kind, key})
    errors = items_read_errors(m, kind, answers)
    form = Map.update(form, :errors, errors, &(&1 ++ errors))

    case renderable_answer(m, kind, name, answers, form) do
      nil ->
        Frame.missing(
          key,
          "This answer is only available to the current owner in this state.",
          back
        )

      %{hand_over: true, choices: %{}} = answer ->
        title = "#{answer.label} #{key} to…"
        d = delegation(m, kind, answer, answers, form)
        Frame.page(title, back, [delegate_form(m, route, title, d, form, back)])

      answer ->
        title = "#{answer.label} #{key}"

        # A note it needs is asked with its own question when it has one ("What is your
        # alternative?"); given without, the form asks it again.
        block =
          if answer.note do
            Blocks.form(
              title: title,
              inputs: [
                Blocks.input(
                  name: "note",
                  label: Map.get(answer, :prompt) || "Note",
                  kind: "multiline",
                  required: true,
                  value: (form[:values] || %{})["note"]
                )
              ],
              submit_label: answer.label,
              submit_to: AtlasControl.Pages.call_to(route),
              cancel_to: back,
              errors: form[:errors] || []
            )
          else
            Blocks.confirm(
              title: "#{title}?",
              text: title,
              confirm_label: answer.label,
              confirm_to: AtlasControl.Pages.call_to(route),
              cancel_to: back
            )
          end

        Frame.page(title, back, [block])
    end
  end

  # A delegation's form (D-0106): to whom, nothing chosen until the viewer chooses: its
  # proposer, who decides as the viewer delegates, or, when the page can hand it over,
  # someone else, then asked whom.
  defp delegate_form(m, route, title, d, form, back) do
    values = form[:values] || %{}
    words = d.answer.choices
    other? = d.handing != nil and d.delegates != []
    kinds = Kinds.delegate_kinds(m, elem(route, 1))
    whom_k = (length(kinds) == 1 && Kinds.kind(m, hd(kinds))) || nil

    to =
      Blocks.input(
        name: "to",
        label: "To",
        kind: "choice",
        required: true,
        value: values["to"],
        choices:
          [Blocks.choice(value: "proposer", label: d.proposer, help: words.change.help)] ++
            if(other?,
              do: [
                Blocks.choice(
                  value: "other",
                  label: words.hand_over.label,
                  help: words.hand_over.help
                )
              ],
              else: []
            )
      )

    whom =
      Blocks.input(
        name: "whom",
        label: (whom_k && whom_k.label) || "Whom",
        kind: "choice",
        required: true,
        value: values["whom"],
        shown_when: Blocks.input_condition(name: "to", value: "other"),
        choices:
          for(
            p <- Enum.sort_by(d.delegates, &Values.key_order(&1["key"])),
            do: Blocks.choice(value: p["key"], label: "#{p["key"]}: #{Values.label(whom_k, p)}")
          )
      )

    Blocks.form(
      title: title,
      inputs: [to | if(other?, do: [whom], else: [])],
      submit_label: d.answer.label,
      submit_to: AtlasControl.Pages.call_to(route),
      cancel_to: back,
      errors: form[:errors] || []
    )
  end

  @doc "Why answers cannot be given when a page's configured items could not be read."
  def items_problem(m, kind, [_fact | answers]) do
    with %{page: %{"items" => %{"relation" => name}}} <- Kinds.kind(m, kind),
         i when is_integer(i) <-
           Enum.find_index(Kinds.child_relations(m, kind), &(elem(&1, 0) == name)),
         answer <- Enum.at(answers, i),
         false <- match?(%{"facts" => facts} when is_list(facts), answer) do
      "The items could not be read. Try again before answering."
    else
      _ -> nil
    end
  end

  def items_problem(_m, _kind, _answers), do: nil

  defp items_read_errors(m, kind, [_fact | answers]) do
    with %{page: %{"items" => %{"relation" => name}}} <- Kinds.kind(m, kind),
         i when is_integer(i) <-
           Enum.find_index(Kinds.child_relations(m, kind), &(elem(&1, 0) == name)),
         %{"error" => error} when is_binary(error) <- Enum.at(answers, i) do
      [error]
    else
      _ -> []
    end
  end

  defp items_read_errors(_, _, _), do: []

  @doc """
  The owner's answer `name` (one that writes a change), or one the state offers the viewer
  as whom the fact links (`AtlasControl.Pages.ItemPage.offers/4`, its producer), from fresh item reads; or nil.
  """
  def declared_answer(m, kind, "_restart-" <> run, answers, form) do
    case restart_offer(m, kind, answers, form) do
      %{run: ^run} = offer -> Map.put(offer, :note, false)
      _ -> nil
    end
  end

  def declared_answer(m, kind, name, answers, form) do
    if items_problem(m, kind, answers) == nil,
      do: renderable_answer(m, kind, name, answers, form)
  end

  defp renderable_answer(m, kind, "_restart-" <> _run = name, answers, form),
    do: declared_answer(m, kind, name, answers, form)

  defp renderable_answer(m, kind, name, [%{"fact" => fact} | rest], form) when is_map(fact) do
    parts = AtlasControl.Pages.parts_by_kind(AtlasControl.Pages.item_parts(m, kind, rest))

    owners =
      case m.module.todo(kind, fact, parts, AtlasControl.Pages.viewer(form)) do
        %{answers: answers} -> answers
        _ -> []
      end

    Enum.find(
      owners ++ m.module.offers(kind, fact, parts, answer_viewer(m, form)),
      &((Map.get(&1, :name) || &1.key) == name and &1.change)
    )
  end

  defp renderable_answer(_, _, _, _, _), do: nil

  @doc "The viewer for relation-offered answers, including the configured decider fallback."
  def answer_viewer(m, form), do: Map.put(AtlasControl.Pages.viewer(form), :decider, decider(m))

  @doc """
  A delegation (D-0106: an owner's answer that writes a change and hands the work over
  too, Delegate), as its form offers it, from fresh answer-page reads (`AtlasControl.Pages.reads/2`):
  `%{answer, proposer, delegates, handing}`. `proposer` is its change's choice, `{relation}`
  in it the keys the fact links through it (left out with its brackets when none);
  `delegates` the facts its decider may delegate it to (the kind's `delegate_kinds`), the
  viewer not among them; `handing` the page's own hand-over the other one is given
  through, `{kind, key, relation}` of the component it changes, nil when the viewer may not.
  """
  def delegation(m, kind, answer, [%{"fact" => fact} | rest] = answers, form) do
    n = length(Kinds.delegate_kinds(m, kind))

    delegates =
      for %{"facts" => facts} <- Enum.take(answers, -n),
          n > 0,
          p <- facts,
          p["key"] != form[:by],
          do: p

    handing =
      Enum.find_value(AtlasControl.Pages.item_parts(m, kind, rest), fn {part_kind, _k, part,
                                                                        _made} ->
        Enum.find_value(Kinds.associations(m, part_kind), fn r ->
          if r.change != nil and
               Links.may_link?(m, r.name, form[:by], form[:by_kind]),
             do: {part_kind, part["key"], r.name}
        end)
      end)

    %{
      answer: answer,
      proposer: fill_links(answer.choices.change.label, fact),
      delegates: delegates,
      handing: handing
    }
  end

  @doc """
  What a delegation's form sends (`raw`: its `to`, and `whom`), as `delegation/5`
  offered it: `{:answer, name}` to the proposer (the answer's own change), `{:link, kind,
  key, relation, whom}` to someone else (the page's own hand-over to them), or
  `{:error, why}` without a choice the form offered.
  """
  def delegate_submit(d, raw) do
    case {raw["to"], d.handing} do
      {"proposer", _} ->
        {:answer, d.answer.key}

      {"other", {kind, key, relation}} ->
        if raw["whom"] in Enum.map(d.delegates, & &1["key"]),
          do: {:link, kind, key, relation, raw["whom"]},
          else: {:error, "Choose whom to delegate it to."}

      _ ->
        {:error, "Choose to whom you delegate it."}
    end
  end

  # A text with each `{relation}` the keys the fact links through it; one it links none
  # through is left out, with the brackets around it.
  defp fill_links(text, fact) do
    Regex.replace(~r/( ?\()?\{(\w+)\}(\))?/, text, fn _whole, open, relation, close ->
      case get_in(fact, ["links", relation]) || [] do
        [] -> ""
        keys -> open <> Enum.join(keys, ", ") <> close
      end
    end)
  end

  def restart_offer(m, kind, answers, form) do
    case answer_item(m, kind, answers) do
      %{"fact" => fact, "parts" => parts} ->
        m.module.restart(kind, fact, parts, AtlasControl.Pages.viewer(form), restart_actors(m))

      _ ->
        nil
    end
  end

  @doc false
  def restart_actors(m) do
    Map.get_lazy(m, :actors, fn -> configured_restart_actors(m) end)
  end

  @doc """
  The key of the configured decider: as the model's owners name it, else as the
  environment's settings give it (`"actors": {"decider": …}`); nil when neither does.
  """
  def decider(m) do
    case get_in(restart_actors(m), ["decider", "key"]) do
      key when is_binary(key) -> key
      _ -> configured_decider()
    end
  end

  defp configured_decider do
    case AtlasBus.Actors.configured() do
      %{"decider" => key} when is_binary(key) and key != "" -> key
      _ -> nil
    end
  end

  defp configured_restart_actors(m) do
    configured = AtlasBus.Actors.configured() || %{}

    for {role, kind} <- m.module.actors(),
        key = configured[to_string(role)] || configured[role],
        is_binary(key),
        into: %{},
        do: {to_string(role), %{"kind" => kind, "key" => key}}
  end

  @doc false
  def restart_actions(m, kind, fact, parts, form) do
    case m.module.restart(
           kind,
           fact,
           AtlasControl.Pages.parts_by_kind(parts),
           AtlasControl.Pages.viewer(form),
           restart_actors(m)
         ) do
      nil ->
        []

      offer ->
        [
          Blocks.action(
            label: offer.label,
            key: offer.key,
            to: AtlasControl.Pages.path({:answer, kind, fact["key"], "_restart-" <> offer.run}),
            button: Supervision.button(offer.label),
            help: Map.get(offer, :help) || offer.label
          )
        ]
    end
  end

  @doc "The item an answer is given on, as the model's `answer/4` takes it: the fact and its parts."
  def answer_item(m, kind, [%{"fact" => fact} | rest]) when is_map(fact),
    do: %{
      "fact" => fact,
      "parts" => AtlasControl.Pages.parts_by_kind(AtlasControl.Pages.item_parts(m, kind, rest))
    }

  def answer_item(_m, _kind, _answers), do: %{}

  # Each answer that writes a change, or sets or removes an association of the fact, as an
  # action to its page, with what it does by name (`icon`) and in full (`help`; an option's
  # its card words). One that only hands the work over (`hand_over`, D-0106) is the page's
  # own hand-over (`handing`: Hand to…), under the answer's label and key; none when the
  # page offers none. One that also changes (a delegation) opens its own form.
  @doc false
  def answer_actions(_kind, _fact, nil, _handing), do: []

  def answer_actions(kind, fact, todo, handing) do
    changes =
      for a <- todo.answers,
          a.change or Map.get(a, :hand_over) == true,
          action = answer_action(kind, fact, a, handing),
          action != nil,
          do: action

    changes =
      case {todo.answers, changes} do
        {[%{name: _, label: label} | _], [first | _]} ->
          # `0` is the recommended choice 1 again: the same page, call and note.
          changes ++
            [
              Map.merge(Map.delete(first, "button"), %{
                "label" => "Recommended: " <> label,
                "key" => "0"
              })
            ]

        _ ->
          changes
      end

    changes ++
      for a <- todo.answers,
          {op, relation} <- [{:set, a.set}, {:remove, a.remove}],
          is_binary(relation),
          do:
            Blocks.action(
              label: a.label,
              key: a.key,
              to: AtlasControl.Pages.path({op, kind, fact["key"], relation}),
              button: Supervision.button(a.label),
              help: Map.get(a, :help) || a.label
            )
  end

  defp answer_action(kind, fact, %{change: true} = a, _handing),
    do:
      Blocks.action(
        label: a.label,
        key: a.key,
        to: AtlasControl.Pages.path({:answer, kind, fact["key"], Map.get(a, :name) || a.key}),
        button: Supervision.button(a.label),
        icon: Map.get(a, :icon),
        help: Map.get(a, :help) || if(!a[:name], do: a.label),
        # One that needs a note (a decline) opens its form to ask for it first.
        submit_to:
          if(a[:name] && !a.note,
            do: AtlasControl.Pages.call_to({:answer, kind, fact["key"], a.name})
          )
      )

  defp answer_action(_kind, _fact, a, handing) do
    case Enum.find(handing, &(&1["key"] == a.key)) || List.first(handing) do
      nil ->
        nil

      action ->
        Map.merge(action, %{
          "label" => a.label,
          "key" => a.key,
          "button" => Supervision.button(a.label),
          "icon" => Map.get(a, :icon) || action["icon"],
          "help" => Map.get(a, :help) || action["help"]
        })
        |> Map.reject(fn {_, v} -> v == nil end)
    end
  end
end
