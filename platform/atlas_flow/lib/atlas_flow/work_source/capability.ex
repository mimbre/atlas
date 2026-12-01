defmodule AtlasFlow.WorkSource.Capability do
  @moduledoc """
  A lease's capability (IS-Atlas-116, PR #580 review): a secret of the lease's own, which
  proves the process presenting it holds the lease's offer, not just the Runtime's bearer
  token.

  A lease id, its result ref and its base are public: they are on the task fact, which every
  Runtime admitted to the Bus may read. So a process holding a Runtime's work source token
  (a stale one, say, during a credential overlap) could name a lease of that Runtime's,
  create its result ref, report it, or claim it in a poll's holdings. The capability closes
  that: Dispatch makes one at the grant (`new/0`, 32 random bytes) for a Runtime whose poll
  says it takes them (the `Lease-Capabilities` header), sends it only in that poll's
  answer (over TLS, to that process), and keeps only its sha256 (`digest/1`) on the task
  fact (`lease_proof`), so it survives a restart of the core and is never readable from
  Facts. That lease's report (`Lease-Capability` header), its Git result push (the same
  header, forwarded by Code to `AtlasFlow.Delivery.result_write/5`) and its renewal in a
  poll's holdings (`capability`) count only with it (`proves?/2`); a Runtime keeps it on
  its own disk, so after a restart it still presents it.

  A lease granted without one (an older Runtime, or a lease granted before this) has no
  `lease_proof`: it keeps the bearer token's rights alone, as before, and never proves
  anything (`proves?/2` is false for it): a new credential's poll never covers it for a
  handoff (`covers?/4`), so the replaced credential stays admitted while it is live.
  """

  @doc "A new capability: 32 random bytes, base64url."
  @spec new() :: String.t()
  def new, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  @doc "The digest kept on the task fact: the capability's sha256, lowercase hex."
  @spec digest(String.t()) :: String.t()
  def digest(token) when is_binary(token),
    do: Base.encode16(:crypto.hash(:sha256, token), case: :lower)

  @doc """
  Whether `token` is the capability of a lease whose digest is `digest`. False for a lease
  without one (nil), and for any `token` that is not text.
  """
  @spec proves?(String.t() | nil, term()) :: boolean()
  def proves?(digest, token) when is_binary(digest) and is_binary(token) do
    case Base.decode16(digest, case: :lower) do
      {:ok, raw} when byte_size(raw) == 32 ->
        :crypto.hash_equals(raw, :crypto.hash(:sha256, token))

      _ ->
        false
    end
  end

  def proves?(_digest, _token), do: false

  @doc """
  Whether a lease with `digest` (nil: granted without a capability) may be acted on with
  `token`: without a digest the bearer token alone holds it, as before; with one, only its
  capability.
  """
  @spec admits?(String.t() | nil, term()) :: boolean()
  def admits?(nil, _token), do: true
  def admits?(digest, token), do: proves?(digest, token)

  @doc """
  Whether a poll of `runtime_id` with `credential` holds every lease that only another
  credential could settle (the handoff to a new credential, IS-Atlas-116/148): every lease
  of `leases` (`%{lease_id => %{runtime, state, credential, proof}}`, Dispatch's) of that
  Runtime that is not expired and was not granted to `credential` has a capability and is in
  `proven`, the lease ids whose capability that poll presented. A lease without one is never
  covered.
  """
  @spec covers?(map(), String.t(), String.t() | nil, [String.t()]) :: boolean()
  def covers?(leases, runtime_id, credential, proven) do
    Enum.all?(leases, fn {id, l} ->
      l.runtime != runtime_id or l.state == :expired or l.credential == credential or
        (is_binary(l.proof) and id in proven)
    end)
  end
end
