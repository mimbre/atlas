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
  default `System.monotonic_time(:millisecond)`, for tests) and `endpoint` (default
  `flow/registered`; nil attaches none, for tests). `refresh/1` reads at once, for tests.

  **A new credential overlaps the old one** (`previous_credential_sha256`,
  `previous_bus_credential_sha256`, written with the new digests by `atlas runtime install
  --new-credential`): the replaced credentials stay admitted next to the current ones, for
  Flow, Code and the Bus, for as long as they are set. No time, poll or presence ends them:
  their supervisor does, explicitly, with `atlas runtime install --retire-old` once the
  Runtime runs on the new ones, or `--revoke-old` at once. Cleared, they are refused from
  the next read (within `ttl`), and a Bus link they admitted is revoked at its next recheck.
  A replaced credential stands only next to a current one: clearing the current digest
  ends both.
  """
  use GenServer

  alias AtlasFlow.Talk
  alias AtlasFlow.WorkSource.Credentials

  @kind "machinery"
  @sha "credential_sha256"
  @bus_sha "bus_credential_sha256"
  @previous "previous_credential_sha256"
  @previous_bus "previous_bus_credential_sha256"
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
    :ets.insert(table, {:settings, clock, Keyword.get(opts, :max_age, @max_age)})

    case Keyword.get(opts, :endpoint, @endpoint) do
      nil -> :ok
      endpoint -> :ok = AtlasBus.attach(endpoint)
    end

    state = %{
      table: table,
      read: Keyword.get(opts, :read, &Talk.read/2),
      ttl: Keyword.get(opts, :ttl, @ttl),
      clock: clock,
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

  defp refreshed(state) do
    Process.send_after(self(), :refresh, state.ttl)
    read_now(state)
  end

  # A read that fails keeps the last credentials, which then expire with their age.
  defp read_now(state) do
    with {:ok, facts} <- fetch(state.read) do
      at = state.clock.()
      :ets.insert(state.table, {:credentials, Map.drop(from_facts(facts), state.exclude), at})
      # The Bus has its own secret, which wins in the link server: the work source's static
      # Runtime ids say nothing about a machine's Bus link.
      :ets.insert(state.table, {:bus, bus_from_facts(facts), at})
      :ets.insert(state.table, {:previous, previous_from_facts(facts), at})
    end

    state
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
  The registered Bus link digests, `%{machine => [raw 32-byte sha256]}`: the current one
  and, while it is set, the one it replaced; under the rules of `credentials/1`: `%{}` when
  stale, before the first read, or without the table.
  """
  @spec bus_digests(atom()) :: %{String.t() => [binary()]}
  def bus_digests(name \\ __MODULE__) do
    Map.new(fresh(name, :bus), fn {machine, sha} ->
      {machine, raw([sha | List.wrap(previous(name, machine)[:previous_bus_sha256])])}
    end)
  end

  @doc """
  The digests each registered Runtime is admitted with, `%{runtime_id => [raw sha256]}`:
  its credential and, while it is set, the one it replaced (Code's Git endpoint).
  """
  @spec runtime_digests(atom()) :: %{String.t() => [binary()]}
  def runtime_digests(name \\ __MODULE__) do
    Map.new(credentials(name), fn {runtime, %{token_sha256: sha}} ->
      {runtime, raw([sha | List.wrap(previous(name, runtime)[:previous_sha256])])}
    end)
  end

  @doc """
  The client a registered bearer token stands for (`Credentials.lookup/2`): by its current
  credential or, while it is set, the one that credential replaced.
  """
  @spec lookup(atom(), term()) :: {:ok, Credentials.client()} | :unauthenticated
  def lookup(name \\ __MODULE__, token) do
    case standing(name, token) do
      {:ok, client, _standing} -> {:ok, client}
      :unauthenticated -> :unauthenticated
    end
  end

  @doc """
  As `lookup/2`, with which of the machinery's credentials `token` is: `:current`, or
  `:previous` (replaced, not yet retired), which may settle what its Runtime holds but is
  granted no new work (`AtlasFlow.Dispatch`).
  """
  @spec standing(atom(), String.t()) ::
          {:ok, {String.t(), String.t()}, :current | :previous} | :unauthenticated
  def standing(name \\ __MODULE__, token) do
    credentials = credentials(name)

    case Credentials.lookup(credentials, token) do
      {:ok, client} ->
        {:ok, client, :current}

      :unauthenticated ->
        case name |> previous_credentials(credentials) |> Credentials.lookup(token) do
          {:ok, client} -> {:ok, client, :previous}
          other -> other
        end
    end
  end

  # The credentials the replaced ones still stand for.
  defp previous_credentials(name, credentials) do
    for {runtime, entry} <- credentials,
        %{previous_sha256: sha} <- [previous(name, runtime)],
        into: %{},
        do: {runtime, %{entry | token_sha256: sha}}
  end

  # The replaced digests of `runtime`'s machinery, as last read; `%{}` when none.
  defp previous(name, runtime), do: fresh(name, :previous)[runtime] || %{}

  defp raw(shas), do: Enum.map(shas, &Base.decode16!(&1, case: :lower))

  defp fresh(name, tag) do
    with [{:settings, clock, max_age}] <- :ets.lookup(name, :settings),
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
  The replaced credentials the machinery facts `facts` keep, by key: `%{previous_sha256,
  previous_bus_sha256}` (hex), each only when well formed; a fact with neither keeps none.
  """
  @spec previous_from_facts([map()]) :: %{String.t() => map()}
  def previous_from_facts(facts) when is_list(facts) do
    for %{"key" => key} = fact <- facts,
        is_binary(key) and key != "",
        previous = digests_of(fact["values"] || %{}),
        previous != %{},
        into: %{},
        do: {key, previous}
  end

  defp digests_of(values) do
    for {field, name} <- [{@previous, :previous_sha256}, {@previous_bus, :previous_bus_sha256}],
        sha = values[field],
        is_binary(sha) and Regex.match?(@sha_pattern, sha),
        into: %{},
        do: {name, sha}
  end

  defp fetch(read) do
    case read.(@kind, %{"linked" => %{}, "plain" => true}) do
      %{"facts" => facts} when is_list(facts) -> {:ok, facts}
      _ -> :unavailable
    end
  catch
    _, _ -> :unavailable
  end
end
