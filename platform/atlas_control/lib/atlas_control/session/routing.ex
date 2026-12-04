defmodule AtlasControl.Session.Routing do
  @moduledoc false

  alias AtlasControl.Pages
  alias AtlasControl.Session.Reads

  # "No such page" only for a path the contract has no page for. A page of the contract
  # that cannot be worked out because Facts did not answer (on which kind holds a key) is
  # `{:unavailable, path, failed}`: it says so, and a refresh works it out again.
  @doc false
  def route(to, state) do
    case Pages.route(to) do
      :unknown ->
        :unknown

      route ->
        case Pages.resolve(route, state.model) do
          :unknown -> by_key(route, to, state)
          resolved -> resolved
        end
    end
  end

  # `_` in place of a kind, for a key no id prefix claims: the kind without a prefix that
  # has it, asked of Facts (ids made from a name have no prefix).
  @doc false
  def by_key({page, "_", key}, to, state) when page in [:item, :more, :edit, :delete] do
    case Reads.kind_holding(key, state) do
      {:ok, kind} -> {page, kind, key}
      %{"error" => _} = failed -> {:unavailable, to, failed}
      nil -> :unknown
    end
  end

  def by_key({:links, "_", key, relation}, to, state) do
    case Reads.kind_holding(key, state) do
      {:ok, kind} -> Pages.resolve({:links, kind, key, relation}, state.model)
      %{"error" => _} = failed -> {:unavailable, to, failed}
      nil -> :unknown
    end
  end

  def by_key(_route, _to, _state), do: :unknown

  # `/` for a client that is a fact of a kind the start's relation points at:
  # what is assigned to it, when the model has such a start page.
  @doc false
  def start(:home, state) do
    if Pages.WorkScreens.assigned_start?(state.model, state.by_kind),
      do: {:assigned, state.by},
      else: :home
  end

  # The supervision screens and Hand over… read for the client too (its running work).
  def start({screen, _by}, state) when screen in [:open_for_you, :supervised_by_you],
    do: {screen, state.by}

  # A group of a screen reads for the client as its screen does; what is assigned
  # only for a client that has it (`start(:home, state)`).
  def start({:group, :assigned, key, _by}, state) do
    if Pages.WorkScreens.assigned_start?(state.model, state.by_kind),
      do: {:group, :assigned, key, state.by},
      else: :unknown
  end

  def start({:group, screen, key, _by}, state), do: {:group, screen, key, state.by}

  def start({:hand_over, kind, key, run}, state), do: {:hand_over, kind, key, run, state.by}

  def start(route, _state), do: route

  @doc false
  def current_path({:assigned, _}), do: "/"

  def current_path(:home), do: "/"

  def current_path(:unknown), do: "/"

  def current_path({:unavailable, path, _failed}), do: path

  def current_path(route), do: Pages.path(route)
end
