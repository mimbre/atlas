defmodule AtlasControl.Pages.Forms do
  @moduledoc false

  require AtlasControl.Blocks, as: Blocks

  alias AtlasControl.Pages.Frame
  alias AtlasControl.Pages.Kinds
  alias AtlasControl.Pages.Supervision
  alias AtlasControl.Pages.Values
  @doc false
  def page({:new, kind, {relation, parent}} = route, kind, k, m, [], form) do
    form = Map.update(form, :values, %{relation => parent}, &Map.put(&1, relation, parent))
    %{blocks: [form_block]} = page({:new, kind}, kind, k, m, [], form)
    parent_route = {:item, AtlasControl.Pages.parent_kind(m, route), parent}
    title = "#{elem(AtlasControl.Pages.operation(:create, k), 0)} in #{parent}"

    form_block =
      form_block
      |> put_in(["props", "title"], title)
      |> update_in(
        ["props", "inputs"],
        &Enum.reject(&1, fn input -> input["name"] == relation end)
      )
      |> put_in(["props", "submit_to"], AtlasControl.Pages.call_to(route))
      |> put_in(["props", "cancel_to"], AtlasControl.Pages.path(parent_route))

    Frame.page(title, AtlasControl.Pages.path(parent_route), [form_block])
  end

  # A create asks only what the kind's create rule asks (`create_ask/4`); the id is made,
  # never typed.
  def page({:new, kind}, kind, k, m, [], form) do
    values = form[:values] || %{}
    asked = create_ask(m, kind, k, form[:by])

    form_block =
      Blocks.form(
        title: elem(AtlasControl.Pages.operation(:create, k), 0),
        inputs:
          inputs(k, values, only: asked, by: form[:by]) ++
            required_relation_inputs(m, kind, values),
        submit_label: AtlasControl.Pages.verb(:create),
        submit_to: AtlasControl.Pages.call_to({:new, kind}),
        cancel_to: AtlasControl.Pages.path({:list, kind}),
        errors: form[:errors] || []
      )

    Frame.page(
      elem(AtlasControl.Pages.operation(:create, k), 0),
      AtlasControl.Pages.path({:list, kind}),
      [form_block]
    )
  end

  def page({:edit, kind, key}, kind, k, m, [answer | parent_answers], form) do
    back = AtlasControl.Pages.path({:item, kind, key})

    case answer do
      %{"fact" => nil} ->
        Frame.missing(
          "#{AtlasControl.Pages.verb(:update)} #{key}",
          "#{key} does not exist (any more).",
          AtlasControl.Pages.path({:list, kind})
        )

      %{"fact" => fact} ->
        shown = Map.new(fact["values"] || %{}, fn {k, v} -> {k, Values.to_text(v)} end)

        values =
          shown
          |> Map.merge(parent_values(m, kind, fact))
          |> Map.merge(form[:values] || %{})

        edit = m.module.form(kind, :edit)

        form_block =
          Blocks.form(
            title: "#{AtlasControl.Pages.verb(:update)} #{key}",
            # The id is shown, never changed; nor is the field it was made from, nor a
            # guard someone else sets, which the change is made over. A field the model
            # leaves to a writer (`set_by`) is offered to a client that says it is one.
            inputs:
              [Blocks.input(name: "_key", label: "Id", kind: "readonly", value: key)] ++
                from_input(k, values) ++
                inputs(k, values, only: edit.ask ++ written_by(k, form[:by]), by: form[:by]) ++
                guard_inputs(k, values, form[:by]) ++
                parent_inputs(m, kind, values, parent_answers),
            submit_label: AtlasControl.Pages.verb(:update),
            submit_to: AtlasControl.Pages.call_to({:edit, kind, key}),
            cancel_to: back,
            errors: form[:errors] || []
          )

        Frame.page("#{AtlasControl.Pages.verb(:update)} #{key}", back, [form_block])

      %{"error" => _} = failed ->
        Frame.unavailable(failed, back)
    end
  end

  def page({:delete, kind, key}, kind, %{delete_error: error}, _m, _answers, _form)
      when is_binary(error) do
    Frame.missing("Delete #{key}", error, AtlasControl.Pages.path({:item, kind, key}))
  end

  def page({:delete, kind, key}, kind, k, m, [answer], _form) do
    back = AtlasControl.Pages.path({:item, kind, key})

    case answer do
      %{"fact" => nil} ->
        Frame.missing(
          "#{AtlasControl.Pages.verb(:delete)} #{key}",
          "#{key} does not exist (any more).",
          AtlasControl.Pages.path({:list, kind})
        )

      %{"fact" => fact} = answer ->
        # A component goes with its fact (`Kinds.components/2`), never alone.
        owners =
          for r <- Kinds.relations(m),
              is_map(r.component),
              kind in r.to,
              owner <- get_in(answer, ["incoming", r.name]) || [],
              do: owner

        held =
          if owners == [],
            do:
              Enum.reject(Supervision.children(m, kind, answer), fn {_, keys} ->
                keys == []
              end),
            else: {:part_of, owners}

        parts =
          for {relation, part_kind, _} <- Kinds.components(m, kind),
              part <- get_in(fact, ["links", relation]) || [],
              do: "#{Values.singular(m, part_kind)} #{part}"

        with_parts = if parts == [], do: "", else: ", with its #{Enum.join(parts, " and ")}"

        case held do
          {:part_of, owners} ->
            confirm =
              Blocks.confirm(
                title: "#{key} cannot be deleted",
                text: "#{key} goes with #{Enum.join(owners, ", ")}; delete that instead.",
                cancel_to: back
              )

            Frame.page("#{AtlasControl.Pages.verb(:delete)} #{key}", back, [confirm])

          [] ->
            confirm =
              Blocks.confirm(
                title: "#{elem(AtlasControl.Pages.operation(:delete, k), 0)} #{key}?",
                text:
                  "#{key}: #{Values.label(k, fact)} will be deleted#{with_parts}. " <>
                    "This cannot be undone.",
                confirm_label: AtlasControl.Pages.verb(:delete),
                confirm_to: AtlasControl.Pages.call_to({:delete, kind, key}),
                cancel_to: back
              )

            Frame.page("#{AtlasControl.Pages.verb(:delete)} #{key}", back, [confirm])

          held ->
            confirm =
              Blocks.confirm(
                title: "#{key} cannot be deleted",
                text:
                  "#{key} still has #{Supervision.counted(held)}. " <>
                    Supervision.remove_first(held),
                cancel_to: back
              )

            Frame.page("#{AtlasControl.Pages.verb(:delete)} #{key}", back, [confirm])
        end

      %{"error" => _} = failed ->
        Frame.unavailable(failed, back)
    end
  end

  defp required_relation_inputs(m, kind, values) do
    for relation <- Map.get(m.module.form(kind, :create), :required_relations, []) do
      spec = Kinds.rel(m, relation)

      Blocks.input(
        name: relation,
        label: String.capitalize(spec.label),
        kind: "text",
        value: values[relation],
        required: true,
        hint: spec.description
      )
    end
  end

  # These fields, in this order, those a user may set; and one the model leaves to a
  # writer (`set_by`, a migration say) when the client says it is that writer (`by`).
  @doc false
  def inputs(k, values, opts) do
    by = opts[:by]

    for name <- Keyword.fetch!(opts, :only), f = Kinds.field(k, name), settable?(f, by) do
      Blocks.input(
        name: f.name,
        label: f.label,
        kind: input_kind(f),
        value: values[f.name],
        required: f.required,
        hint: f.hint,
        choices: choices(f)
      )
    end
  end

  defp from_input(k, values) do
    case k.id.from do
      nil ->
        []

      name ->
        [
          Blocks.input(
            name: name,
            label: Values.humanize(name),
            kind: "readonly",
            value: values[name]
          )
        ]
    end
  end

  defp guard_inputs(k, values, by) do
    for f <- k.fields,
        f.guard and not settable?(f, by),
        do: Blocks.input(name: f.name, label: f.label, kind: "readonly", value: values[f.name])
  end

  defp settable?(f, by), do: f.settable or (is_binary(by) and by in List.wrap(f.set_by))

  # The fields the model leaves to the writer `by` (`set_by`), but for the id's own.
  defp written_by(k, by) when not is_binary(by) or is_nil(k), do: []

  defp written_by(k, by) do
    for f <- k.fields,
        not f.settable,
        by in List.wrap(f.set_by),
        f.name != k.id.from,
        do: f.name
  end

  @doc """
  The fields a create of `kind` asks the client `by`: its create rule's; a migration, which
  brings a fact over whole (a closed one closed already, so its flow imports it as such),
  also every field a change asks and those the model leaves to it (`set_by`).
  """
  def create_ask(m, kind, k, by) do
    ask = m.module.form(kind, :create).ask

    if by == "migration",
      do: Enum.uniq(ask ++ m.module.form(kind, :edit).ask ++ written_by(k, by)),
      else: ask
  end

  @doc "The parent a fact points at through each of its parent relations: `%{relation => key}`."
  def parent_values(m, kind, fact) do
    for relation <- Kinds.parent_relations(m, kind),
        [parent | _] <- [get_in(fact, ["links", relation]) || []],
        into: %{},
        do: {relation, parent}
  end

  # Where a fact can move: per parent relation a choice of every fact of the parent's
  # kind, the current parent selected. A fact that has a parent keeps one: no empty choice.
  defp parent_inputs(m, kind, values, answers) do
    for {relation, at} <- Enum.with_index(Kinds.parent_relations(m, kind)) do
      answer = Enum.at(answers, at)
      to = Kinds.parent_of(m, relation)
      to_k = Kinds.kind(m, to) || Kinds.unknown_kind(to)
      current = values[relation] || ""

      facts =
        case answer do
          %{"facts" => facts} -> Enum.sort_by(facts, &Values.key_order(&1["key"]))
          _ -> []
        end

      # The current parent stays a choice even when the list of its kind could not be read.
      choices =
        if(current == "", do: [Blocks.choice(value: "", label: "—")], else: []) ++
          if(current in ["" | Enum.map(facts, & &1["key"])],
            do: [],
            else: [Blocks.choice(value: current, label: current)]
          ) ++
          Enum.map(
            facts,
            &Blocks.choice(value: &1["key"], label: "#{&1["key"]}: #{Values.label(to_k, &1)}")
          )

      Blocks.input(
        name: relation,
        label: String.capitalize(Kinds.rel(m, relation).label),
        kind: "choice",
        value: current,
        required: current != "",
        hint: Kinds.rel(m, relation).description,
        choices: choices
      )
    end
  end

  defp input_kind(%{values: values}) when is_list(values), do: "choice"

  defp input_kind(%{type: "boolean"}), do: "boolean"

  # Text of several lines and sections, as the model marks it.
  defp input_kind(%{multiline: true}), do: "multiline"

  defp input_kind(_), do: "text"

  defp choices(%{values: values} = f) when is_list(values) do
    none = if f.required, do: [], else: [Blocks.choice(value: "", label: "—")]
    none ++ Enum.map(values, &Blocks.choice(value: &1, label: f.labels[&1] || &1))
  end

  defp choices(%{type: "boolean"}),
    do: [Blocks.choice(value: "false", label: "no"), Blocks.choice(value: "true", label: "yes")]

  defp choices(_), do: nil

  @doc """
  The next free key of a kind: its prefix plus one more than the highest number among
  `keys` (and above `after`, when an earlier try was taken), and never below its `first`
  (a ledger whose older numbers are kept for facts made later).
  """
  def next_key(k, keys, after_number \\ 0) do
    %{prefix: prefix, digits: digits, first: first} = k.id
    {:ok, pattern} = Regex.compile("^" <> Regex.escape(prefix) <> "(\\d+)$")

    highest =
      keys
      |> Enum.flat_map(fn key ->
        case Regex.run(pattern, key) do
          [_, n] -> [String.to_integer(n)]
          nil -> []
        end
      end)
      |> Enum.max(fn -> 0 end)

    number = max(max(highest, after_number) + 1, if(is_integer(first), do: first, else: 1))
    {prefix <> String.pad_leading(Integer.to_string(number), digits, "0"), number}
  end

  @doc """
  The values of a new fact: what was asked (`create_ask/4`, of the client `by`), then the
  create form's defaults for the rest.
  """
  def create_values(m, kind, raw, by \\ nil) do
    form = m.module.form(kind, :create)
    k = Kinds.kind(m, kind)
    Map.merge(form.defaults, values_for(k, Map.take(raw, create_ask(m, kind, k, by))))
  end

  @doc """
  What a create of `kind` links to who puts the fact in (`form.producer`, IS-Atlas-70),
  taken from who the client is (`viewer`: `%{by, by_kind, assists}`), never from the
  form: `{:ok, links, on_behalf}`, where `on_behalf` is nil, or `{agent, whom}` when an
  agent puts it in for whom it assists (its cause says so). The client itself when it is
  a fact of the kind the relation leads to (the user at the TUI); whom it assists when it
  is an agent. A client that is neither puts no such fact in (UC-Atlas-23: every one
  records its producer), and neither does a form that names an association nobody sets
  by hand (`set_by`), as the producer: both are refused, `{:refuse, reasons}`. A kind
  whose create names no producer links nobody (`%{}`). A kind whose create names a
  proposer (`form.proposer`, D-0106) links the client itself through it, when it is a
  fact of the kind that relation leads to and assists nobody; an agent's
  proposal links nobody there, and is not refused for it.
  """
  def put_in_by(m, kind, raw, viewer) do
    k = Kinds.kind(m, kind)
    form = m.module.form(kind, :create) || %{}
    producer = form[:producer]
    proposer = form[:proposer]

    named =
      for %{name: name, set_by: set_by} <- (k && k.relations) || [],
          set_by != nil,
          Map.has_key?(raw, name),
          do:
            if(name in [producer, proposer],
              do: "#{name} is not set in a form: it is who puts it in, taken from who you are",
              else: "#{name} is set by a #{Enum.join(set_by, " or ")}, never in a form"
            )

    rel = producer && m.relations[producer]
    proposed = proposed_links(proposer && m.relations[proposer], proposer, viewer)

    cond do
      named != [] ->
        {:refuse, named}

      rel == nil ->
        {:ok, proposed, nil}

      is_binary(viewer[:assists]) and viewer[:assists] != "" ->
        {:ok, Map.put(proposed, producer, [viewer.assists]), {viewer.by, viewer.assists}}

      is_binary(viewer[:by_kind]) and viewer.by_kind in rel.to ->
        {:ok, Map.put(proposed, producer, [viewer.by]), nil}

      true ->
        to = Enum.join(rel.to, " or ")

        {:refuse,
         [
           "#{viewer[:by] || "You"} is no #{to} and assists nobody, so a new #{String.downcase((k && k.label) || kind)} would record no producer (#{producer}): create it as a #{to}, or as an agent that assists one"
         ]}
    end
  end

  defp proposed_links(nil, _proposer, _viewer), do: %{}

  defp proposed_links(rel, proposer, viewer) do
    if viewer[:assists] in [nil, ""] and is_binary(viewer[:by_kind]) and viewer.by_kind in rel.to,
      do: %{proposer => [viewer.by]},
      else: %{}
  end

  @doc """
  Turn a form's text values into the model's types, for a fact of the kind `k`. Unknown
  names are passed on so Facts can refuse them.
  """
  def values_for(k, raw) do
    for {name, text} <- raw, name != "_key", into: %{} do
      {name, typed(k && Kinds.field(k, name), text)}
    end
  end

  defp typed(_f, ""), do: ""

  defp typed(%{type: "boolean"}, "true"), do: true

  defp typed(%{type: "boolean"}, "false"), do: false

  defp typed(%{type: "integer"}, text) do
    case Integer.parse(text) do
      {n, ""} -> n
      _ -> text
    end
  end

  # A date and time: `2026-11-04 17:00` (UTC), or any RFC 3339 instant; stored as RFC 3339
  # in UTC. Anything else is passed on, for Facts to refuse.
  defp typed(%{type: "datetime"}, text) do
    trimmed = String.trim(text)

    at =
      case DateTime.from_iso8601(trimmed) do
        {:ok, at, _offset} ->
          at

        _ ->
          case NaiveDateTime.from_iso8601(String.replace(trimmed, " ", "T") <> ":00") do
            {:ok, naive} -> DateTime.from_naive!(naive, "Etc/UTC")
            _ -> nil
          end
      end

    if at, do: at |> DateTime.truncate(:second) |> DateTime.to_iso8601(), else: text
  end

  defp typed(_f, text), do: text

  # Showing values
end
