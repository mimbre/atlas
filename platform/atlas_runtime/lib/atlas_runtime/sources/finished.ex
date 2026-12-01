defmodule AtlasRuntime.Sources.Finished do
  @moduledoc """
  The leases a puller is done with for good (`AtlasRuntime.Sources.Puller`): the source
  recorded their `ended`, or answered that they are lost. Kept in the Runtime home, one
  empty file per lease in `<home>/sources/<name>/finished/`, named by the sha256 of the
  lease id (a lease id is the source's), so a restarted puller does not take them over and
  report them again.

  The work records alone cannot tell: a settled record stays until retention prunes it
  (30 days), and without this mark every one of them was taken over at each restart and
  reported again, each report a connection of its own.

  A mark whose lease no record names any more is removed (`keep/3`).
  """

  alias AtlasRuntime.Sources.Credential

  @doc "Marks lease `lease_id` of source `name` finished, in the Runtime home `home`."
  @spec put(Path.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def put(home, name, lease_id) do
    with {:ok, dir} <- dir(home, name),
         :ok <- File.mkdir_p(dir) do
      File.write(file(dir, lease_id), "")
    end
  end

  @doc "The lease ids of `lease_ids` that are marked finished, read with one listing."
  @spec among(Path.t(), String.t(), [String.t()]) :: MapSet.t(String.t())
  def among(home, name, lease_ids) do
    with {:ok, dir} <- dir(home, name),
         {:ok, files} <- File.ls(dir) do
      marked = MapSet.new(files)
      for id <- lease_ids, MapSet.member?(marked, digest(id)), into: MapSet.new(), do: id
    else
      _ -> MapSet.new()
    end
  end

  @doc "Removes the mark of every lease of source `name` not in `lease_ids`."
  @spec keep(Path.t(), String.t(), [String.t()]) :: :ok
  def keep(home, name, lease_ids) do
    with {:ok, dir} <- dir(home, name),
         {:ok, files} <- File.ls(dir) do
      kept = MapSet.new(lease_ids, &digest/1)
      for f <- files, not MapSet.member?(kept, f), do: File.rm(Path.join(dir, f))
    end

    :ok
  end

  defp dir(home, name) do
    if Credential.valid_name?(name),
      do: {:ok, Path.join([home, "sources", name, "finished"])},
      else: {:error, :invalid_name}
  end

  defp file(dir, lease_id), do: Path.join(dir, digest(lease_id))

  defp digest(lease_id), do: Base.encode16(:crypto.hash(:sha256, lease_id), case: :lower)
end
