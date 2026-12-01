defmodule AtlasFlow.WorkSource.Registered do
  @moduledoc """
  The work source credentials registered in Facts (IS-Atlas-116, UC-Atlas-50): those a
  supervisor made through Control when installing a Runtime (`atlas runtime install`),
  next to the core secret's (`AtlasFlow.WorkSource.Credentials.load/0`). So a new Runtime
  is admitted without a core secret or a restart.

  A machinery fact whose `credential_sha256` is 64 lowercase hex and whose `runs_for`
  links one holder is the credential `%{key => %{holder: holder, token_sha256: sha}}`:
  the Runtime's id is the machinery's key, its holder the one `runs_for` links.
  Nothing else is read; a fact without either is no credential. Only the hash is ever in
  Facts. Facts stores both only from that holder themselves, through a Control session
  (the model's write rules: the supervisor links themselves and alone sets the digest;
  changing the link clears it), so the holder still never comes from a request. A
  machinery whose key the core secret names is never a registered credential (`exclude`,
  default the secret's Runtime ids): the secret wins, for Flow and Code alike.

  The credentials are read from Facts by this process, attached to the Bus as
  `flow/registered` (a read goes from an attached process, `AtlasFlow.Talk`): when it
  starts and then every `ttl` (10 s). They are kept in a public ETS table it owns, which
  a caller reads in its own process, so a request never waits for Facts. Clearing a
  machinery's `credential_sha256` turns its Runtime away within `ttl`. While Facts does
  not answer, the last credentials read stay for at most `max_age` (30 s) after that
  read, then there are none until Facts answers again: a revocation Facts holds but this
  process could not read is never honoured for longer; before any were read, there are
  none.

  `credentials/1` serves Flow's listener (`AtlasFlow.Backend.Listener`) and
  `runtime_digests/1` Code's Git endpoint (through the `registered` of Code's `git` settings).

  The Bus link's tokens (`bus_digests/1`, for `AtlasBus.Link.Server` through the
  `registered` of the core's `bus_link` settings) are read in the same read, under the
  same rules: a machinery whose `bus_credential_sha256` is 64 lowercase hex and whose
  `runs_for` links one holder, kept at most `max_age`. The Bus's own secret
  (`ATLAS_BUS_LINK_TOKEN`) wins in the link server; the work source's secret (`exclude`)
  does not concern the Bus.
  Options of `start_link/1`: `name` (default this module), `ttl` and `max_age` (ms),
  `exclude` (Runtime ids), `read` (a `Talk.read/2`-like function, for tests), `clock` (ms,
  default `System.monotonic_time(:millisecond)`, for tests), `wall`, `held` and `presence`
  (below, for tests) and `endpoint` (default `flow/registered`; nil attaches none, for tests).
  `refresh/1` reads at once, for tests.

  **A new credential overlaps the old one** (`previous_credential_sha256`,
  `previous_bus_credential_sha256`, `previous_until`, written with the new digests by
  `atlas runtime install --new-credential`): the replaced credentials stay admitted, for Flow,
  Code and the Bus, so the Runtime that still holds them renews, uploads and reports what it
  holds, until the handoff; or once `previous_until` (wall clock, `wall:` option) has passed
  while no live lease is left that they may hold, no link admitted by the replaced Bus
  credential is there or was within its reconnect grace (`presence`, below), and Facts
  holds no unsettled turn of the machine's (below); while either cannot be told, they stay.
  Such a lease is one Dispatch holds for the Runtime that no poll with the current
  credential was granted (`held:` option, default `AtlasFlow.Dispatch.granted_with/1`;
  while Dispatch cannot tell, every lease counts).

  The handoff is Dispatch's (`hand_off/3`), never a request's: a poll with the current
  credential that proves it holds every such lease (by each lease's capability, which only
  the process it was granted to and its restarts have; `AtlasFlow.Dispatch`), so nothing is
  left that only the replaced credential could settle. Another request, or a poll that
  leaves one out (a validation request, the new credential on another machine), hands
  nothing off. Nor does any poll while the process on the replaced credentials may still be
  there: while the Bus has a link of the Runtime's machine admitted by the replaced Bus
  credential, or had one within the link's reconnect grace, also after a core restart
  (`presence`: a `{module, function}` or 2-arity function given the machine and `[raw
  sha256]`, true once no such link is or was; default `config :atlas_flow,
  :bus_link_presence`, `AtlasBus.Link.Server.gone?/2` where the core has a Bus link). That
  process may report over its link what no lease shows (its native turns): nor, then, while
  Facts holds a turn of the machine's that is `running` and whose `lease_until` has not
  passed, read when the handoff is asked (and for `previous_until` on each read, only while
  an overlap is pending), or Facts cannot tell. A link gone a while proves nothing alone: a
  partitioned process may still report its turn. Without a replaced Bus credential, or
  without a Bus link server (`presence` nil), there is no link to wait for; while
  `presence` cannot answer, nothing is handed off. The handoff is
  durable: this process records the current digest as the machinery's `handed_off_sha256`
  (Flow's own field) in Facts first, so a core restart never admits the replaced ones
  again; until that write is stored nothing is handed off, and the next such poll tries
  again. Clearing the previous digests (`--revoke-old`) ends the overlap at the next read,
  live leases or not.
  """
  use GenServer
  require Logger

  alias AtlasFlow.Talk
  alias AtlasFlow.WorkSource.Credentials

  @kind "machinery"
  @turn "turn"
  @sha "credential_sha256"
  @bus_sha "bus_credential_sha256"
  @previous "previous_credential_sha256"
  @previous_bus "previous_bus_credential_sha256"
  @until "previous_until"
  @handed_off "handed_off_sha256"
  @holder "runs_for"
  @ttl 10_000
  @max_age 30_000
  @endpoint "flow/registered"
  @sha_pattern ~r/\A[0-9a-f]{64}\z/

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, Keyword.put(opts, :name, name), name: name)
  end

  @impl true
  def init(opts) do
    table = :ets.new(Keyword.fetch!(opts, :name), [:named_table, :public, read_concurrency: true])
    clock = Keyword.get(opts, :clock, &now/0)
    wall = Keyword.get(opts, :wall, fn -> System.os_time(:millisecond) end)
    held = Keyword.get(opts, :held, &AtlasFlow.Dispatch.granted_with/1)

    presence =
      Keyword.get_lazy(opts, :presence, fn ->
        Application.get_env(:atlas_flow, :bus_link_presence)
      end)

    :ets.insert(
      table,
      {:settings, clock, Keyword.get(opts, :max_age, @max_age), wall, held, presence}
    )

    case Keyword.get(opts, :endpoint, @endpoint) do
      nil -> :ok
      endpoint -> :ok = AtlasBus.attach(endpoint)
    end

    state = %{
      table: table,
      read: Keyword.get(opts, :read, &Talk.read/2),
      ttl: Keyword.get(opts, :ttl, @ttl),
      clock: clock,
      wall: wall,
      presence: presence,
      exclude: Keyword.get_lazy(opts, :exclude, &secret_ids/0)
    }

    {:ok, state, {:continue, :refresh}}
  end

  # The Runtime ids the core secret names: never a registered credential.
  defp secret_ids do
    case Credentials.load() do
      {:ok, credentials} -> Map.keys(credentials)
      _unset_or_invalid -> []
    end
  end

  @impl true
  def handle_continue(:refresh, state), do: {:noreply, refreshed(state)}

  @impl true
  def handle_info(:refresh, state), do: {:noreply, refreshed(state)}

  @impl true
  def handle_call(:refresh, _from, state), do: {:reply, :ok, read_now(state)}

  # One writer of handoffs: a second covering poll finds it recorded. Only to the credential
  # that is current now: one replaced meanwhile is handed nothing; and only once the replaced
  # Bus credential's link is gone.
  def handle_call({:hand_off, runtime, sha}, _from, state) do
    cond do
      current(state.table, runtime) != sha ->
        {:reply, {:error, :not_current}, state}

      handed_off?(state.table, runtime) ->
        {:reply, :ok, state}

      not old_link_gone?(state, runtime) ->
        {:reply, {:error, :old_link}, state}

      busy(state, [runtime]) != %{known: true, machines: []} ->
        {:reply, {:error, :turns}, state}

      write_hand_off(runtime, sha) == :ok ->
        :ets.insert(state.table, {{:handed_off, runtime}, sha})
        {:reply, :ok, state}

      true ->
        {:reply, {:error, :unavailable}, state}
    end
  end

  # No link admitted by the replaced Bus credential, now or within the Bus's reconnect grace.
  defp old_link_gone?(state, runtime),
    do: link_gone?(state.presence, runtime, fresh(state.table, :previous)[runtime])

  defp link_gone?(presence, runtime, %{previous_bus_sha256: sha}) when presence != nil,
    do: gone?(presence, runtime, raw([sha]))

  defp link_gone?(_presence, _runtime, _no_replaced_bus_credential_or_no_bus_link), do: true

  # True only when the link server says so; nothing it raises or exits with hands off.
  defp gone?(presence, machine, digests) do
    answer =
      case presence do
        {module, function} -> apply(module, function, [machine, digests])
        function when is_function(function, 2) -> function.(machine, digests)
      end

    answer == true
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  # `handed_off_sha256` on the machinery, by Flow, through this process's Bus endpoint.
  defp write_hand_off(runtime, sha) do
    content = %{
      "op" => "change",
      "key" => runtime,
      "values" => %{@handed_off => sha},
      "version" => nil,
      "by" => "flow",
      "cause" =>
        "a poll with the new credential holds every live lease: the previous ones are no longer admitted"
    }

    case Talk.put(@kind, content) do
      {:stored, _position} ->
        :ok

      other ->
        Logger.warning("flow registered: handoff of #{runtime} not recorded: #{inspect(other)}")
        :error
    end
  end

  defp refreshed(state) do
    Process.send_after(self(), :refresh, state.ttl)
    read_now(state)
  end

  # A read that fails keeps the last credentials, which then expire with their age.
  defp read_now(state) do
    with {:ok, facts} <- fetch(state.read) do
      at = state.clock.()
      credentials = Map.drop(from_facts(facts), state.exclude)
      :ets.insert(state.table, {:credentials, credentials, at})
      # The Bus has its own secret, which wins in the link server: the work source's static
      # Runtime ids say nothing about a machine's Bus link.
      :ets.insert(state.table, {:bus, bus_from_facts(facts), at})
      previous = previous_from_facts(facts)
      :ets.insert(state.table, {:previous, previous, at})
      :ets.insert(state.table, {:busy, busy(state, overlapping(previous, credentials)), at})
    end

    state
  end

  # The machines whose replaced credentials are not handed off yet: only theirs are asked
  # about (Facts' turns are read only while there is such an overlap).
  defp overlapping(previous, credentials) do
    for {machine, %{handed_off: handed_off}} <- previous,
        handed_off != (credentials[machine] || %{})[:token_sha256],
        do: machine
  end

  # `%{known: true, machines: [machine]}`: those of `machines` with an unsettled turn in
  # Facts (`running`, its lease not yet run out: its Runtime may still report it, over the
  # Bus link of the credentials it runs on); `%{}` (unknown) when Facts does not answer.
  defp busy(_state, []), do: %{known: true, machines: []}

  defp busy(state, machines) do
    case fetch(state.read, @turn) do
      {:ok, turns} ->
        wall = state.wall.()
        %{known: true, machines: Enum.filter(machines, &unsettled?(turns, &1, wall))}

      :unavailable ->
        %{}
    end
  end

  defp unsettled?(turns, machine, wall) do
    Enum.any?(turns, fn turn ->
      values = turn["values"] || %{}

      values["machine"] == machine and values["state"] == "running" and
        not lapsed?(values["lease_until"], wall)
    end)
  end

  defp lapsed?(until, wall) when is_binary(until) do
    case DateTime.from_iso8601(until) do
      {:ok, at, _} -> DateTime.to_unix(at, :millisecond) <= wall
      _ -> false
    end
  end

  defp lapsed?(_no_lease_until, _wall), do: false

  # An unsettled turn of `runtime`'s, as last read; also while that is unknown or stale.
  defp busy?(name, runtime) do
    case fresh(name, :busy) do
      %{known: true, machines: machines} -> runtime in machines
      _unknown -> true
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  @doc "Read the credentials from Facts now (tests)."
  def refresh(name \\ __MODULE__), do: GenServer.call(name, :refresh)

  @doc """
  The registered credentials (`AtlasFlow.WorkSource.Credentials.t()`), as last read, when
  that read is at most `max_age` old. `%{}` otherwise, before the first read, and when the
  table `name` is not running.
  """
  @spec credentials(atom()) :: AtlasFlow.WorkSource.Credentials.t()
  def credentials(name \\ __MODULE__), do: fresh(name, :credentials)

  @doc """
  The registered Bus link digests, `%{machine => raw 32-byte sha256}`, under the rules of
  `credentials/1`: `%{}` when stale, before the first read, or without the table.
  """
  @spec bus_digests(atom()) :: %{String.t() => [binary()]}
  def bus_digests(name \\ __MODULE__) do
    Map.new(fresh(name, :bus), fn {machine, sha} ->
      {machine, raw([sha | List.wrap(overlap(name, machine)[:previous_bus_sha256])])}
    end)
  end

  @doc """
  The digests each registered Runtime is admitted with, `%{runtime_id => [raw sha256]}`:
  its credential, and during an overlap the one it replaced (Code's Git endpoint).
  """
  @spec runtime_digests(atom()) :: %{String.t() => [binary()]}
  def runtime_digests(name \\ __MODULE__) do
    Map.new(credentials(name), fn {runtime, %{token_sha256: sha}} ->
      {runtime, raw([sha | List.wrap(overlap(name, runtime)[:previous_sha256])])}
    end)
  end

  @doc """
  The client a registered bearer token stands for (`Credentials.lookup/2`), with the digest
  (hex) it matched: its current credential's, or, during an overlap, the one it replaced.
  Admitting either hands nothing off (`standing/3`, `hand_off/3`).
  """
  @spec lookup(atom(), term()) :: {:ok, Credentials.client(), String.t()} | :unauthenticated
  def lookup(name \\ __MODULE__, token) do
    credentials = credentials(name)

    with :unauthenticated <- matched(credentials, token) do
      name |> previous_credentials(credentials) |> matched(token)
    end
  end

  defp matched(credentials, token) do
    case Credentials.lookup(credentials, token) do
      {:ok, {runtime, _holder} = client} -> {:ok, client, credentials[runtime].token_sha256}
      :unauthenticated -> :unauthenticated
    end
  end

  # The credentials the replaced ones still stand for, during an overlap.
  defp previous_credentials(name, credentials) do
    for {runtime, entry} <- credentials,
        %{previous_sha256: sha} <- [overlap(name, runtime)],
        into: %{},
        do: {runtime, %{entry | token_sha256: sha}}
  end

  @doc """
  Where the credential with digest `sha` (hex, as `lookup/2` matched it; nil: the core
  secret's) stands for `runtime` now: `:current`; `:handing_off`, current while the one it
  replaced is still admitted; `:previous`, that one; or `:refused`.
  """
  @spec standing(atom(), String.t(), String.t() | nil) ::
          :current | :handing_off | :previous | :refused
  def standing(name \\ __MODULE__, runtime, sha)
  def standing(_name, _runtime, nil), do: :current

  def standing(name, runtime, sha) do
    overlap = overlap(name, runtime)

    cond do
      sha == current(name, runtime) and overlap == %{} -> :current
      sha == current(name, runtime) -> :handing_off
      sha == overlap[:previous_sha256] -> :previous
      true -> :refused
    end
  end

  @doc """
  The handoff of `runtime` to its current credential, digest `sha` (Dispatch's, on a poll
  with it that holds every live lease the replaced one may hold): once the replaced Bus
  credential's link is gone (`presence`), recorded in Facts first, then the replaced
  credentials are no longer admitted. `:ok`, or `{:error, why}` while it is not recorded
  (`:old_link` while that link may still be there).
  """
  @spec hand_off(atom(), String.t(), String.t()) :: :ok | {:error, term()}
  def hand_off(name \\ __MODULE__, runtime, sha) do
    GenServer.call(name, {:hand_off, runtime, sha}, 15_000)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  # The previous credentials of `runtime` still admitted: before the handoff to its current
  # credential, and before `previous_until`, or after it while a live lease may still be
  # theirs or the replaced Bus credential's link is there or was within the reconnect grace
  # (a Runtime still running on them, its native turns reported over that link). `%{}` when
  # none.
  defp overlap(name, runtime) do
    with [{:settings, _clock, _max_age, wall, held, presence}] <- :ets.lookup(name, :settings),
         %{until: until} = previous <- fresh(name, :previous)[runtime],
         false <- handed_off?(name, runtime),
         true <-
           wall.() < until or held_otherwise?(held.(runtime), current(name, runtime)) or
             not link_gone?(presence, runtime, previous) or busy?(name, runtime) do
      Map.drop(previous, [:until, :handed_off])
    else
      _ -> %{}
    end
  rescue
    ArgumentError -> %{}
  end

  # A live lease of the Runtime's that no poll with its current credential was granted.
  defp held_otherwise?(:unknown, _current), do: true
  defp held_otherwise?(granted_with, current), do: Enum.any?(granted_with, &(&1 != current))

  defp current(name, runtime), do: (fresh(name, :credentials)[runtime] || %{})[:token_sha256]

  # Handed off to its current credential: as recorded in Facts, or by this process.
  defp handed_off?(name, runtime) do
    current = current(name, runtime)

    current != nil and
      (fresh(name, :previous)[runtime][:handed_off] == current or
         :ets.lookup(name, {:handed_off, runtime}) == [{{:handed_off, runtime}, current}])
  end

  defp raw(shas), do: Enum.map(shas, &Base.decode16!(&1, case: :lower))

  defp fresh(name, tag) do
    with [{:settings, clock, max_age, _wall, _held, _presence}] <- :ets.lookup(name, :settings),
         [{^tag, values, read_at}] <- :ets.lookup(name, tag),
         true <- clock.() - read_at <= max_age do
      values
    else
      _ -> %{}
    end
  rescue
    ArgumentError -> %{}
  end

  @doc "The credentials the machinery facts `facts` (Facts' wire form) stand for."
  @spec from_facts([map()]) :: AtlasFlow.WorkSource.Credentials.t()
  def from_facts(facts) when is_list(facts) do
    for %{"key" => key} = fact <- facts,
        is_binary(key) and key != "",
        sha = (fact["values"] || %{})[@sha],
        is_binary(sha) and Regex.match?(@sha_pattern, sha),
        [holder] <- [List.wrap((fact["links"] || %{})[@holder])],
        is_binary(holder) and holder != "",
        into: %{},
        do: {key, %{holder: holder, token_sha256: sha}}
  end

  @doc "The Bus link digests (hex) the machinery facts `facts` stand for, by machine."
  @spec bus_from_facts([map()]) :: %{String.t() => String.t()}
  def bus_from_facts(facts) when is_list(facts) do
    for %{"key" => key} = fact <- facts,
        is_binary(key) and key != "",
        sha = (fact["values"] || %{})[@bus_sha],
        is_binary(sha) and Regex.match?(@sha_pattern, sha),
        [holder] <- [List.wrap((fact["links"] || %{})[@holder])],
        is_binary(holder) and holder != "",
        into: %{},
        do: {key, sha}
  end

  @doc """
  The overlaps the machinery facts `facts` stand for, by key: `%{previous_sha256,
  previous_bus_sha256, until}` (hex digests, `until` in Unix ms), for a fact whose
  `previous_until` is an ISO 8601 time and that has a well-formed previous digest.
  """
  @spec previous_from_facts([map()]) :: %{String.t() => map()}
  def previous_from_facts(facts) when is_list(facts) do
    for %{"key" => key} = fact <- facts,
        is_binary(key) and key != "",
        values = fact["values"] || %{},
        {:ok, until, _} <- [DateTime.from_iso8601(to_string(values[@until]))],
        previous = digests_of(values),
        previous != %{},
        into: %{},
        do:
          {key,
           previous
           |> Map.put(:until, DateTime.to_unix(until, :millisecond))
           |> Map.put(:handed_off, values[@handed_off])}
  end

  defp digests_of(values) do
    for {field, name} <- [{@previous, :previous_sha256}, {@previous_bus, :previous_bus_sha256}],
        sha = values[field],
        is_binary(sha) and Regex.match?(@sha_pattern, sha),
        into: %{},
        do: {name, sha}
  end

  defp fetch(read, kind \\ @kind) do
    case read.(kind, %{"linked" => %{}, "plain" => true}) do
      %{"facts" => facts} when is_list(facts) -> {:ok, facts}
      _ -> :unavailable
    end
  catch
    _, _ -> :unavailable
  end
end
