defmodule AtlasControl.Session.Identity do
  @moduledoc false

  alias AtlasControl.Pages
  alias AtlasControl.Session.Reads
  alias AtlasControl.Session.Routing

  # Who is on this session. A TUI is the environment's TUI user for now; anything else is
  # an agent. No sign-in yet: a client is what its hello says.
  # An agent may say which fact it is (`as`, an agent's key), so it is the owner of what
  # is assigned to it and sees what to do (IS-Atlas-54).
  @doc false
  def actor("tui", _as), do: Application.get_env(:atlas_control, :tui_user) || "agent"

  def actor("migration", _as), do: "migration"

  def actor(_client, as) when is_binary(as) and as != "", do: as

  def actor(_client, _as), do: "agent"

  # Writes

  # Who views a page, as the pages take it: the client's key, its kind, which client, and
  # whom it assists when it is an agent (`AtlasBus.Actors.assisted/1`; IS-Atlas-47).
  @doc false
  def viewer(state),
    do: %{
      by: state.by,
      by_kind: state.by_kind,
      client: state.client,
      assists:
        if(state.client not in ["tui", "migration"], do: AtlasBus.Actors.assisted(state.by))
    }

  # What the client was known to be stays while Facts does not answer whether it still is
  # (Facts is busy): only a clear "no such fact" makes it nobody, so the start page does not
  # flip to the plan and back.
  @doc false
  def known_kind(%{by_kind: nil}, found), do: found

  def known_kind(state, nil) do
    case Reads.ask(state.by_kind, %{"key" => state.by}) do
      %{"fact" => nil} -> nil
      _ -> state.by_kind
    end
  end

  def known_kind(_state, found), do: found

  # Which kind of fact the client is and its name (its fact's label), for a boot. While
  # Facts does not answer, the kind stays (`known_kind/2`) and so does the name read last;
  # a client of a kind without a name read yet is named by its key.
  @doc false
  def booting(state) do
    {found, fact} = actor_fact(state)
    by_kind = known_kind(state, found)

    by_name =
      cond do
        by_kind == nil -> nil
        fact != nil -> Pages.Values.label(Pages.Kinds.kind_view(state.model, by_kind), fact)
        by_kind == state.by_kind and state.by_name != nil -> state.by_name
        true -> state.by
      end

    %{state | by_kind: by_kind, by_name: by_name}
  end

  # The kind of fact the client is (the user at a TUI), or nil (an agent, a migration):
  # the kind whose ids its key fits, when a fact with that key exists.
  @doc false
  def actor_kind(state), do: state |> actor_fact() |> elem(0)

  # `{kind, fact}` of the client, or `{nil, nil}`.
  defp actor_fact(state) do
    route = {:item, "_", state.by}

    resolved =
      case Pages.resolve(route, state.model) do
        :unknown -> Routing.by_key(route, nil, state)
        resolved -> resolved
      end

    case resolved do
      {:item, kind, key} ->
        case Reads.ask(kind, %{"key" => key}) do
          %{"fact" => %{} = fact} -> {kind, fact}
          _ -> {nil, nil}
        end

      _ ->
        {nil, nil}
    end
  end

  # A hint that the fact the client is was made or deleted: which kind of fact the client
  # is, found again. `{state, changed?}`.
  @doc false
  def client_kind(state, changes) do
    about? =
      Enum.any?(changes, fn {_position, entries} ->
        Enum.any?(entries, &(&1["key"] == state.by and &1["op"] in ["create", "delete"]))
      end)

    by_kind = if about?, do: known_kind(state, actor_kind(state)), else: state.by_kind

    if by_kind == state.by_kind do
      {state, false}
    else
      state = %{state | by_kind: by_kind}
      {put_in(state.count.set, nil), true}
    end
  end

  @doc false
  def workers_reader?(state) do
    readers = get_in(state.model.settings || %{}, ["workers", "read", "actors"])
    is_list(readers) and state.by in readers
  end
end
