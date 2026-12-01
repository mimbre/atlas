defmodule Mix.Tasks.Atlas.Gen do
  @shortdoc "Generate the file targets of the configured contract"
  @moduledoc """
      mix atlas.gen

  Run in a contract's project, which configures its contract and file targets:

      config :atlas_bff,
        contract: MyContract,
        targets: [json: "../targets/json", swift: {"../targets/swift", package: "MyKit"}],
        root: "../.."

  `contract` uses `AtlasControl.Backend.Schema`; `targets` maps each file target to its folder, or to
  `{folder, options}` for a target that takes options;
  `root` (optional, default the project's folder) is what the header's path to the
  contract file is relative to.
  The file targets are `json` (`AtlasControl.Backend.Targets.Json`), `fixtures`
  (`AtlasControl.Backend.Targets.Fixtures`, structural samples), and `swift`
  (`AtlasControl.Backend.Targets.Swift`, option `package:`). Compile-time targets
  (`AtlasControl.Backend.Targets.Server`, `AtlasControl.Backend.Targets.Client`) write no files.

  Every file starts with an `AtlasControl.Backend.Header`. A file without exactly that header is
  hand-written and never overwritten. A file with it, in a target's folder, that no
  target writes any more (a renamed or removed one) is left over: the task removes it.
  The files are build output: they are not kept in git.
  """
  use Mix.Task

  alias AtlasControl.Backend.Header
  alias AtlasControl.Backend.Targets.{Fixtures, Json, Swift}

  @requirements ["compile"]

  # Every file target has `files/2`: a contract's `__schema__/0` and the target's options
  # to `[{path, body}]`, paths relative to the target's folder.
  @targets %{
    json: Json,
    swift: Swift,
    fixtures: Fixtures
  }

  @impl true
  def run(args) do
    if args != [], do: Mix.raise("unexpected argument #{Enum.join(args, " ")}")

    schema = contract!().__schema__()

    source =
      Path.relative_to(schema.file, Path.expand(Application.get_env(:atlas_bff, :root, ".")))

    files =
      for {target, dir, target_opts} <- targets!(),
          {path, body} <- Map.fetch!(@targets, target).files(schema, target_opts),
          do: {Path.join(dir, path), Header.put(Path.extname(path), source, body)}

    stale = for {path, body} <- files, File.read(path) != {:ok, body}, do: path
    leftovers = leftovers(files)

    for path <- stale,
        File.exists?(path),
        not generated?(path),
        do: Mix.raise("#{path} has no generated header; it is not overwritten")

    for path <- leftovers do
      File.rm!(path)
      Mix.shell().info("removed #{path} (left over)")
    end

    for {path, body} <- files, path in stale do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, body)
      Mix.shell().info("wrote #{path}")
    end

    if stale == [] and leftovers == [], do: Mix.shell().info("generated files are up to date")
  end

  # Files with the header, in a target's folder, that no target writes now (once, also when
  # one target's folder is inside another's).
  defp leftovers(files) do
    written = Enum.map(files, &elem(&1, 0))

    for {_target, dir, _opts} <- targets!(),
        path <- Path.wildcard(Path.join(dir, "**/*")),
        File.regular?(path),
        path not in written,
        generated?(path),
        do: path,
        uniq: true
  end

  defp generated?(path), do: Header.generated?(Path.extname(path), File.read!(path))

  defp contract! do
    case Application.get_env(:atlas_bff, :contract) do
      nil -> Mix.raise("no contract: set `config :atlas_bff, contract: MyContract`")
      contract -> contract
    end
  end

  defp targets! do
    targets = Application.get_env(:atlas_bff, :targets, [])

    for {target, _dir} <- targets, not Map.has_key?(@targets, target) do
      Mix.raise(
        "unknown target #{inspect(target)}; known: #{inspect(@targets |> Map.keys() |> Enum.sort())}"
      )
    end

    for {target, spec} <- targets do
      case spec do
        {dir, opts} when is_binary(dir) and is_list(opts) ->
          {target, dir, opts}

        dir when is_binary(dir) ->
          {target, dir, []}

        other ->
          Mix.raise(
            "target #{inspect(target)}: expected a folder or {folder, options}, got #{inspect(other)}"
          )
      end
    end
  end
end
