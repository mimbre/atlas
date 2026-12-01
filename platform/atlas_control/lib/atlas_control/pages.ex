defmodule AtlasControl.Pages do
  @moduledoc """
  Turns the model (`AtlasControl.Model`, as `AtlasControl.Model.catalog/1` looks things
  up in it) and facts into pages of blocks. Knows no kind by name: every title, field,
  choice and rule comes from the model.

  Paths:

  | Path                      | Page                                              |
  |---------------------------|---------------------------------------------------|
  | `/`                       | the top kinds; the list itself when there is one  |
  | `/k/<kind>`               | list of facts of a kind                           |
  | `/k/<kind>/new`           | form to create one                                |
  | `/k/<kind>/new/<rel>/<p>` | form to create one that points at `p` via `rel`   |
  | `/k/<kind>/new/_parent/<p>` | the same, for a client that knows only `p`: `rel` |
  |                           | is the kind's one at-most-one relation (`resolve/2`) |
  | `/k/_/<key>` (and `/edit`, `/delete`) | one fact, for a client that knows only its key: |
  |                           | the kind whose id prefix it has (`resolve/2`)     |
  | `/k/<kind>/<key>`         | one fact, with a list per relation pointing at it |
  | `/k/<kind>/<key>/edit`    | form to change it, and to move it to another parent |
  | `/k/<kind>/<key>/delete`  | confirm deleting it, or why it cannot be deleted  |
  | `/k/<kind>/<key>/links/<rel>` | form to set or remove its links of an association |
  | `/k/<kind>/<key>/set/<rel>` | confirm linking it to the client itself (Accept)  |
  | `/k/<kind>/<key>/remove/<rel>` | form, with a note, to remove that link (Reopen) |
  | `/_kinds`                 | every kind: what a create asks, its id, its parent, its fields, its actions |
  | `/_open`                  | Open for you: per supervised span, the flows in it that have no human |
  |                           | supervisor yet (`start_page().open_for_you`)       |
  | `/_supervised`            | Supervised by you: the flows the client supervises, still in a span, |
  |                           | with a quiet count of its running work            |
  | `/k/<kind>/<key>/pick_up/<run>` | confirm becoming the supervisor of `run` (Pick up) |
  | `/k/<kind>/<key>/hand_over/<run>` | form to hand `run` over to someone else, with the |
  |                           | running work that will stop (Hand over…)          |
  | `/k/<kind>/<key>/retry/<run>` | confirm taking `run` back to the start of its span (Retry) |
  | `/k/<kind>/<key>/remove_item/<run>` | confirm deleting the fact with the work Flow made |
  |                           | for it, which ends `run` (Remove)                 |

  Supervision (work acquisition decision 2026-11-17, §5.6–5.8, M3b): which flows are
  supervised, in which states (spans), by which relation, and what a supervisor's running
  work is, all come from the model's start page (`open_for_you`, `supervised_by_you`);
  who supervises a run, from Facts' presentation (`supervisor`). Pick up and Hand over…
  are sent as inputs of the flow (`pickup`, `hand_over`), only from a TUI session, as the
  client it is; Flow checks them again and sets the supervisor. Retry is sent the same way
  (`retry`), and Flow takes the run back to the first state of its span (IS-Atlas-09).
  Remove deletes what is under the fact through the work's relation (its tasks, and what
  is under each, as their attempts), then the fact itself, which ends its run
  (IS-Atlas-09, IS-Atlas-30).

  Relations are of two sorts, as the model marks them (`parent`):

  - A parent relation (`parent: true`, at most one): a fact belongs under the one it
    points at. A top kind is one that belongs under nothing, unless the model keeps it
    off the top (it is reached only through the facts that point at it). Kinds that
    belong to a parent are reached through it: a fact's page lists the facts that point
    at it, and adds new ones already pointing at it.
  - An association (any other relation): a concept a kind has by being in its `from`,
    such as who accepted it. Its page shows the link together with the fact that set it:
    since when, by whom, why (Facts' `origins`). It is set or removed through its own
    form, never through the change form. One marked `set_by` (a migration, say) is
    history only: shown, and set only by a client that says it is that (`by`). One with
    `only_target` is set and removed only by a client that is one of the facts it points
    at, and links only that one (who accepts is who it names). Its `actions` (`set`, `remove`:
    label and key) are offered on the page. Pages only show these rules: Facts enforces
    them, and every other write rule of a relation (`limit`, `closes_parent`,
    `requires_completed_children`, the link to the one who decides), by the model.
  """

  require AtlasControl.Blocks, as: Blocks

  alias AtlasControl.Pages.AnswerPage
  alias AtlasControl.Pages.Decision
  alias AtlasControl.Pages.Forms
  alias AtlasControl.Pages.Frame
  alias AtlasControl.Pages.ItemDetails
  alias AtlasControl.Pages.Kinds
  alias AtlasControl.Pages.Links
  alias AtlasControl.Pages.Panel
  alias AtlasControl.Pages.RelatedLists
  alias AtlasControl.Pages.Supervision
  alias AtlasControl.Pages.Todo
  alias AtlasControl.Pages.Values

  # Every action is one of the CRUD operations: its verb and its key, the same on every
  # page. Read is the row itself: enter opens it.
  @operations %{create: {"Create", "c"}, update: {"Update", "u"}, delete: {"Delete", "d"}}

  # The pages are the contract's (`defpage` in AtlasBFFContract.Pages): Control serves
  # those and nothing else; a path outside them is no page (`:unknown`).
  def route(path) do
    case Blocks.match(path) do
      {:ok, :home, _} ->
        :home

      {:ok, :block_gallery, _} ->
        :block_gallery

      {:ok, :block_gallery_sample, p} ->
        {:block_gallery_sample, p.name, p.variant}

      # Who views it is the session's (`AtlasControl.Session`), as for `/`.
      {:ok, screen, _} when screen in [:open_for_you, :supervised_by_you] ->
        {screen, nil}

      # One group of a screen (`groups/2`); who views it is the session's too.
      {:ok, :assigned_group, p} ->
        {:group, :assigned, p.kind, nil}

      {:ok, :open_for_you_group, p} ->
        {:group, :open_for_you, {p.subflow, p.span}, nil}

      {:ok, :supervised_by_you_group, p} ->
        {:group, :supervised_by_you, {p.subflow, p.span}, nil}

      {:ok, page, p} when page in [:pick_up, :hand_over, :retry, :remove_item] ->
        {page, p.kind, p.key, p.run}

      {:ok, page, params} when page in [:health, :worker, :worker_guidance] ->
        {:worker_page, page, params}

      # The Workers board's path shows the Machines page (deprecated, 0.43.0).
      {:ok, page, _} when page in [:machines, :workers] ->
        {:machine_page, :machines, %{}}

      {:ok, page, params} when page in [:machine, :machine_upgrade] ->
        {:machine_page, page, params}

      {:ok, :kinds, _} ->
        :kinds

      {:ok, :list, p} ->
        {:list, p.kind}

      {:ok, :new, p} ->
        {:new, p.kind}

      {:ok, :new_under, p} ->
        {:new, p.kind, {p.relation, p.parent}}

      {:ok, page, p} when page in [:item, :more, :edit, :delete] ->
        {page, p.kind, p.key}

      {:ok, page, p} when page in [:links, :set, :remove] ->
        {page, p.kind, p.key, p.relation}

      {:ok, :answer, p} ->
        {:answer, p.kind, p.key, p.answer}

      {:ok, :faults, _} ->
        {:faults, nil}

      {:ok, :fact_faults, p} ->
        {:faults, {p.kind, p.key}}

      {:ok, :fault, p} ->
        {:fault, p.fault, nil}

      {:ok, :fact_fault, p} ->
        {:fault, p.fault, {p.kind, p.key}}

      :error ->
        :unknown
    end
  end

  @doc """
  A route as the model makes it concrete, for a client that knows only keys, such as an
  agent:

  - `_parent` in place of a relation (`/k/<kind>/new/_parent/<p>`) becomes the relation
    by which the kind belongs to a parent (its one parent relation).
  - `_` in place of a kind (`/k/_/<key>`, `.../edit`, `.../delete`, `.../links/<rel>`)
    becomes the kind whose id prefix the key has; the longest prefix wins. A key no prefix
    claims belongs to the one kind without a prefix (such as one whose ids are names).

  When the model gives no single answer, the page does not exist. A supervision screen
  (`/_open`, `/_supervised`) exists only when the model has its start entry
  (`open_for_you_rule/1`, `supervised_rule/1`), as its tab does (`AtlasControl.Shell`).
  """
  def resolve({:new, kind, {"_parent", parent}}, m) do
    case Kinds.parent_relations(m, kind) do
      [relation] -> {:new, kind, {relation, parent}}
      _ -> :unknown
    end
  end

  def resolve({page, "_", key}, m) when page in [:item, :more, :edit, :delete] do
    case Kinds.kind_of_key(m, key) do
      nil -> :unknown
      kind -> {page, kind, key}
    end
  end

  def resolve({page, "_", key, relation}, m) when page in [:links, :set, :remove] do
    case Kinds.kind_of_key(m, key) do
      nil -> :unknown
      kind -> resolve({page, kind, key, relation}, m)
    end
  end

  # An association its component holds is set there (`Kinds.link_holder/4`).
  def resolve({page, kind, key, relation}, m) when page in [:links, :set, :remove] do
    {holder, holder_key} = Kinds.link_holder(m, kind, key, relation)
    {page, holder, holder_key, relation}
  end

  def resolve({screen, _by} = route, m) when screen in [:open_for_you, :supervised_by_you],
    do: if(screen_rule(m, screen), do: route, else: :unknown)

  # A group exists only when its page has it (`groups/2`).
  def resolve({:group, screen, key, _by} = route, m),
    do: if(List.keymember?(groups(m, screen), key, 0), do: route, else: :unknown)

  def resolve(route, _m), do: route

  @doc """
  The route a submit endpoint of the contract (`defendpoint`, call :submit) acts on, from
  its name and parameters: the page whose form or confirm it comes from.
  """
  def submit_route(:create, p), do: {:new, p.kind}
  def submit_route(:queue_worker_guidance, params), do: {:worker_page, :worker_guidance, params}
  def submit_route(:create_under, p), do: {:new, p.kind, {p.relation, p.parent}}
  def submit_route(:update, p), do: {:edit, p.kind, p.key}
  def submit_route(:delete, p), do: {:delete, p.kind, p.key}
  def submit_route(:link, p), do: {:links, p.kind, p.key, p.relation}
  def submit_route(:accept, p), do: {:set, p.kind, p.key, p.relation}
  def submit_route(:answer, p), do: {:answer, p.kind, p.key, p.answer}
  def submit_route(:reopen, p), do: {:remove, p.kind, p.key, p.relation}
  def submit_route(:fault, p), do: {:fault, p.fault, nil}
  def submit_route(:fact_fault, p), do: {:fault, p.fault, {p.kind, p.key}}
  def submit_route(:pick_up, p), do: {:pick_up, p.kind, p.key, p.run}
  def submit_route(:hand_over, p), do: {:hand_over, p.kind, p.key, p.run}
  def submit_route(:retry, p), do: {:retry, p.kind, p.key, p.run}
  def submit_route(:remove_item, p), do: {:remove_item, p.kind, p.key, p.run}

  def submit_route(:upgrade_machine, p),
    do: {:machine_page, :machine_upgrade, %{machine: p.machine}}

  @doc "The names of the machines the Machines page shows (`AtlasControl.Model`), or nil."
  def machines(m), do: Map.get(m, :machines)

  @doc """
  The `call` (the contract's `call` model) that submits the form or confirm of `route`:
  its submit endpoint by name and its parameters, as a form's `submit_to` holds it.
  """
  def call_to(route) do
    {:ok, name, params} = Blocks.endpoint(:submit, path(route))

    Blocks.call(
      endpoint: Atom.to_string(name),
      params: Map.new(params, fn {k, v} -> {to_string(k), v} end)
    )
  end

  @doc """
  The submit endpoint a submit message names, and its parameters: `{:ok, name, params}`,
  or `:error`. A message names it as a form's `submit_to` does (`"endpoint"` and
  `"params"`), or by its path (`"to"`), as a client that knows only paths may.
  """
  def submit_call(%{"endpoint" => endpoint} = message) when is_binary(endpoint) do
    params = message["params"] || %{}

    with %{} = found <-
           Enum.find(
             Blocks.endpoints(),
             &(&1.call == :submit and Atom.to_string(&1.name) == endpoint)
           ),
         true <- is_map(params),
         values = for(p <- found.params, do: {p, params[Atom.to_string(p)]}),
         true <- Enum.all?(values, fn {_, v} -> is_binary(v) and v != "" end) do
      {:ok, found.name, Map.new(values)}
    else
      _ -> :error
    end
  end

  def submit_call(%{"to" => to}), do: Blocks.endpoint(:submit, to)
  def submit_call(_message), do: :error

  # A route's path, by the contract's page for it.
  def path({:answer, kind, key, answer}),
    do: Blocks.path(:answer, kind: kind, key: key, answer: answer)

  def path(:home), do: Blocks.path(:home)
  def path(:block_gallery), do: Blocks.path(:block_gallery)

  def path({:block_gallery_sample, name, variant}),
    do: Blocks.path(:block_gallery_sample, name: name, variant: variant)

  def path({screen, _by}) when screen in [:open_for_you, :supervised_by_you],
    do: Blocks.path(screen)

  def path({:assigned, _by}), do: Blocks.path(:home)
  def path({:group, :assigned, kind, _by}), do: Blocks.path(:assigned_group, kind: kind)

  def path({:group, :open_for_you, {subflow, span}, _by}),
    do: Blocks.path(:open_for_you_group, subflow: subflow, span: span)

  def path({:group, :supervised_by_you, {subflow, span}, _by}),
    do: Blocks.path(:supervised_by_you_group, subflow: subflow, span: span)

  # A hand-over the session reads for its client (`by`) is at the same path.
  def path({page, kind, key, run}) when page in [:pick_up, :hand_over, :retry, :remove_item],
    do: Blocks.path(page, kind: kind, key: key, run: run)

  def path({:hand_over, kind, key, run, _by}), do: path({:hand_over, kind, key, run})
  def path({:worker_page, page, params}), do: Blocks.path(page, params)
  def path({:machine_page, page, params}), do: Blocks.path(page, params)
  def path(:kinds), do: Blocks.path(:kinds)
  def path({:list, kind}), do: Blocks.path(:list, kind: kind)
  def path({:new, kind}), do: Blocks.path(:new, kind: kind)

  def path({:new, kind, {relation, parent}}),
    do: Blocks.path(:new_under, kind: kind, relation: relation, parent: parent)

  def path({page, kind, key}) when page in [:item, :more, :edit, :delete],
    do: Blocks.path(page, kind: kind, key: key)

  def path({page, kind, key, relation}) when page in [:links, :set, :remove],
    do: Blocks.path(page, kind: kind, key: key, relation: relation)

  # The failure pages (test only, `AtlasControl.Faults`).
  def path({:faults, nil}), do: Blocks.path(:faults)
  def path({:faults, {kind, key}}), do: Blocks.path(:fact_faults, kind: kind, key: key)
  def path({:fault, fault, nil}), do: Blocks.path(:fault, fault: fault)

  def path({:fault, fault, {kind, key}}),
    do: Blocks.path(:fact_fault, kind: kind, key: key, fault: fault)

  @doc """
  The name and key of a CRUD operation (`:create`, `:update`, `:delete`) on a kind, as
  every page, form and agent tool shows it: `{"Create <kind>", "c"}`, for a kind as
  `AtlasControl.Model.kinds/0` gives it. The one place an action gets its words and key;
  with `nil` for the kind, only the verb (`"Update"`), as a form's button says it.
  """
  def operation(op, nil), do: {elem(@operations[op], 0), elem(@operations[op], 1)}

  def operation(op, k) do
    {verb, key} = @operations[op]
    {"#{verb} #{String.downcase(k.label)}", key}
  end

  @icons %{create: "create", update: "edit", delete: "delete"}

  # A CRUD operation's action, with the icon of what it does and what it does in full.
  defp action(op, k, to, key \\ nil) do
    {label, default} = operation(op, k)

    Blocks.action(
      label: label,
      key: key || default,
      to: to,
      icon: @icons[op],
      help: operation_help(op, k)
    )
  end

  defp operation_help(:create, k), do: "Create a new #{String.downcase(k.label)}"
  defp operation_help(:update, k), do: "Change the fields of this #{String.downcase(k.label)}"
  defp operation_help(:delete, k), do: "Delete this #{String.downcase(k.label)}"

  @doc false
  def verb(op), do: op |> operation(nil) |> elem(0)
  @doc false
  def key_of(op), do: op |> operation(nil) |> elem(1)

  @doc "The kind a route is about."
  def kind_of(:home), do: :all
  def kind_of(:unknown), do: nil
  def kind_of({:worker_page, _, _}), do: nil
  def kind_of({:machine_page, _, _}), do: nil
  def kind_of({:unavailable, _path, _failed}), do: nil
  def kind_of(:kinds), do: nil
  def kind_of({screen, _by}) when screen in [:open_for_you, :supervised_by_you], do: nil
  def kind_of({:group, _screen, _key, _by}), do: nil
  def kind_of(route), do: elem(route, 1)

  def form?({:worker_page, :worker_guidance, _}), do: true
  def form?(route), do: elem_match?(route, [:new, :edit, :links, :remove, :answer, :hand_over])

  defp elem_match?(route, pages), do: is_tuple(route) and elem(route, 0) in pages

  @doc "The reads a route needs: `[{kind, content}]`."
  def reads(:block_gallery, _m), do: []
  def reads({:block_gallery_sample, _, _}, _m), do: []
  def reads({:worker_page, _, _}, _m), do: []
  def reads({:machine_page, _, _}, _m), do: []

  def reads(:home, m) do
    case Kinds.top_kinds(m) do
      [kind] -> reads({:list, kind}, m)
      _ -> []
    end
  end

  # What is assigned to `by` (the start page's `assigned`): read its Assignments once,
  # then their owner kinds. assigned_facts/2 joins only those selected Assignments;
  # nested linked reads would fetch the same full Assignment list again for every owner.
  def reads({:assigned, by}, m) do
    relation = assigned_rule(m).relation
    froms = (Kinds.rel(m, relation) || %{from: []}).from

    for(from <- froms, do: {from, presented(m, from, %{"linked" => %{relation => by}})}) ++
      for {_component, owner} <- owner_kinds(m, froms), do: {owner, %{}}
  end

  # Open for you: the facts each span's work is written on, with how Facts presents that
  # work (which run, in which state, supervised by whom), then the span subjects they are
  # components of (`Supervision.span_reads/1`). Supervised by you: the same, with the client's running
  # work (`work`), linked to it (`for`), before those subjects: the lookups come last.
  def reads({:open_for_you, _by}, m) do
    {rows, lookups} = Supervision.span_reads(m)
    rows ++ lookups
  end

  # A group of a screen reads as the whole screen: its counts are of every group.
  def reads({:group, _screen, _key, _by} = route, m), do: reads(whole(route), m)

  def reads({:supervised_by_you, by}, m) do
    {rows, lookups} = Supervision.span_reads(m)
    rows ++ Supervision.work_reads(m, by) ++ lookups
  end

  # Pick up reads as the fact's page does; Hand over… too, and the facts of the span's
  # `with:` subjects that point at it, and the client's running work: what will stop.
  def reads({page, kind, key, _run}, m) when page in [:pick_up, :retry, :remove_item],
    do: reads({:item, kind, key}, m)

  def reads({:hand_over, kind, key, run}, m), do: reads({:hand_over, kind, key, run, nil}, m)

  def reads({:hand_over, kind, key, _run, by}, m),
    do:
      reads({:item, kind, key}, m) ++
        Supervision.with_reads(m, kind, key) ++ Supervision.work_reads(m, by)

  # Open work: every fact of the kinds the start's relation starts at (the Assignments)
  # and of the kinds they are components of, so the same rows as what is assigned to one
  # client, for everyone.
  def reads({:list, kind}, m) when is_binary(kind) do
    if open_work?(m, kind) do
      froms = (Kinds.rel(m, assigned_rule(m).relation) || %{from: []}).from

      for(from <- froms, do: {from, presented(m, from, %{})}) ++
        for {_component, owner} <- owner_kinds(m, froms), do: {owner, %{}}
    else
      list_reads(kind, m)
    end
  end

  def reads({:unavailable, _path, _failed}, _), do: []
  # What can fail is asked of the layers (`AtlasControl.Faults`), not read from Facts.
  def reads({:faults, _on}, _), do: []
  def reads({:fault, _fault, _on}, _), do: []
  def reads({:new, _}, _), do: []
  def reads({:new, _, _}, _), do: []

  def reads({:item, kind, key}, m) do
    children =
      for {relation, from, _} <- Kinds.child_relations(m, kind),
          do: {from, %{"linked" => %{relation => key}}}

    causes = for {from, _name, _label} <- Kinds.cause_fields(m), do: {from, %{}}

    parts =
      for {_relation, part_kind, component} <- Kinds.components(m, kind),
          do: {part_kind, presented(m, part_kind, %{"key" => Kinds.part_key(component, key)})}

    [{kind, presented(m, kind, %{"key" => key})} | children] ++
      causes ++ parts ++ Supervision.candidate_reads(m, kind)
  end

  # A fact's secondary menu offers what its page would: it reads as the page does.
  def reads({:more, kind, key}, m), do: reads({:item, kind, key}, m)

  # A change form also lists where the fact can move: every fact of each parent kind.
  def reads({:edit, kind, key}, m) do
    parents =
      for relation <- Kinds.parent_relations(m, kind), do: {Kinds.parent_of(m, relation), %{}}

    [{kind, %{"key" => key}} | parents]
  end

  def reads({_, kind, key}, _), do: [{kind, %{"key" => key}}]

  # Setting a link that needs the facts under it completed reads them, as the page does.
  # An answer reads too whom its decider may delegate it to (a Delegate's other one),
  # last.
  def reads({:answer, kind, key, _}, m),
    do: reads({:item, kind, key}, m) ++ for(to <- Kinds.delegate_kinds(m, kind), do: {to, %{}})

  def reads({:set, kind, key, _relation}, m), do: reads({:item, kind, key}, m)
  # Removing reads as the page does too: an owner's answer may remove what is not set.
  def reads({:remove, kind, key, _relation}, m), do: reads({:item, kind, key}, m)

  # The fact, and the facts it may point at: of each kind the relation points at.
  def reads({:links, kind, key, relation}, m) do
    tos = (Kinds.rel(m, relation) || %{to: []}).to
    [{kind, %{"key" => key}} | for(to <- tos, do: {to, %{}})]
  end

  def reads(:unknown, _), do: []
  def reads(:kinds, _), do: []

  # A read of a kind whose work is presented asks Facts for each fact's presentation.
  @doc false
  def presented(m, kind, read) do
    case Kinds.kind(m, kind) do
      %{presented: true} -> Map.put(read, "presentation", true)
      _ -> read
    end
  end

  @doc """
  The role of each of `reads(route, m)`, in the same order (`AtlasControl.Freshness.ReadSet`):
  `:rows` when its facts are the page's rows, `:lookup` when it only resolves facts that
  the rows point at or that point at them: on what is assigned and in Open work, the
  facts the Assignments are components of; on Open for you and Supervised by you, the
  span subjects the work is written on a component of.
  """
  def read_roles(:home, m) do
    case Kinds.top_kinds(m) do
      [kind] -> read_roles({:list, kind}, m)
      _ -> []
    end
  end

  def read_roles({:group, _screen, _key, _by} = route, m), do: read_roles(whole(route), m)

  def read_roles(route, m) do
    lookups =
      case route do
        {:assigned, _} ->
          owner_reads(m)

        {:list, kind} when is_binary(kind) ->
          if open_work?(m, kind), do: owner_reads(m), else: length(status_reads(m, kind))

        {screen, _} when screen in [:open_for_you, :supervised_by_you] ->
          span_lookups(m)

        _ ->
          0
      end

    n = length(reads(route, m))
    List.duplicate(:rows, n - lookups) ++ List.duplicate(:lookup, lookups)
  end

  # How many reads of the span subjects a supervision screen ends with.
  defp span_lookups(m), do: length(elem(Supervision.span_reads(m), 1))

  # How many reads of the owners of the Assignments a page of them ends with.
  defp owner_reads(m) do
    froms = (Kinds.rel(m, assigned_rule(m).relation) || %{from: []}).from
    length(owner_kinds(m, froms))
  end

  # A kind whose rows count what points at it (`counts`) also reads, plainly, every fact of
  # each kind those relations start at; then the components its work is presented on
  # (`status_reads/2`), lookups that say where each row stands.
  defp list_reads(kind, m),
    do:
      [
        {kind, presented(m, kind, %{})}
        | for(c <- Kinds.counts(m, kind), do: {c.from, %{"linked" => %{}, "plain" => true}})
      ] ++ status_reads(m, kind)

  # The components of a fact of `kind` whose work Facts presents, every fact of each,
  # plainly, with that presentation: where a list row of the kind stands (`Values.status/4`).
  defp status_reads(m, kind) do
    for {_relation, part_kind, _component} <- Kinds.presented_components(m, kind),
        do: {part_kind, %{"linked" => %{}, "plain" => true, "presentation" => true}}
  end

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
  What is assigned, among the answers to `reads({:assigned, by})`: `[{kind, fact, link}]`,
  newest link first. `link` is the fact that points at the client (the Assignment, with
  what is expected and the origin of the link); `fact` is what it is the component of (or
  itself, when it is no component), left out once completed, and left out while Facts'
  presentation of the work on it has nothing to do and nobody set its owner by hand: a
  run that ended leaves nothing to act on, whatever is still written. A row whose fact
  this session just wrote (`marked`, the keys it marks until Flow settles) stays.
  """
  def assigned_facts(m, answers, marked \\ []) do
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

  @doc "The count of what is assigned, as the model words it (`count`); `marked` as `assigned_facts/3`."
  def assigned_count(m, answers, marked \\ []) do
    rule = assigned_rule(m)
    n = length(assigned_facts(m, answers, marked))
    String.replace(rule.count || "{count}", "{count}", Integer.to_string(n))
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
  defp marked(form), do: (is_map(form) && form[:marked]) || []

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
  Open work among the answers to `reads({:list, kind})` of such a kind: as
  `assigned_facts/2`, for everyone, of the facts someone is assigned to or something is
  expected of; late first, then the newest link.
  """
  def open_facts(m, answers, marked \\ []) do
    relation = assigned_rule(m).relation

    m
    |> assigned_facts(answers, marked)
    |> Enum.filter(fn {_kind, fact, link} ->
      (get_in(link, ["links", relation]) || []) != [] or expected(fact, link) != nil
    end)
    |> Enum.sort_by(fn {_, _, link} -> if link["late"] == true, do: 0, else: 1 end)
  end

  # What is assigned to the client, calm (platform/atlas_control/backend/README.md): its
  # groups (per kind) and the list, each row with its key, without technical noise, in
  # work order (`work_order/1`); on a group's page (`active`, a kind) only that kind's. No
  # Overview: the tab and the groups carry the count. The technical details are an agent's
  # or developer's (`atlas get`).
  defp assigned(m, by, answers, marked, active) do
    rule = assigned_rule(m)
    all = assigned_facts(m, answers, marked)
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
  `actions`, when given, are the page's (`page_actions/1`): the Workers page's Health.
  """
  def summary([main | more], actions \\ []) do
    fields =
      for {label, n} <- [main | Enum.filter(more, fn {_, n} -> n > 0 end)],
          do: Blocks.pair(label: label, value: Integer.to_string(n))

    case actions do
      [] -> Blocks.item(title: "Overview", fields: fields)
      actions -> Blocks.item(title: "Overview", fields: fields, actions: page_actions(actions))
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
      to: path({:item, from, fact["key"]}),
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
  defp open_work(m, kind, answers, marked, by) do
    case Enum.find(answers, &match?(%{"error" => _}, &1)) do
      nil ->
        rule = open_rule(m)
        relation = assigned_rule(m).relation
        items = open_facts(m, answers, marked)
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
  defp start_actions(m, except \\ nil) do
    page_actions(
      for a <- m.start.actions,
          a.kind != except,
          do:
            Blocks.action(
              label: a.label,
              key: a.key,
              to: path({:list, a.kind}),
              help:
                "Open the list of #{String.downcase((Kinds.kind(m, a.kind) || %{plural: a.label}).plural)}"
            )
    )
  end

  @doc """
  `actions` as the page's rather than their block's (`page`, contract 0.24.0): what is
  done with the page's subject (create one, the fact's next step and More…, a way to
  another list), which a client shows with the page's title, not under the block.
  """
  def page_actions(actions), do: Enum.map(actions, &Map.put(&1, "page", true))

  # The operations a kind offers by hand (`AtlasControl.Model` `actions/3`, no fact).
  defp by_hand?(m, kind, op), do: op in m.module.actions(kind, nil, nil)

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
  defp screen_rule(m, :open_for_you), do: open_for_you_rule(m)
  defp screen_rule(m, :supervised_by_you), do: supervised_rule(m)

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
  defp whole({:group, :assigned, _key, by}), do: {:assigned, by}
  defp whole({:group, screen, _key, by}), do: {screen, by}

  @doc """
  The rows of Open for you among the answers to `reads({:open_for_you, by})`, per span in
  the declared order: `[{span, [{kind, fact, work}]}]`, `work` the fact the work on `fact`
  is written on (`Supervision.span_work/3`). A fact is open for you while its work is presented by the
  span's subflow, active, in one of the span's states, without a human supervisor, waiting
  for no other (its flow takes its subjects in order, Facts' `waiting_for`), and the fact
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
  The rows of Supervised by you among the answers to `reads({:supervised_by_you, by})`:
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
  defp open_for_you(m, by, answers, active) do
    case Enum.find(answers, &match?(%{"error" => _}, &1)) do
      nil ->
        rule = open_for_you_rule(m)
        per_span = open_for_you_facts(m, answers)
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
        to: path(whole),
        active: active == nil
      )
      | for {key, label} <- named, (counts[key] || 0) > 0 or active == key do
          Blocks.group(
            label: label,
            count: counts[key] || 0,
            to: path({:group, screen, key, by}),
            active: active == key
          )
        end
    ]

    {title, back} =
      case List.keyfind(named, active, 0) do
        {_key, label} -> {"#{title} · #{label}", path(whole)}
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
  defp supervised_by_you(m, by, answers, active) do
    case Enum.find(answers, &match?(%{"error" => _}, &1)) do
      nil ->
        rule = supervised_rule(m)
        {all, running} = supervised_facts(m, by, answers)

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
      to: path({:item, kind, fact["key"]}),
      tone: tone,
      since: since
    )
  end

  # Pages

  @doc """
  The page for `route`: `%{title, back, blocks}`. `answers` are Facts' answers to

  `reads/2`, in order. `form` carries values and errors to show a form again, and who
  views it (`by`, `by_kind`).
  """
  def render(route, m, answers, form \\ %{})

  def render({:assigned, by}, m, answers, form),
    do: assigned(m, by, answers, marked(form), nil)

  # A supervision screen without its start entry is no page (`resolve/2`).
  def render({screen, by}, m, answers, form) when screen in [:open_for_you, :supervised_by_you] do
    case {screen, screen_rule(m, screen)} do
      {_, nil} -> render(:unknown, m, answers, form)
      {:open_for_you, _} -> open_for_you(m, by || form[:by], answers, nil)
      {:supervised_by_you, _} -> supervised_by_you(m, by, answers, nil)
    end
  end

  def render({:group, screen, key, by} = route, m, answers, form) do
    case {resolve(route, m), screen} do
      {:unknown, _} -> render(:unknown, m, answers, form)
      {_, :assigned} -> assigned(m, by, answers, marked(form), key)
      {_, :open_for_you} -> open_for_you(m, by || form[:by], answers, key)
      {_, :supervised_by_you} -> supervised_by_you(m, by, answers, key)
    end
  end

  def render({:hand_over, kind, key, run}, m, answers, form),
    do: render({:hand_over, kind, key, run, form[:by]}, m, answers, form)

  def render(:home, m, answers, form) do
    case Kinds.top_kinds(m) do
      [kind] -> %{render({:list, kind}, m, answers, form) | back: nil}
      kinds -> home(m, kinds)
    end
  end

  # What a client can create and where, for one that has no screen to find out on, such
  # as an agent (`atlas help`): one item per kind, from the model alone.
  def render(:kinds, m, [], _form) do
    items =
      for k <- Kinds.kinds(m) do
        kind = k.name
        ask = m.module.form(kind, :create).ask

        parents =
          for relation <- Kinds.parent_relations(m, kind), do: Kinds.parent_of(m, relation)

        children =
          for {_relation, from, r} <- Kinds.child_relations(m, kind), r.parent, do: from

        associations =
          for r <- Kinds.associations(m, kind) do
            limit = if r.one, do: ", at most one", else: ""

            how =
              cond do
                r.set_by != nil ->
                  "; set by a #{Enum.join(r.set_by, " or ")}, never by hand"

                r.only_target != nil ->
                  "; #{r.only_target.error || "only one of them sets it"}: in the TUI, never by an agent"

                true ->
                  "; set #{r.name}=<key>, empty removes it"
              end

            "#{r.name}: to #{Enum.join(r.to, " or ")}#{limit}#{how}"
          end

        # A parent relation is a field a change sets too: it moves the fact.
        fields =
          for(f <- k.fields, do: "#{f.name}: #{field_text(f, f.name in ask)}") ++
            for relation <- Kinds.parent_relations(m, kind),
                do:
                  "#{relation}: the key of a #{Kinds.parent_of(m, relation)}; a change moves it there"

        {"kind:#{kind}",
         Blocks.item(
           title: "#{k.label} (#{kind})",
           # A component (`Kinds.components/2`): Facts makes and deletes it with its fact.
           # A kind only a layer writes (nothing by hand: a turn, Runtime's) is no tool.
           fields:
             [
               Blocks.pair(label: "Kind", value: kind),
               Blocks.pair(label: "About", value: String.trim(k.about || "")),
               Blocks.pair(label: "Create asks", value: Enum.join(ask, ", ")),
               Blocks.pair(label: "Id", value: id_text(k)),
               Blocks.pair(
                 label: "Belongs under",
                 value:
                   if(parents == [], do: "nothing; a top kind", else: Enum.join(parents, " or "))
               ),
               Blocks.pair(
                 label: "Has under it",
                 value: if(children == [], do: "nothing", else: Enum.join(children, ", "))
               ),
               Blocks.pair(label: "Fields", value: Enum.join(fields, "\n"))
             ] ++
               if(associations == [],
                 do: [],
                 else: [Blocks.pair(label: "Links", value: Enum.join(associations, "\n"))]
               ) ++
               if(k.agent,
                 do: [Blocks.pair(label: "Agent record", value: k.agent)],
                 else: []
               ) ++
               case Kinds.made_with(m, kind) do
                 [] -> []
                 froms -> [Blocks.pair(label: "Made with", value: Enum.join(froms, ", "))]
               end ++
               if(m.module.actions(kind, nil, nil) == [],
                 do: [Blocks.pair(label: "By hand", value: "no")],
                 else: []
               ),
           # What can be done with one, named as every page names it; `<key>` is its key.
           actions: [
             action(:create, k, path({:new, kind})),
             action(:update, k, "/k/_/<key>/edit"),
             action(:delete, k, "/k/_/<key>/delete")
           ]
         )}
      end

    Frame.page("Kinds", "/", items)
  end

  def render(:unknown, _m, _answers, _form),
    do: Frame.missing("No such page", "Control serves no page at this path.", "/")

  # A page of the contract that could not be worked out, because Facts did not answer
  # (`AtlasControl.Session`): said as a failed read says it, never "No such page".
  def render({:unavailable, _path, failed}, _m, _answers, _form),
    do: Frame.unavailable(failed, "/")

  def render(route, m, answers, form) do
    case Kinds.kind(m, kind_of(route)) do
      %{} = k -> page(route, k.name, k, m, answers, form)
      _ -> Frame.missing("Nothing here", "This page does not exist (any more).", "/")
    end
  end

  defp home(m, kinds) do
    rows =
      for kind <- kinds do
        k = Kinds.kind(m, kind)
        Blocks.row(label: k.plural, detail: Values.first_line(k.about), to: path({:list, kind}))
      end

    Frame.page("Atlas", nil, [
      Blocks.list(
        title: "Atlas",
        rows: rows,
        empty: "Nothing here yet.",
        actions: start_actions(m)
      )
    ])
  end

  # Who views a page, as the model's callbacks take it: also whom it assists, when it is
  # an agent, so it is offered their answers on their behalf.
  @doc false
  def viewer(form), do: %{key: form[:by], kind: form[:by_kind], assists: form[:assists]}

  defp page({:list, kind}, kind, k, m, answers, form) do
    if open_work?(m, kind),
      do: open_work(m, kind, answers, marked(form), form[:by]),
      else: list_page(kind, k, m, answers, form)
  end

  defp page({:item, kind, key}, kind, k, m, [answer | child_answers], form) do
    case answer do
      %{"fact" => nil} ->
        Frame.missing(
          "#{k.label} #{key}",
          "#{key} does not exist (any more).",
          path({:list, kind})
        )

      %{"fact" => fact} ->
        back = path(owner(m, kind, answer) || up(m, kind, fact))
        relations = Kinds.child_relations(m, kind)
        parts = item_parts(m, kind, child_answers)
        work = Supervision.work_presentation(m, kind, fact, parts)
        todo = m.module.todo(kind, fact, parts_by_kind(parts), viewer(form))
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
            actions: page_actions(next),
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

        cond do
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
        Frame.unavailable(failed, path({:list, kind}))
    end
  end

  # Deprecated (contract 0.34.0, no page links here): a fact's secondary menu, what its
  # page offers besides the flow's next step, which the page now shows itself.
  defp page({:more, kind, key}, kind, k, m, [answer | rest], form) do
    title = "More… #{key}"

    case answer do
      %{"fact" => nil} ->
        Frame.missing(title, "#{key} does not exist (any more).", path({:list, kind}))

      %{"fact" => fact} ->
        {_next, more} = offered(m, kind, k, fact, rest, form)

        Frame.page(title, path({:item, kind, key}), [
          Blocks.item(
            title: "#{k.label} #{key}: #{Values.label(k, fact)}",
            fields: [],
            actions: more
          )
        ])

      %{"error" => _} = failed ->
        Frame.unavailable(failed, path({:item, kind, key}))
    end
  end

  defp page(
         {:links, kind, _key, _relation} = route,
         kind,
         k,
         m,
         [_answer | _targets] = answers,
         form
       ),
       do: Links.page(route, kind, k, m, answers, form)

  defp page({:answer, kind, _key, _name} = route, kind, k, m, answers, form),
    do: AnswerPage.page(route, kind, k, m, answers, form)

  defp page({:set, kind, _key, _relation} = route, kind, k, m, answers, form),
    do: Links.page(route, kind, k, m, answers, form)

  defp page(
         {:remove, kind, _key, _relation} = route,
         kind,
         k,
         m,
         [_answer | _rest] = answers,
         form
       ),
       do: Links.page(route, kind, k, m, answers, form)

  defp page({:new, kind, {_relation, _parent}} = route, kind, k, m, [] = answers, form),
    do: Forms.page(route, kind, k, m, answers, form)

  defp page({:new, kind} = route, kind, k, m, [] = answers, form),
    do: Forms.page(route, kind, k, m, answers, form)

  defp page({:edit, kind, _key} = route, kind, k, m, [_answer | _parent_answers] = answers, form),
    do: Forms.page(route, kind, k, m, answers, form)

  defp page({:delete, kind, _key} = route, kind, %{delete_error: error} = k, m, answers, form)
       when is_binary(error),
       do: Forms.page(route, kind, k, m, answers, form)

  defp page({:delete, kind, _key} = route, kind, k, m, [_answer] = answers, form),
    do: Forms.page(route, kind, k, m, answers, form)

  defp page({verb, kind, _key, _run} = route, kind, k, m, answers, form)
       when verb in [:pick_up, :retry, :remove_item],
       do: Supervision.page(route, kind, k, m, answers, form)

  defp page({:hand_over, kind, _key, _run, _by} = route, kind, k, m, answers, form),
    do: Supervision.page(route, kind, k, m, answers, form)

  defp page(_route, _kind, _k, _m, _answers, _form),
    do: Frame.missing("Nothing here", "This page does not exist.", "/")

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

  defp list_page(kind, k, m, [answer | rest], form) do
    # The only top kind's list is the start page; there is nothing to go back to.
    start? = Kinds.top_kinds(m) == [kind]
    # With a start page of assignments, the plan is one key away from it, and back.
    first? = start? and not assigned_start?(m, form[:by_kind])
    {count_answers, status_answers} = Enum.split(rest, length(Kinds.counts(m, kind)))

    case answer do
      %{"facts" => facts} ->
        counted = Values.counted(m, kind, count_answers)
        written = presented_parts(m, kind, status_answers)

        rows =
          facts
          |> Values.sort_facts(k)
          |> Enum.map(fn fact ->
            {tone, since} = Values.status(fact, written.(fact) ++ [fact], form[:by])

            Blocks.row(
              id: fact["key"],
              label: Values.label(k, fact),
              detail: Values.join_detail(Values.detail(k, fact), counted.(fact["key"])),
              kind: k.label,
              icon: Kinds.kind_icon(m, kind),
              to: path({:item, kind, fact["key"]}),
              links: RelatedLists.links(k, fact),
              tone: tone,
              since: since
            )
          end)

        creates? = by_hand?(m, kind, :create)

        list =
          Blocks.list(
            title: k.plural,
            rows: rows,
            empty: "No #{String.downcase(k.plural)} yet.",
            actions:
              page_actions(
                if(creates?, do: [action(:create, k, path({:new, kind}))], else: []) ++
                  if(start?, do: start_actions(m, kind), else: [])
              )
          )

        back = if first?, do: nil, else: "/"
        Frame.page(k.plural, back, [list])

      %{"error" => _} = failed ->
        Frame.unavailable(failed, "/")
    end
  end

  # For a fact of `kind`, its components whose work Facts presents, from the answers to
  # `status_reads/2` (in its order): `fact -> [component fact]`. A failed read is left out:
  # its rows then say nothing of where they stand.
  defp presented_parts(m, kind, answers) do
    found =
      for {{relation, _, _}, %{"facts" => facts}} <-
            Enum.zip(Kinds.presented_components(m, kind), answers),
          do: {relation, Map.new(facts, &{&1["key"], &1})}

    fn fact ->
      for {relation, by_key} <- found,
          key <- get_in(fact, ["links", relation]) || [],
          part = by_key[key],
          part != nil,
          do: part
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
    parts = item_parts(m, kind, rest)
    work = Supervision.work_presentation(m, kind, fact, parts)
    todo = m.module.todo(kind, fact, parts_by_kind(parts), viewer(form))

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
    do: m.module.offers(kind, fact, parts_by_kind(parts), AnswerPage.answer_viewer(m, form))

  # Everything a fact's page offers besides the flow's next step, below its answers and
  # quieter than they are; nothing when there is nothing.
  defp others_block([]), do: []
  defp others_block(more), do: [{"actions", Blocks.actions(actions: more)}]

  # The operations and actions the model offers on a fact's page, for this client; no
  # Delete when the fact is `removed?` instead (Remove). On its own page a button needs
  # not name the kind: Update, Delete (the label, for menus and tools, keeps it).
  defp fact_actions(m, k, fact, form, removed?) do
    for action <- m.module.actions(k.name, fact, viewer(form)),
        not (removed? and action == %{op: :delete}) do
      case action do
        %{op: :update} ->
          own_page(action(:update, k, path({:edit, k.name, fact["key"]})), :update)

        %{op: :delete} ->
          own_page(action(:delete, k, path({:delete, k.name, fact["key"]})), :delete)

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

  defp own_page(action, op), do: Map.put(action, "button", elem(operation(op, nil), 0))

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
        create_key != nil and r.add and by_hand?(m, from, :create),
        from not in made,
        do:
          action(
            :create,
            Kinds.kind(m, from) || Kinds.unknown_kind(from),
            path({:new, from, {relation, key}}),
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
            to: path({page, kind, fact["key"], r.name}),
            icon: "hand_over",
            button: Supervision.button(label),
            help: action[:help] || label
          )
  end

  @doc "Where to go after a fact of `kind` is deleted: its parent, or the list of its kind."
  def after_delete(m, kind, %{"fact" => fact}) when is_map(fact), do: up(m, kind, fact)
  def after_delete(_m, kind, _answer), do: {:list, kind}

  # The page of the fact a component belongs to (`Kinds.components/2`), from what points at it.
  defp owner(m, kind, answer) do
    Enum.find_value(Kinds.relations(m), fn r ->
      with %{} <- r.component,
           true <- kind in r.to,
           [key] <- get_in(answer, ["incoming", r.name]) do
        {:item, "_", key}
      else
        _ -> nil
      end
    end)
  end

  # A fact's parent page, when it points at one through a parent relation.
  defp up(m, kind, fact) do
    parent =
      Enum.find_value(Kinds.relations(m), fn r ->
        with true <- kind in r.from and r.parent,
             [to] <- r.to,
             [parent_key] <- get_in(fact, ["links", r.name]) do
          {:item, to, parent_key}
        else
          _ -> nil
        end
      end)

    parent || {:list, kind}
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

  # The component answers of an item page's reads, after its lists and causes.
  @doc false
  def item_parts(m, kind, rest) do
    {_children, rest} = Enum.split(rest, length(Kinds.child_relations(m, kind)))
    {_causes, part_answers} = Enum.split(rest, length(Kinds.cause_fields(m)))
    parts(m, kind, part_answers)
  end

  # The components Facts answered (one that is not there yet shows nothing): `[{kind, kind
  # view, fact, made}]`, where `made` names the fields made from the fact's key.
  defp parts(m, kind, answers) do
    for {{_relation, part_kind, component}, %{"fact" => %{} = part}} <-
          Enum.zip(Kinds.components(m, kind), answers),
        do:
          {part_kind, Kinds.kind(m, part_kind) || Kinds.unknown_kind(part_kind), part,
           Map.keys(component["values"] || %{})}
  end

  @doc false
  def parts_by_kind(parts), do: Map.new(parts, fn {kind, _k, part, _made} -> {kind, part} end)

  @doc false
  def parent_kind(m, {:new, _kind, {relation, _parent}}),
    do: (Kinds.rel(m, relation) || Kinds.missing_relation(relation)).to |> List.first()

  defp id_text(k) do
    case k.id do
      %{from: from, template: template} when is_binary(from) and is_binary(template) ->
        "made from #{from}: #{template}"

      id ->
        "made: #{id.prefix} and the next number (#{id.prefix}#{String.duplicate("N", id.digits)})"
    end
  end

  defp field_text(f, asked?) do
    notes =
      [
        f.required && "required",
        asked? && "asked on create",
        not f.settable && "set by a #{f.set_by}, never in a form",
        f.guard && "a change is stored only while it is as the form showed it"
      ]
      |> Enum.filter(& &1)

    Enum.join([field_kind(f) | notes], "; ")
  end

  defp field_kind(f) do
    cond do
      is_list(f.values) -> "one of " <> Enum.join(f.values, ", ")
      f.type == "boolean" -> "true or false"
      f.type == "integer" -> "a whole number"
      f.type == "datetime" -> "a date and time in UTC, e.g. 2026-11-04 17:00"
      f.multiline -> "text of several lines"
      true -> "text"
    end
  end
end
