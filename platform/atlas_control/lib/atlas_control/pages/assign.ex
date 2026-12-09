defmodule AtlasControl.Pages.Assign do
  @moduledoc """
  The Assignment's own actions on its subject's page, besides its step's outcomes
  (Finished): Forward… and Back to <sender>…, as the model declares them on the holder
  relation of the fact's component (`forward`, `back`). Neither changes the step, only who
  holds it; both record who moved it (the action's `sender` relation) and say why in the
  cause of the new link, the reason and the message included.

  - **Forward…** (`/k/<kind>/<key>/answer/_forward`): to a fact of the kinds its `to`
    names, never the holder itself, with the fields its `with`
    names and a message. Offered to whoever may set the link: on the subject's next steps
    for its holder, among its other actions for anyone else.
  - **Back to <sender>…** (`/k/<kind>/<key>/answer/_back`): to whom its `sender` relation
    links, while that was written with the holder link or after it (`sender/2`), with a
    reason and a message, required for a reason that says so. A reason marked `options` is
    offered only while the viewer's to-do holds a single choice open to an answer. Offered
    to the holder only, and not when the sender is the holder itself.
  """

  require AtlasControl.Blocks, as: Blocks

  alias AtlasControl.Pages.Forms
  alias AtlasControl.Pages.Frame
  alias AtlasControl.Pages.Kinds
  alias AtlasControl.Pages.Links
  alias AtlasControl.Pages.Supervision
  alias AtlasControl.Pages.Values

  @forward "_forward"
  @back "_back"

  @doc "Whether `name` is one of the Assignment's actions, as an answer's name."
  def name?(name), do: name in [@forward, @back]

  @doc """
  The Forward… and Back to <sender>… of the fact's component, as page actions:
  `{next, more}`, both on the holder's next steps, Forward… among anyone else's other
  actions. `parts` as `AtlasControl.Pages.item_parts/3` gives them.
  """
  def actions(m, kind, fact, parts, form) do
    case holding(m, parts) do
      nil ->
        {[], []}

      %{part: part, r: r} ->
        by = form[:by]
        may? = Links.may_link?(m, r.name, by, form[:by_kind])
        holder? = is_binary(by) and by == holder(part, r)

        forward =
          if r.forward && may?,
            do: [action(kind, fact, @forward, r.forward.label, r.forward)],
            else: []

        back =
          with %{} = back <- r.back,
               true <- may? and holder?,
               sender when is_binary(sender) and sender != by <- sender(part, r) do
            [action(kind, fact, @back, back_label(back, sender), back)]
          else
            _ -> []
          end

        if holder?, do: {forward ++ back, []}, else: {[], forward}
    end
  end

  defp action(kind, fact, name, label, declared),
    do:
      Blocks.action(
        label: label,
        key: declared.key,
        to: AtlasControl.Pages.path({:answer, kind, fact["key"], name}),
        icon: "hand_over",
        button: Supervision.button(label),
        help: declared.help || label
      )

  defp back_label(back, sender), do: String.replace(back.label, "{sender}", sender)

  @doc """
  The component that holds the fact's Assignment and its holder relation, `%{kind, k,
  part, r}`: the first part with an association that declares Forward… or Back…; nil.
  """
  def holding(m, parts) do
    Enum.find_value(parts, fn {part_kind, k, part, _made} ->
      Enum.find_value(Kinds.associations(m, part_kind), fn r ->
        if r.forward || r.back, do: %{kind: part_kind, k: k, part: part, r: r}
      end)
    end)
  end

  @doc "Who holds it: the one key the holder relation links, or nil."
  def holder(part, r), do: List.first(get_in(part, ["links", r.name]) || [])

  @doc """
  Whom it goes back to: the key its sender relation links, while that link was written
  with the holder link or after it (the positions of their origins); nil else, as when the
  holder link was changed since by someone who named no sender.
  """
  def sender(part, r) do
    relation = (r.back && r.back.sender) || (r.forward && r.forward.sender)

    with relation when is_binary(relation) <- relation,
         [sender | _] <- get_in(part, ["links", relation]) || [],
         sent when is_integer(sent) <- get_in(part, ["origins", relation, "position"]),
         true <- sent >= (get_in(part, ["origins", r.name, "position"]) || 0) do
      sender
    else
      _ -> nil
    end
  end

  @doc """
  What the page of `name` reads besides the fact's own page: for Forward…, every fact of
  each kind it may go to, last.
  """
  def reads(m, kind, @forward) do
    case forward(m, kind) do
      %{to: to} -> for(kind <- to, do: {kind, %{}})
      _ -> []
    end
  end

  def reads(_m, _kind, _name), do: []

  defp forward(m, kind) do
    Enum.find_value(Kinds.components(m, kind), fn {_relation, part_kind, _component} ->
      Enum.find_value(Kinds.associations(m, part_kind), & &1.forward)
    end)
  end

  @doc false
  def page({:answer, kind, key, name} = route, m, [%{"fact" => %{} = fact} | rest], form) do
    back = AtlasControl.Pages.path({:item, kind, key})

    case offer(m, name, kind, fact, rest, form) do
      {:error, why} ->
        Frame.missing(key, why, back)

      {:ok, %{title: title, inputs: inputs, label: label}} ->
        Frame.page(title, back, [
          Blocks.form(
            title: title,
            inputs: inputs,
            submit_label: label,
            submit_to: AtlasControl.Pages.call_to(route),
            cancel_to: back,
            errors: form[:errors] || []
          )
        ])
    end
  end

  def page({:answer, kind, key, _name}, _m, [failed | _], _form) do
    back = AtlasControl.Pages.path({:item, kind, key})

    case failed do
      %{"error" => _} -> Frame.unavailable(failed, back)
      _ -> Frame.missing(key, "#{key} does not exist (any more).", back)
    end
  end

  # The form of Forward… or Back…, from fresh reads, or why it is not offered.
  defp offer(m, name, kind, fact, rest, form) do
    parts = AtlasControl.Pages.item_parts(m, kind, rest)

    with %{r: r} = h <- holding(m, parts) || {:error, "It has no Assignment."},
         true <-
           Links.may_link?(m, r.name, form[:by], form[:by_kind]) ||
             {:error, "#{String.capitalize(r.label)} is not set here by you."} do
      offer_for(name, m, %{kind: kind, fact: fact, parts: parts, rest: rest}, h, form)
    end
  end

  defp offer_for(@forward, m, s, %{part: part, r: r} = h, form) do
    with %{} = forward <- r.forward || {:error, "It is not forwarded here."} do
      label = Supervision.button(forward.label)
      held = for name <- forward.with, do: {name, Values.to_text(part["values"][name])}
      values = Map.merge(Map.new(held), form[:values] || %{})

      {:ok,
       %{
         title: "#{label} #{s.fact["key"]}",
         label: label,
         inputs:
           [
             Blocks.input(
               name: "to",
               label: "To",
               kind: "choice",
               required: true,
               value: values["to"],
               choices:
                 for(
                   {target, k} <- targets(m, s.kind, s.rest, holder(part, r)),
                   do: Blocks.choice(value: target["key"], label: target_label(k, target))
                 )
             )
           ] ++
             Forms.inputs(h.k, values, only: forward.with) ++
             [
               Blocks.input(
                 name: "message",
                 label: "Message",
                 kind: "multiline",
                 value: values["message"],
                 hint: "What they should know; kept with the move"
               )
             ]
       }}
    end
  end

  defp offer_for(@back, m, s, %{part: part, r: r}, form) do
    by = form[:by]
    values = form[:values] || %{}

    with %{} = back <- r.back || {:error, "It is not sent back here."},
         true <-
           (is_binary(by) and by == holder(part, r)) ||
             {:error, "Only whom it is assigned to sends it back."},
         sender when is_binary(sender) <-
           sender(part, r) ||
             {:error, "Nobody sent it to you: there is nobody to send it back to."},
         true <-
           sender != by ||
             {:error, "You sent it to yourself: there is nobody to send it back to."} do
      label = Supervision.button(back_label(back, sender))
      reasons = reasons(m, s, back, form)

      {:ok,
       %{
         title: "#{label}: #{s.fact["key"]}",
         label: label,
         inputs: [
           Blocks.input(
             name: "reason",
             label: "Reason",
             kind: "choice",
             required: true,
             value: values["reason"],
             choices: for(r <- reasons, do: Blocks.choice(value: r.value, label: r.label))
           ),
           Blocks.input(
             name: "message",
             label: "Message",
             kind: "multiline",
             value: values["message"],
             hint: message_hint(reasons)
           )
         ]
       }}
    end
  end

  defp offer_for(_name, _m, _s, _h, _form),
    do: {:error, "This answer is only available to the current owner in this state."}

  # The reasons the viewer may give: one marked `options` only while their to-do holds a
  # single choice open to an answer.
  defp reasons(m, s, back, form) do
    choice? =
      match?(
        %{choice: %{}},
        m.module.todo(
          s.kind,
          s.fact,
          AtlasControl.Pages.parts_by_kind(s.parts),
          AtlasControl.Pages.viewer(form)
        )
      )

    for r <- back.reasons, choice? or not r.options, do: r
  end

  defp message_hint(reasons) do
    case for(r <- reasons, r.message, do: r.label) do
      [] -> "What they should know; kept with the move"
      labels -> "Required for #{Enum.join(labels, " and ")}; kept with the move"
    end
  end

  # The facts it may be forwarded to, each with its kind's view, from the reads after the
  # page's own (`reads/3`); the holder not among them.
  defp targets(m, kind, answers, holder) do
    case forward(m, kind) do
      %{to: [_ | _] = to} ->
        for {target_kind, %{"facts" => facts}} <- Enum.zip(to, Enum.take(answers, -length(to))),
            k = Kinds.kind(m, target_kind),
            target <- Enum.sort_by(facts, &Values.key_order(&1["key"])),
            target["key"] != holder,
            do: {target, k}

      _ ->
        []
    end
  end

  defp target_label(nil, target), do: target["key"]
  defp target_label(k, target), do: "#{target["key"]}: #{Values.label(k, target)}"

  @doc """
  The change Forward… or Back… writes on the component, from fresh reads of its page and
  what its form sends: `{:ok, part_kind, content, cause}`, or `{:error, why}`.
  """
  def change(m, {:answer, kind, _key, name}, [%{"fact" => %{} = fact} | rest], raw, form) do
    message = String.trim(raw["message"] || "")

    with {:ok, _offer} <- offer(m, name, kind, fact, rest, form),
         parts = AtlasControl.Pages.item_parts(m, kind, rest),
         %{part: part, r: r} = h <- holding(m, parts),
         {:ok, to, cause, values} <-
           chosen(name, m, %{kind: kind, fact: fact, parts: parts, rest: rest}, h, raw, form) do
      sender = (r.forward || r.back).sender
      # Only its holder names themselves as who moved it (Facts refuses anyone else); a
      # forward by someone else leaves no sender, so nobody may send it back or decide by it.
      holder? = form[:by] == holder(part, r)

      sent_by =
        if holder? and form[:by_kind] in (Kinds.rel(m, sender) || %{to: []}).to,
          do: [form[:by]],
          else: []

      cause = if message == "", do: cause, else: cause <> joiner(name) <> message

      # Forward… hands its decision over: who forwarded it, as its sender; Back clears it.
      forwarded =
        case r.forward && r.forward.forwarded do
          relation when is_binary(relation) ->
            to_kinds = (Kinds.rel(m, relation) || %{to: []}).to

            by =
              if holder? and name == @forward and form[:by_kind] in to_kinds,
                do: [form[:by]],
                else: []

            %{relation => by}

          _ ->
            %{}
        end

      {:ok, h.kind,
       %{
         "op" => "change",
         "key" => part["key"],
         "values" => values,
         "links" => Map.merge(%{r.name => [to], sender => sent_by}, forwarded),
         "version" => nil,
         "was" => %{r.name => get_in(part, ["links", r.name]) || []}
       }, cause}
    end
  end

  def change(_m, _route, _answers, _raw, _form), do: {:error, "It cannot be read now."}

  defp joiner(@forward), do: ": "
  defp joiner(@back), do: " — "

  defp chosen(@forward, m, s, %{part: part, r: r} = h, raw, form) do
    to = raw["to"] || ""

    if to in for({t, _k} <- targets(m, s.kind, s.rest, holder(part, r)), do: t["key"]) do
      cause =
        r.forward.cause
        |> to_string()
        |> String.replace("{to}", to)
        |> String.replace("{by}", to_string(form[:by]))

      {:ok, to, cause, Forms.values_for(h.k, Map.take(raw, r.forward.with))}
    else
      {:error, "Choose whom to forward it to."}
    end
  end

  defp chosen(@back, m, s, %{part: part, r: r}, raw, form) do
    reason = Enum.find(reasons(m, s, r.back, form), &(&1.value == raw["reason"]))

    cond do
      reason == nil ->
        {:error, "Choose why you send it back."}

      reason.message and String.trim(raw["message"] || "") == "" ->
        {:error, "#{reason.label} needs a message."}

      true ->
        sender = sender(part, r)

        cause =
          r.back.cause
          |> to_string()
          |> String.replace("{to}", sender)
          |> String.replace("{reason}", reason.label)

        {:ok, sender, cause, %{}}
    end
  end
end
