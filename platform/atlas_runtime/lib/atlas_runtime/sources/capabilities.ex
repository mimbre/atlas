defmodule AtlasRuntime.Sources.Capabilities do
  @moduledoc """
  The lease capabilities a remote work source granted (`work_source` 0.7.0, IS-Atlas-116),
  kept where the source's credential is kept (`AtlasRuntime.Sources.Credential.place/1`): in
  the credential root (`<root>/sources/<name>/leases/`), which every worker profile denies,
  on a Mac whose credentials are there; in the Runtime home (`<home>/sources/<name>/leases/`)
  beside the token on a Mac without the mark; nowhere for a Runtime that may read no
  credential.

  A capability proves to the source that this Runtime received the lease's offer, not just
  that it holds the Runtime's bearer token: the puller presents it with the lease's
  renewals, reports and Git result push. It is kept on disk so a restarted Runtime still
  presents it (its handoff to a new credential counts only leases proven so).

  One file per lease, named by the sha256 of the lease id (a lease id is the source's), mode
  `0600` in a `0700` folder, written whole (a partial file renamed into place). A file that
  is no regular file, or not `0600`, is not read. Files of leases the puller no longer holds
  are removed (`keep/4`). Never logged.
  """

  alias AtlasRuntime.Sources.Credential

  @doc "Keeps `capability` of lease `lease_id` from source `name` for the Runtime in `home`."
  @spec put(Path.t(), String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def put(home, name, lease_id, capability) when is_binary(capability) do
    with {:ok, dir} <- dir(home, name),
         :ok <- File.mkdir_p(dir),
         :ok <- File.chmod(dir, 0o700) do
      partial = Path.join(dir, ".partial-#{System.unique_integer([:positive])}")

      with :ok <- File.write(partial, ""),
           :ok <- File.chmod(partial, 0o600),
           :ok <- File.write(partial, capability),
           :ok <- File.rename(partial, file(dir, lease_id)) do
        :ok
      else
        error ->
          File.rm(partial)
          error
      end
    end
  end

  @doc "The capability kept for lease `lease_id`, or nil."
  @spec get(Path.t(), String.t(), String.t()) :: String.t() | nil
  def get(home, name, lease_id) do
    with {:ok, dir} <- dir(home, name),
         path = file(dir, lease_id),
         {:ok, %File.Stat{type: :regular, mode: mode}} <- File.lstat(path),
         0o600 <- Bitwise.band(mode, 0o777),
         {:ok, capability} when capability != "" <- File.read(path) do
      capability
    else
      _ -> nil
    end
  end

  @doc "Removes the capability of every lease of source `name` not in `lease_ids`."
  @spec keep(Path.t(), String.t(), [String.t()]) :: :ok
  def keep(home, name, lease_ids) do
    with {:ok, dir} <- dir(home, name),
         {:ok, files} <- File.ls(dir) do
      kept = MapSet.new(lease_ids, &Path.basename(file(dir, &1)))
      for f <- files, not MapSet.member?(kept, f), do: File.rm(Path.join(dir, f))
    end

    :ok
  end

  defp dir(home, name) do
    if Credential.valid_name?(name) do
      case Credential.place(home) do
        :root -> {:ok, Path.join([Credential.root(), "sources", name, "leases"])}
        :home -> {:ok, Path.join([home, "sources", name, "leases"])}
        error -> error
      end
    else
      {:error, :invalid_name}
    end
  end

  defp file(dir, lease_id),
    do: Path.join(dir, Base.encode16(:crypto.hash(:sha256, lease_id), case: :lower))
end
