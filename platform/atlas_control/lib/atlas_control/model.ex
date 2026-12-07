defmodule AtlasControl.Model do
  @moduledoc """
  The model Control serves pages for: a module the domain compiles, wired by
  configuration at boot:

      config :atlas, model: SomeModel

  Control reads it when it starts; a missing module, or one without these callbacks,
  refuses the start. Control names no model and no kind: every title, field, choice,
  rule and word on a page is the model's, or the fact's.

  Besides its own callbacks, Control calls three that the component that runs turns
  declares (`turn/0`, `guidance/0` and `read_first/2`): the turn a worker is in, the
  durable guidance records, and what a worker reads first. A model implements them once.
  """

  @typedoc "Who views a page: the client's key, and the kind of fact it is (or nil)."
  @type viewer :: %{key: String.t() | nil, kind: String.t() | nil}

  @typedoc "Facts' answer to a read."
  @type answer :: map

  @doc """
  The native shell: `%{"title", "tabs"}` (each tab `%{"id", "label", "to"}`, and
  `"assigned"` for the start page of assignments), with the tabs the environment's
  settings add (`settings["tabs"]`), after the model's, and optionally `"default"`, the
  id of the tab a client opens on without a target; nil when the model has none.
  """
  @callback shell(settings :: map) :: nil | map

  @doc """
  What a client opens on: `%{assigned, open, open_for_you, supervised_by_you, actions,
  flows}`. `assigned` is nil or `%{relation, title, empty, count}`: a client that is a fact
  of a kind `relation` points at opens on what points at it through it; `open` is nil or
  `%{title, empty}`: the list of a kind the relation starts at shows every open fact, for
  everyone, with the flow its work is in; `actions` (`%{kind, key, label}`) open a kind's
  list from the start page; `flows` (`%{subflow => label}`) is each subflow's short name,
  which a row says for the flow Facts presents its work in.

  Supervision (work acquisition decision 2026-11-17, §5.6–5.8), both nil without it:
  `open_for_you` is `%{title, count, empty, relation, inputs, spans}`, each span
  `%{subflow, subject, written_on, span, label, states, with, with_subjects, creates}`: the
  runs in a span of their subflow without a human supervisor, to pick up (`written_on`: the
  kind the span's work is written on, whose read carries its `"presentation"`: the kind
  the subflow's projection `on` points at, or the subject itself; `creates`: the kinds the
  subflow's tasks make under the subject); `supervised_by_you` is
  `%{title, count, empty, relation, inputs, work}`: the runs `relation` links to the
  client, and its running work, `work` (nil or `%{kind, of, for, ended}`: the facts of
  `kind` done for it through `for`, of a span's subject or its `with` subjects through
  `of`, running while `ended` is empty). `inputs` is the kind a pickup or hand-over is
  sent as.
  """

  @callback start_page() :: map

  @doc """
  Every kind, sorted by name: `%{name, label, plural, icon, about, top, newest_first, primary,
  id, fields, relations, counts, progress, shows_progress, done_label,
  late, start, agent, delete_error, page, hidden, presented}` (`presented`: work on its facts is
  presented, so a read of them asks Facts for their `"presentation"`; `icon`: the kind's
  semantic icon name, or nil; `page`: nil, or its page as a stack of simple blocks, as the
  model writes it: `%{"state", "intro", "items", "details"}`). `id` is `%{prefix,
  digits, first, from, template, prefixes}`; `fields` are in the order pages show them, each
  `%{name, label, type, values, labels, required, hint, settable, set_by, multiline, guard,
  format, url, cause}` (`guard`: a change from the kind's form is made over the field's
  value as the form showed it); `relations` are those that start at the kind, sorted by name, each
  `%{name, label, description, from, to, one, parent, inverse_label, component, set_by,
  only_target, set, remove, change, requires_completed_children, closes_parent, limit,
  add}`.
  """
  @callback kinds() :: [map]

  @doc """
  What a create (`:create`) or change (`:edit`) form of `kind` asks: `%{ask, defaults,
  made_from, decides, producer, proposer}`, where `made_from` is the field the id is made
  from (never changed), `decides` is nil or `%{relation, writes}`: a change that sets a
  value of `writes` links the client that makes it through `relation`, `producer` is nil
  or the relation a create links to who puts the fact in (the client, or whom the agent
  assists; never from the form), and `proposer` nil or the relation a create links to
  the one who proposes it (the client, when it assists nobody). Nil for no kind.
  """
  @callback form(kind :: String.t(), :create | :edit) :: nil | map

  @doc "The key of a new fact of `kind` whose id is made from a field of `values`."
  @callback key(kind :: String.t(), values :: map) :: {:ok, String.t()} | {:error, String.t()}

  @doc """
  With `fact` nil, the operations `kind` offers by hand (`:create`, `:update`,
  `:delete`). With a fact, the actions its page offers: `%{op: :update | :delete}`, and
  each the model adds, `%{label, key, to}`.
  """
  @callback actions(kind :: String.t(), fact :: nil | map, viewer) :: [atom | map]

  @doc """
  What the owner of `fact` is to do, for a `viewer` that is its owner, or nil: `%{title,
  expected, why, instructions, section, answers, words}`. `parts` are the facts the fact
  is made with (its components), by kind, as Control read them.
  """
  @callback todo(kind :: String.t(), fact :: map, parts :: map, viewer) :: nil | map

  @doc """
  The change the owner's answer `name` writes on `item` (`%{"fact", "parts"}`), or an
  answer `offers/4` gives the viewer: `{:write, %{"values", "self", "label", "note",
  "append", "current"}}` (`append`: lines to add to fields, `{note}` the note; `current`
  those fields as they are), or `{:refuse, why}`.
  """
  @callback answer(kind :: String.t(), name :: String.t(), item :: map, viewer) ::
              {:write, map} | {:refuse, String.t()}

  @doc """
  The answers the state of the work on `fact` offers `viewer` whoever owns it: those it
  gives to whom the fact links (`by:`, its producer), each as `todo/4` gives an answer.
  """
  @callback offers(kind :: String.t(), fact :: map, parts :: map, viewer) :: [map]

  @doc "The restart a completed run offers to this viewer, or nil."
  @callback restart(kind :: String.t(), fact :: map, parts :: map, viewer, actors :: map) ::
              nil | map

  @doc """
  The names of the machines (Runtimes) the Machines page shows, or nil: `"kind"` (key:
  the Runtime's id), `"configuration"`, `"policy_version"`, `"upgrades"` (`kind`, `of`,
  `build`, `step`, `ended`, `failed_step`, `reason`), `"attempts"` (`kind`, `on`, `of`,
  `slot`, `machine`, `started`, `ended`, `result`) and `"work"` (`of`, `stage`).
  """
  @callback machines() :: nil | map

  @doc "The product, project, program and ancestry relation names for context filtering, or nil."
  @callback scope() :: nil | map

  # The callbacks of the component that runs turns that Control calls too, and the
  # configured actors the model's owners name (the flow runner's `actors/0`).
  @shared [turn: 0, guidance: 0, read_first: 2, actors: 0]

  @doc "The model Control is wired to, checked: raises when it is missing or wrong."
  def configured!, do: check!(Application.fetch_env!(:atlas, :model))

  @doc "`model` when it implements this behaviour and the shared callbacks; raises otherwise."
  def check!(model) do
    unless is_atom(model) and Code.ensure_loaded?(model),
      do: raise(ArgumentError, "the model #{inspect(model)} is not a module Control can load")

    missing =
      for {name, arity} <- __MODULE__.behaviour_info(:callbacks) ++ @shared,
          not function_exported?(model, name, arity),
          do: "#{name}/#{arity}"

    if missing != [],
      do: raise(ArgumentError, "the model #{inspect(model)} lacks #{Enum.join(missing, ", ")}")

    model
  end

  @doc """
  The actors `model`'s owners name, as `configured` (`%{role => key}`, the environment's
  settings) fills them (`AtlasBus.Actors.resolve/2`). Raises when it does not fill one:
  Control does not start without it.
  """
  def actors!(model, configured \\ AtlasBus.Actors.configured()) do
    case AtlasBus.Actors.resolve(check!(model).actors(), configured) do
      {:ok, actors} -> actors
      {:error, why} -> raise ArgumentError, "Control does not start: " <> why
    end
  end

  @doc """
  The model as Control serves it: `%{module, kinds, relations, start, turn, guidance,
  machines, scope, settings}`, its kinds and relations by name, with the environment's settings for
  Control (`"tabs"`: the shell's added tabs; `"workers"`: who may read and submit worker
  guidance). Built once, when Control starts.
  """
  def catalog(model, settings \\ %{}) do
    model = check!(model)
    kinds = model.kinds()

    %{
      module: model,
      settings: settings || %{},
      kinds: Map.new(kinds, &{&1.name, &1}),
      relations: Map.new(for(k <- kinds, r <- k.relations, do: {r.name, r})),
      start: model.start_page(),
      turn: model.turn(),
      guidance: model.guidance(),
      machines: model.machines(),
      scope: model.scope()
    }
  end
end
