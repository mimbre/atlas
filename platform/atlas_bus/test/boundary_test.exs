defmodule AtlasBus.BoundaryTest do
  @moduledoc """
  The boundaries of the platform, checked on every test run (here, at the Bus, because
  every layer talks only to it):

  1. Layers talk only over the Bus: no layer depends on, calls or names another layer.
     Checked three ways: the umbrella dependencies in each layer's mix.exs, the remote
     calls in each layer's compiled code, and the module names in its source. The
     exceptions are a facade (`@boundary_facades`), callable from its adapter only in the
     same BEAM (ADR 0006), and Control's shared backend generator namespace.
  2. Nothing outside rela's description knows an entity: no source of the Bus, Facts,
     Control or a client (the TUI, the agents' command line) names one. Entities live in
     `products/software_factory/model/targets/rela/schema.yaml` only.
  3. The platform never depends on the model (`products/software_factory/model/contract`, app `:model`): no app's
     mix.exs names it, and no app's source names a `Model.` module.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../../..", __DIR__)

  @layers %{
    atlas_bus: "AtlasBus",
    atlas_facts: "AtlasFacts",
    atlas_flow: "AtlasFlow",
    atlas_runtime: "AtlasRuntime",
    atlas_control: "AtlasControl",
    atlas_gates: "AtlasGates",
    atlas_code: "AtlasCode"
  }
  # Learn reads the layers through their own read surfaces (a socket, records, the `atlas`
  # client), never over the Bus or by calling them: it depends on no app, names no layer
  # and knows no entity.
  @readers [{"platform/atlas_learn", "AtlasLearn"}]
  # A remote client's contract test against the real backend it calls (ADR 0006: remote
  # clients call a backend, not the Bus). The client app may depend on the backend's app for
  # its tests only, and only a contract test file listed here may name it; the client's own
  # code reaches it over HTTP (plan 2026-11-17 §3.4, F1.1). Flow's contract test went with the
  # S3 TCP listener (work acquisition M0); its test-only dependency goes in M5.
  @test_only_dependencies %{atlas_flow: ["atlas_runtime"]}
  @contract_tests %{}
  # A layer that calls another's boundary facade in the same BEAM (ADR 0006; Flow plan
  # 2026-11-17 §3.4; work acquisition M3 A1; Main's answers on #317, W1 and W2): Flow serves
  # Runtimes their bases from Code. Flow depends on Code, with `runtime: false` (depending on
  # it starts nothing), right after the Bus. It names only the facade `AtlasCode.Boundary` and
  # the facade's outcome structs (`AtlasCode.Boundary.Outcome` and the modules under it), only
  # in its adapter and the adapter's test, and only the adapter's module calls them. Nothing
  # else under the facade (`Implementation`, the input structs, …) is allowed. Test only: the
  # adapter's test may also start and stop the Code it runs against (`AtlasCode.start`,
  # `AtlasCode.stop`), because the dependency starts none. Every other `AtlasCode` module stays
  # forbidden to Flow.
  @boundary_facades %{
    atlas_flow: %{
      dependency: "atlas_code",
      facade: AtlasCode.Boundary,
      outcomes: AtlasCode.Boundary.Outcome,
      adapter: AtlasFlow.Code.Client.Boundary,
      files: %{
        "platform/atlas_flow/lib/atlas_flow/code/client/boundary.ex" => [],
        "platform/atlas_flow/test/code/client_boundary_test.exs" => [
          "AtlasCode.start",
          "AtlasCode.stop"
        ]
      }
    }
  }
  # Clients of Control: the TUI, and the command line agents drive Atlas with.
  @clients [{"platform/clients/tui", "AtlasTui"}, {"platform/clients/agent", "AtlasAgent"}]

  # Names of the entities rela describes today. Extend it when rela describes more.
  @entities ~r/\b(scenes?|use[ _-]?cases?|issues?|pull[ _-]?requests?|pr[ _-]?(reviews?|tests?)|persons?|people)\b/i

  # Control's backend generator is shared by clients, not a running layer dependency.
  @backend_namespace ~r/\bAtlasControl\.Backend\b(?:\.[A-Z][A-Za-z0-9_]*)*/

  # GitHub's own words in Runtime's coordinator handoff protocol, not rela's entities: the
  # fixed handoff kind `pull_request` declares a GitHub pull request URL for a worker's branch,
  # and a GitHub issues URL is refused as one (platform/atlas_runtime/host/README.md, "Explicit completion
  # and PR handoff"). Runtime keeps the record in its own home; it never becomes a fact.
  # Code uses GitHub's pull request names in its provider protocol and legacy records, and
  # GitHub's `issues` URL path in the closing references it defuses (IS-Atlas-136).
  @protocol_names %{
    "platform/atlas_code/lib/atlas_code.ex" => ["pull request"],
    "platform/atlas_code/lib/atlas_code/closing_keywords.ex" => ["issues"],
    "platform/atlas_code/test/closing_keywords_test.exs" => ["issues"],
    "platform/atlas_code/lib/atlas_code/service.ex" => ["pull request", "pull_request"],
    "platform/atlas_code/lib/atlas_code/migration.ex" => ["pull_request"],
    "platform/atlas_code/test/atlas_code_test.exs" => ["pull request", "pull_request"],
    "platform/atlas_code/test/github_slug_test.exs" => ["pull request", "pull requests"],
    "platform/atlas_runtime/lib/atlas_runtime/handoffs/handoff_records.ex" => ["pull_request"],
    "platform/atlas_runtime/test/handoff_records_test.exs" => ["pull_request", "issues"],
    "platform/atlas_runtime/test/handoff_service_test.exs" => ["pull_request"]
  }

  # Checks, as functions of source text, so they can be tested on purpose-made violations.

  @doc "Other layers' namespaces that `source` of layer `own` names."
  def foreign_names(source, own) do
    allowed = [own, "AtlasBus"]

    code =
      Regex.replace(@backend_namespace, code_only(source), "")

    for {_app, namespace} <- @layers,
        namespace not in allowed,
        Regex.match?(~r/\b#{namespace}\b/, code),
        do: namespace
  end

  @doc """
  Other layers' namespaces that `source` of layer `own` names, at `relative` (its path from
  the repository's root): `foreign_names/2`, less what `relative` may name through a facade
  of `@boundary_facades`: the facade, its outcomes and the file's extra names. A facade file
  that reaches past them through an alias (`Boundary.Implementation`, `alias …, as:`) names
  the facade's layer.
  """
  def foreign_names(source, own, relative) do
    code = code_only(source)

    allowed =
      for {_app, %{files: files} = facade} <- @boundary_facades,
          {^relative, extra} <- files,
          do: {facade, extra}

    stripped =
      Enum.reduce(allowed, code, fn {facade, extra}, code ->
        extra
        |> Enum.reduce(Regex.replace(facade_names(facade), code, ""), fn name, code ->
          Regex.replace(~r/\b#{Regex.escape(name)}\b/, code, "")
        end)
      end)

    escapes =
      for {%{facade: facade} = entry, _} <- allowed,
          Regex.match?(alias_escape(entry), code),
          do: namespace(facade)

    Enum.uniq(foreign_names(stripped, own) ++ escapes)
  end

  # The facade (`AtlasCode.Boundary`, its functions) and its outcomes (`…Outcome`, the
  # modules under it), whole names only: not `…BoundaryHelper`, `…Boundary.Implementation`
  # or `…Boundary.{…}`.
  defp facade_names(%{facade: facade, outcomes: outcomes}) do
    outcome = outcomes |> Module.split() |> List.last()
    ~r/\b#{Regex.escape(inspect(facade))}(?:\.#{outcome}(?:\.[A-Z]\w*)*)?(?!\w|\.[A-Z{])/
  end

  # The facade's alias reaching another module under it, or the facade aliased under
  # another name.
  defp alias_escape(%{facade: facade, outcomes: outcomes}) do
    last = facade |> Module.split() |> List.last()
    outcome = outcomes |> Module.split() |> List.last()
    full = Regex.escape(inspect(facade))

    ~r/(?<![\w.])#{last}\.(?!#{outcome}(?!\w))[A-Z{]|\balias\s+#{full}(?:\.#{outcome})?\s*,\s*as:/
  end

  @doc """
  Whether compiled `module` of layer `app` may call `called` of another layer: only its
  facade and its outcomes, from its adapter.
  """
  def facade_call?(app, module, called) do
    case @boundary_facades do
      %{^app => %{adapter: ^module, facade: facade, outcomes: outcomes}} ->
        called in [facade, outcomes] or
          String.starts_with?(Atom.to_string(called), "#{outcomes}.")

      _ ->
        false
    end
  end

  @doc "Whether a mix.exs `source` depends on the model app."
  def depends_on_model?(source), do: Regex.match?(~r/\{:model\b/, source)

  @doc "Umbrella dependencies declared in mix.exs, including dependency options."
  def umbrella_dependencies(source) do
    {_, deps} =
      source
      |> Code.string_to_quoted!()
      |> Macro.prewalk([], fn
        {app, opts} = node, deps when is_atom(app) and is_list(opts) ->
          {node, dependency(app, opts, deps)}

        {:{}, _, [app | args]} = node, deps when is_atom(app) ->
          {node, dependency(app, List.last(args), deps)}

        node, deps ->
          {node, deps}
      end)

    Enum.reverse(deps)
  end

  defp dependency(app, opts, deps) when is_list(opts) do
    if Keyword.keyword?(opts) and Keyword.get(opts, :in_umbrella) == true,
      do: [Atom.to_string(app) | deps],
      else: deps
  end

  defp dependency(_app, _opts, deps), do: deps

  @doc "Whether `source` names a module of the model (`Model.…`, not `AtlasFlow.Model`)."
  def names_model?(source), do: Regex.match?(~r/(?<![\w.])Model\.[A-Z{]/, code_only(source))

  @doc "Entity names in `source`."
  def entity_names(source),
    do: @entities |> Regex.scan(source) |> Enum.map(&hd/1) |> Enum.uniq()

  defp code_only(source),
    do:
      source
      |> String.split("\n")
      |> Enum.reject(&String.match?(&1, ~r/^\s*#/))
      |> Enum.join("\n")

  defp sources(dir) do
    Path.wildcard(Path.join([@root, dir, "{lib,test}", "**", "*.{ex,exs}"]))
    |> Enum.reject(&(&1 == __ENV__.file))
  end

  # Control's contract and its generator, which Control and the TUI compile.
  defp sources(dir, "AtlasControl"),
    do:
      sources(dir) ++
        Path.wildcard(
          Path.join([
            @root,
            "platform/atlas_control/backend/{contract,generator}",
            "{lib,test}",
            "**",
            "*.{ex,exs}"
          ])
        )

  # The Runtime's own contract projects (boundary, model and backend), which
  # only the Runtime compiles.
  defp sources(dir, "AtlasRuntime"),
    do:
      sources(dir) ++
        Path.wildcard(
          Path.join([
            @root,
            "platform/atlas_runtime/{boundary,model,backend}/contract",
            "{lib,test}",
            "**",
            "*.{ex,exs}"
          ])
        )

  # Code's own boundary contract, which only Code compiles.
  defp sources(dir, "AtlasCode"),
    do:
      sources(dir) ++
        Path.wildcard(
          Path.join([
            @root,
            "platform/atlas_code/boundary/contract",
            "{lib,test}",
            "**",
            "*.{ex,exs}"
          ])
        )

  defp sources(dir, _own), do: sources(dir)

  describe "the checks catch violations" do
    test "dependency options do not hide allowed or forbidden umbrella dependencies" do
      assert umbrella_dependencies(
               "defp deps, do: [{:atlas_bus, in_umbrella: true, runtime: false}]"
             ) ==
               ["atlas_bus"]

      assert umbrella_dependencies("""
             # {:comment, in_umbrella: true}
             defp deps do
               [{:atlas_bus, runtime: false, in_umbrella: true},
                {:atlas_facts, in_umbrella: true, optional: true},
                {:atlas_flow, "~> 0.1", in_umbrella: true, runtime: false},
                {:external, path: "elsewhere"}]
             end
             """) == ["atlas_bus", "atlas_facts", "atlas_flow"]
    end

    test "a layer that names another layer" do
      assert foreign_names("AtlasFacts.Server.handle(x)", "AtlasControl") == ["AtlasFacts"]

      assert foreign_names("GenServer.call(AtlasControl.Session, :x)", "AtlasFacts") == [
               "AtlasControl"
             ]

      assert foreign_names("AtlasBus.send(envelope, content)", "AtlasFacts") == []
      assert foreign_names("AtlasControl.Backend.Targets.Client", "AtlasTui") == []
      assert foreign_names("AtlasControl.Session", "AtlasTui") == ["AtlasControl"]
      assert foreign_names("AtlasControl.BackendWorker", "AtlasTui") == ["AtlasControl"]
      assert foreign_names("# Generated from AtlasControl.Spec", "AtlasTui") == []
    end

    test "a facade is named only by its adapter, and nothing else of its layer is" do
      adapter = "platform/atlas_flow/lib/atlas_flow/code/client/boundary.ex"
      adapter_test = "platform/atlas_flow/test/code/client_boundary_test.exs"
      other = "platform/atlas_flow/lib/atlas_flow/engine.ex"

      facade = """
      alias AtlasCode.Boundary
      alias AtlasCode.Boundary.Outcome
      AtlasCode.Boundary.get_blob(caller, input)
      %AtlasCode.Boundary.Outcome.Blob{} = blob
      Boundary.get_blob(caller, input)
      %Outcome.Blob{} = blob
      %Boundary.Outcome.Created{} = created
      """

      assert foreign_names(facade, "AtlasFlow", adapter) == []
      assert foreign_names(facade, "AtlasFlow", adapter_test) == []
      assert foreign_names(facade, "AtlasFlow", other) == ["AtlasCode"]

      for violation <- [
            "AtlasCode.Service.resolve_reference(settings, input)",
            "alias AtlasCode.{Boundary, Service}",
            "AtlasCode.Running.get_blob(caller, input)",
            "AtlasCode.BoundaryHelper.x()",
            "AtlasCode.settings()",
            "AtlasFacts.Server.handle(x)",
            # Under the facade, only the outcomes (W2).
            "@behaviour AtlasCode.Boundary.Implementation",
            "%AtlasCode.Boundary.ResolveReferenceInput{}",
            "AtlasCode.Boundary.Foo.x()",
            "alias AtlasCode.Boundary.{Implementation, Outcome}",
            "AtlasCode.Boundary.OutcomeHelper.x()",
            "alias AtlasCode.Boundary\n@behaviour Boundary.Implementation",
            "alias AtlasCode.Boundary, as: B\nB.Implementation.x()"
          ],
          file <- [adapter, adapter_test] do
        assert foreign_names(violation, "AtlasFlow", file) != [], "#{file}: #{violation}"
      end

      # Starting the Code it runs against: the adapter's test only.
      assert foreign_names("AtlasCode.start(home, register: true)", "AtlasFlow", adapter_test) ==
               []

      assert foreign_names("AtlasCode.start(home)", "AtlasFlow", adapter) == ["AtlasCode"]

      assert facade_call?(:atlas_flow, AtlasFlow.Code.Client.Boundary, AtlasCode.Boundary)
      refute facade_call?(:atlas_flow, AtlasFlow.Code.Client.Boundary, AtlasCode.Running)
      refute facade_call?(:atlas_flow, AtlasFlow.Code.Client.Boundary, AtlasCode.BoundaryHelper)

      assert facade_call?(:atlas_flow, AtlasFlow.Code.Client.Boundary, AtlasCode.Boundary.Outcome)

      assert facade_call?(
               :atlas_flow,
               AtlasFlow.Code.Client.Boundary,
               AtlasCode.Boundary.Outcome.Blob
             )

      for called <- [
            AtlasCode.Boundary.Implementation,
            AtlasCode.Boundary.ResolveReferenceInput,
            AtlasCode.Boundary.Foo,
            AtlasCode.Boundary.OutcomeHelper
          ],
          do: refute(facade_call?(:atlas_flow, AtlasFlow.Code.Client.Boundary, called))

      refute facade_call?(:atlas_flow, AtlasFlow.Engine, AtlasCode.Boundary)
      refute facade_call?(:atlas_facts, AtlasFlow.Code.Client.Boundary, AtlasCode.Boundary)
    end

    test "a source that names an entity" do
      assert entity_names(~s|defp title("scene"), do: "Scenes"|) == ["scene", "Scenes"]

      assert entity_names("Use case · use_cases · pull request · issues") == [
               "Use case",
               "use_cases",
               "pull request",
               "issues"
             ]

      assert entity_names("a kind of fact") == []
    end

    test "a platform app that depends on or names the model" do
      assert depends_on_model?(~s|deps: [{:model, path: "../../../model/contract"}]|)
      refute depends_on_model?(~s|deps: [{:rela_dsl, path: "../../../model/dsl"}]|)
      assert names_model?("Model.Gates.__gates__()")
      assert names_model?("alias Model.{Gates, Software}")
      refute names_model?("AtlasFlow.Model.subflows(:prod)")
      refute names_model?("# Model.Gates is the model's")
    end
  end

  describe "the platform keeps them" do
    test "each layer depends on the Bus only" do
      for {app, _} <- @layers do
        mix = File.read!(Path.join([@root, "platform", Atom.to_string(app), "mix.exs"]))
        deps = umbrella_dependencies(mix)
        test_only = Map.get(@test_only_dependencies, app, [])
        facades = for %{dependency: dep} <- [@boundary_facades[app]], do: dep

        expected =
          if app == :atlas_bus, do: [], else: ["atlas_bus" | facades] ++ test_only

        assert deps == expected,
               "#{app} depends on #{inspect(deps)}; layers may depend on the Bus only"

        for dep <- facades,
            do:
              assert(
                mix =~ ~r/\{:#{dep}, in_umbrella: true, runtime: false\}/,
                "#{app} may depend on #{dep}'s facade only with runtime: false"
              )

        for dep <- test_only,
            do:
              assert(
                mix =~ ~r/\{:#{dep}, in_umbrella: true, only: :test\}/,
                "#{app} may depend on #{dep} for its tests only"
              )
      end
    end

    test "no platform app depends on the model or names it" do
      mixes = Path.wildcard(Path.join([@root, "platform", "atlas_*", "mix.exs"]))
      assert length(mixes) >= length(Map.keys(@layers))

      for mix <- mixes do
        refute depends_on_model?(File.read!(mix)),
               "#{Path.relative_to(mix, @root)} depends on the model; it is wired by configuration"
      end

      for file <- Path.wildcard(Path.join([@root, "platform/atlas_*/{lib,test}/**/*.{ex,exs}"])),
          file != __ENV__.file do
        refute names_model?(File.read!(file)),
               "#{Path.relative_to(file, @root)} names a Model. module; the platform never does"
      end
    end

    test "a reader depends on no other app" do
      for {dir, _} <- @readers do
        mix = File.read!(Path.join([@root, dir, "mix.exs"]))
        deps = umbrella_dependencies(mix)
        assert deps == [], "#{dir} depends on #{inspect(deps)}; a reader depends on no app"
      end
    end

    test "no layer's compiled code calls another layer" do
      for {app, own} <- @layers do
        beams =
          Path.wildcard(
            Path.join([Mix.Project.build_path(), "lib", Atom.to_string(app), "ebin", "*.beam"])
          )

        assert beams != [], "#{app} is not compiled"

        for beam <- beams,
            {:ok, {module, [imports: imports]}} =
              :beam_lib.chunks(String.to_charlist(beam), [:imports]),
            {called, _f, _a} <- imports,
            namespace = namespace(called),
            namespace in Map.values(@layers),
            namespace not in [own, "AtlasBus"],
            not facade_call?(app, module, called) do
          flunk("#{inspect(module)} (#{app}) calls #{inspect(called)} directly; use the Bus")
        end
      end
    end

    test "no layer or client names another layer in its source" do
      dirs =
        Enum.map(@layers, fn {app, ns} -> {"platform/#{app}", ns} end) ++ @clients ++ @readers

      for {dir, own} <- dirs, file <- sources(dir, own) do
        relative = Path.relative_to(file, @root)

        names =
          foreign_names(File.read!(file), own, relative) --
            Map.get(@contract_tests, relative, [])

        assert names == [],
               "#{Path.relative_to(file, @root)} names #{inspect(names)}; layers talk only over the Bus"
      end

      for {relative, _} <- @contract_tests,
          do:
            assert(
              File.exists?(Path.join(@root, relative)),
              "#{relative} is gone; drop its exemption"
            )

      for {_app, %{files: files}} <- @boundary_facades,
          {relative, _} <- files,
          do:
            assert(
              File.exists?(Path.join(@root, relative)),
              "#{relative} is gone; drop its exemption"
            )
    end

    test "nothing on the BEAM side or in a client names an entity" do
      dirs =
        Enum.map(@layers, fn {app, ns} -> {"platform/#{app}", ns} end) ++ @clients ++ @readers

      files = Enum.flat_map(dirs, fn {dir, own} -> sources(dir, own) end)
      assert Path.join(@root, "platform/atlas_control/backend/contract/lib/blocks.ex") in files
      assert Path.join(@root, "platform/atlas_runtime/boundary/contract/lib/work.ex") in files
      assert Path.join(@root, "platform/atlas_runtime/model/contract/lib/work.ex") in files
      assert Path.join(@root, "platform/atlas_code/boundary/contract/lib/code.ex") in files
      assert length(files) > 20

      for file <- files do
        relative = Path.relative_to(file, @root)
        names = entity_names(File.read!(file)) -- Map.get(@protocol_names, relative, [])

        assert names == [],
               "#{relative} names #{inspect(names)}; entities belong in rela's description"
      end

      for {relative, _} <- @protocol_names,
          do:
            assert(Path.join(@root, relative) in files, "#{relative} is gone; drop its exemption")
    end
  end

  # The first part of an Elixir module name; nil for Erlang modules (:gen_server, …).
  defp namespace(module) do
    case Atom.to_string(module) do
      "Elixir." <> name -> name |> String.split(".") |> hd()
      _ -> nil
    end
  end
end
