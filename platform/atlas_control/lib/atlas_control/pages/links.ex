defmodule AtlasControl.Pages.Links do
  @moduledoc false

  require AtlasControl.Blocks, as: Blocks

  alias AtlasControl.Pages.Forms
  alias AtlasControl.Pages.Frame
  alias AtlasControl.Pages.Kinds
  alias AtlasControl.Pages.Values
  # Set or remove the links of one association; the change becomes a fact with its note.
  @doc false
  def page({:links, kind, key, relation}, kind, k, m, [answer | targets], form) do
    back = AtlasControl.Pages.path({:item, kind, key})
    r = Kinds.rel(m, relation) || Kinds.missing_relation(relation)
    name = r.label
    change = change_action(m, relation)

    title =
      if change,
        do: "#{change.label} #{Values.label(k, fact_of(answer, key))}",
        else: "#{String.capitalize(name)}: #{key}"

    case answer do
      %{"fact" => nil} ->
        Frame.missing(
          title,
          "#{key} does not exist (any more).",
          AtlasControl.Pages.path({:list, kind})
        )

      %{"fact" => fact} ->
        cond do
          kind not in r.from ->
            Frame.missing(title, "#{k.label} has no #{name}.", back)

          not may_link?(m, relation, form[:by], form[:by_kind]) ->
            why =
              cond do
                r.set_by -> "only a #{Enum.join(r.set_by, " or ")} sets it"
                r.only_target -> r.only_target.error || "not by this client"
                true -> "it says what the fact belongs under"
              end

            Frame.missing(title, "#{String.capitalize(name)} is not set here: #{why}.", back)

          true ->
            current = Enum.join(get_in(fact, ["links", relation]) || [], ", ")
            # The fields the change also asks (`with`), as the fact holds them.
            with_fields = if change, do: change.with, else: []

            held =
              for name <- with_fields,
                  into: %{},
                  do: {name, Values.to_text(get_in(fact, ["values", name]))}

            values = Map.merge(Map.put(held, "to", current), form[:values] || %{})

            form_block =
              Blocks.form(
                title: title,
                inputs:
                  [
                    Blocks.input(name: "_key", label: "Id", kind: "readonly", value: key),
                    link_input(r, values["to"], targets)
                  ] ++
                    Forms.inputs(k, values, only: with_fields) ++
                    [
                      Blocks.input(
                        name: "note",
                        label: "Note",
                        kind: "multiline",
                        value: values["note"],
                        hint: "Why; kept with the change"
                      )
                    ],
                submit_label: "Save",
                submit_to: AtlasControl.Pages.call_to({:links, kind, key, relation}),
                cancel_to: back,
                errors: form[:errors] || []
              )

            Frame.page(title, back, [form_block])
        end

      %{"error" => _} = failed ->
        Frame.unavailable(failed, back)
    end
  end

  # Link the fact to the client itself (Accept), after asking; refused, with why, while it
  # may not (as the page shows it: another client), or it is linked already.
  def page({:set, kind, key, relation} = route, kind, k, m, answers, form) do
    back = AtlasControl.Pages.path({:item, kind, key})
    r = Kinds.rel(m, relation) || Kinds.missing_relation(relation)
    label = (r.set && r.set.label) || String.capitalize(r.label)
    title = "#{label} #{key}"

    case hd(answers) do
      %{"fact" => nil} ->
        Frame.missing(
          title,
          "#{key} does not exist (any more).",
          AtlasControl.Pages.path({:list, kind})
        )

      %{"fact" => fact} ->
        problem =
          if may_link?(m, relation, form[:by], form[:by_kind]),
            do: set_problem(m, route, answers),
            else: "#{String.capitalize(r.label)} is not set here: #{why_not(r)}."

        case problem do
          nil ->
            confirm =
              Blocks.confirm(
                title: "#{title}?",
                text: "#{key}: #{Values.label(k, fact)} will be #{r.label} #{form[:by]}.",
                confirm_label: label,
                confirm_to: AtlasControl.Pages.call_to(route),
                cancel_to: back
              )

            Frame.page(title, back, [confirm])

          problem ->
            Frame.missing(title, problem, back)
        end

      %{"error" => _} = failed ->
        Frame.unavailable(failed, back)
    end
  end

  # Remove the link (Reopen); a note says why, and is kept with the fact that removes it.
  def page({:remove, kind, key, relation} = route, kind, _k, m, [answer | rest], form) do
    back = AtlasControl.Pages.path({:item, kind, key})
    r = Kinds.rel(m, relation) || Kinds.missing_relation(relation)
    # The owner's answer that removes it (reject): also when it is not set (IS-Atlas-56).
    as_answer =
      case answer do
        %{"fact" => %{} = fact} ->
          parts = AtlasControl.Pages.item_parts(m, kind, rest)

          todo =
            m.module.todo(
              kind,
              fact,
              AtlasControl.Pages.parts_by_kind(parts),
              AtlasControl.Pages.viewer(form)
            )

          Enum.find((todo && todo.answers) || [], &(&1.remove == relation))

        _ ->
          nil
      end

    label =
      (as_answer && as_answer.label) || (r.remove && r.remove.label) || "Remove #{r.label}"

    title = "#{label} #{key}"

    case answer do
      %{"fact" => nil} ->
        Frame.missing(
          title,
          "#{key} does not exist (any more).",
          AtlasControl.Pages.path({:list, kind})
        )

      %{"fact" => fact} ->
        cond do
          not may_link?(m, relation, form[:by], form[:by_kind]) ->
            Frame.missing(title, "#{title} is not done here: #{why_not(r)}.", back)

          (get_in(fact, ["links", relation]) || []) == [] and as_answer == nil ->
            Frame.missing(title, "#{key} has no #{r.label}.", back)

          true ->
            form_block =
              Blocks.form(
                title: title,
                inputs: [
                  Blocks.input(name: "_key", label: "Id", kind: "readonly", value: key),
                  Blocks.input(
                    name: "note",
                    label: "Note",
                    kind: "multiline",
                    value: (form[:values] || %{})["note"],
                    required: true,
                    hint: "Why; kept with the fact that removes it"
                  )
                ],
                submit_label: label,
                submit_to: AtlasControl.Pages.call_to(route),
                cancel_to: back,
                errors: form[:errors] || []
              )

            Frame.page(title, back, [form_block])
        end

      %{"error" => _} = failed ->
        Frame.unavailable(failed, back)
    end
  end

  defp link_input(%{one: true}, value, [_ | _] = targets) do
    facts = Enum.flat_map(targets, &(&1["facts"] || []))

    Blocks.input(
      name: "to",
      label: "To",
      kind: "choice",
      value: value,
      choices:
        [Blocks.choice(value: "", label: "— none")] ++
          for(
            fact <- Enum.sort_by(facts, &Values.key_order(&1["key"])),
            do: Blocks.choice(value: fact["key"], label: fact["key"])
          )
    )
  end

  defp link_input(_r, value, _targets),
    do:
      Blocks.input(
        name: "to",
        label: "To",
        kind: "text",
        value: value,
        hint: "Keys, separated by commas; empty removes them"
      )

  @doc """
  Whether a client that is `by` (a fact of kind `by_kind`, or nil) may set or remove the
  links of `relation`: a client may set it (`Kinds.settable_relation?/3`), and when the model
  says only one of the facts it points at does (`only_target`), `by` is one of that kind,
  or a client the rule names in `also` (a migration).
  """
  def may_link?(m, relation, by, by_kind) do
    r = Kinds.rel(m, relation) || Kinds.missing_relation(relation)

    Kinds.settable_relation?(m, relation, by) and
      case r.only_target do
        %{} = only -> by in only.also or by_kind in r.to
        _ -> true
      end
  end

  defp why_not(r), do: (r.only_target && r.only_target.error) || "not by this client"

  @doc """
  Why the fact of `route` (`{:set, kind, key, relation}`) cannot be linked to the client,
  or nil: it has no such relation, or is linked already. `answers` are Facts' answers to
  the route's reads, the fact first. Whether the client may, and whatever else the model
  rules about the link, Facts checks.
  """
  def set_problem(m, {:set, kind, key, relation}, [answer | _]) do
    r = Kinds.rel(m, relation) || Kinds.missing_relation(relation)
    fact = answer["fact"] || %{}
    linked = get_in(fact, ["links", relation]) || []

    cond do
      kind not in r.from -> "#{key} has no #{r.label}"
      linked != [] -> "#{key} is #{r.label} #{Enum.join(linked, ", ")} already."
      true -> nil
    end
  end

  @doc """
  The answer of the state the work on the fact is presented in that links the fact to
  the one who answers through `relation` (its change's `self`), as the presentation's
  todo declares it (`%{"values", "self", "label", "note"}`, as the model's `answer/4`
  gives one), or nil. Setting `relation` on the page (Accept) writes what that answer
  writes, by whoever may set it, so the run moves as when the owner answers. `answers` are
  Facts' answers to the route's reads, the fact first.
  """
  def self_answer(m, kind, relation, [%{"fact" => fact} | rest]) when is_map(fact) do
    parts = for {_kind, _k, part, _made} <- AtlasControl.Pages.item_parts(m, kind, rest), do: part

    Enum.find_value([fact | parts], fn written ->
      with %{"actionable" => true, "todo" => %{} = todo} <- written["presentation"],
           %{"change" => %{} = change} = answer <-
             Enum.find(todo["answers"] || [], &(get_in(&1, ["change", "self"]) == relation)) do
        %{
          "values" => change["values"] || %{},
          "self" => relation,
          "label" => answer["label"],
          "note" => false
        }
      else
        _ -> nil
      end
    end)
  end

  def self_answer(_m, _kind, _relation, _answers), do: nil

  @doc """
  The action that changes an association whether a link is there or not (`%{label, key,
  with, cause}`), or nil.
  """
  def change_action(m, relation),
    do: (Kinds.rel(m, relation) || Kinds.missing_relation(relation)).change

  @doc """
  The cause of a change made through `change_action/2`: the note, when one is given, as it
  is given; else its `cause` with {to} (the keys, or nobody) and {by} filled in. Nil when
  there is neither.
  """
  def change_cause(_change, _keys, _by, note) when is_binary(note) and note != "", do: note

  def change_cause(%{cause: cause}, keys, by, _note) when is_binary(cause) do
    to = if keys == [], do: "nobody", else: Enum.join(keys, ", ")
    cause |> String.replace("{to}", to) |> String.replace("{by}", to_string(by))
  end

  def change_cause(_change, _keys, _by, _note), do: nil

  # The fact a read answered, or one with only its key (to title a page that says it is gone).
  defp fact_of(%{"fact" => %{} = fact}, _key), do: fact

  defp fact_of(_answer, key), do: %{"key" => key, "values" => %{}}

  @doc "The keys a links form's `to` names; none removes the links."
  def link_keys(text) do
    text |> to_string() |> String.split(~r/[,\s]+/, trim: true) |> Enum.uniq()
  end
end
