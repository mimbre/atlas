defmodule AtlasFacts.ServerTest do
  use ExUnit.Case, async: false

  alias AtlasBus.Envelope
  alias AtlasFacts.Boundary.Contract
  alias AtlasFacts.FakeRela
  alias AtlasFacts.TestModel
  alias AtlasFacts.Workshop.Description
  alias AtlasFacts.Workshops.Asked

  defmodule Stale do
    defdelegate rela_schema(), to: AtlasFacts.Workshop
    defdelegate check(kind, change, actor, lookup), to: AtlasFacts.Workshop
    defdelegate with_change(kind, change, lookup), to: AtlasFacts.Workshop
    defdelegate derived(kind, facts, lookup), to: AtlasFacts.Workshop
    defdelegate run_mapping(), to: AtlasFacts.Workshop
    defdelegate presentation(), to: AtlasFacts.Workshop
    defdelegate connector(kind), to: AtlasFacts.Workshop
    defdelegate turn(), to: AtlasFacts.Workshop
    defdelegate guidance(), to: AtlasFacts.Workshop
  end

  defmodule Missing do
    defdelegate rela_schema(), to: Stale
    defdelegate check(kind, change, actor, lookup), to: Stale
    defdelegate with_change(kind, change, lookup), to: Stale
    defdelegate derived(kind, facts, lookup), to: Stale
    defdelegate run_mapping(), to: Stale
    defdelegate presentation(), to: Stale
    defdelegate connector(kind), to: Stale
    defdelegate turn(), to: Stale
    defdelegate guidance(), to: Stale
  end

  defmodule :"Elixir.AtlasFacts.Boundary.Targets.AtlasFacts.ServerTest.Stale" do
    def collections do
      AtlasFacts.Workshop.rela_schema()["entities"]
      |> Map.new(fn {kind, spec} -> {kind, spec["plural"]} end)
      |> Map.put("widget", "old-widgets")
    end

    def collection(_kind), do: raise("stale resolver was used")
  end

  defmodule ReplayIdentity do
    use TestModel,
      description:
        Description.with(%{
          "entities" => %{
            "widget" => %{
              "create" => %{"replay_identity" => "proposal_id"},
              "properties" => %{"proposal_id" => %{"type" => "string"}}
            }
          }
        })

    def __rela__(:description) do
      %{
        extension: %{
          "entities" => %{"widget" => %{"create" => %{"replay_identity" => "proposal_id"}}}
        }
      }
    end
  end

  defmodule ConditionalTagged do
    use TestModel,
      description:
        Description.with(%{
          "entities" => %{
            "widget" => %{
              "create" => %{"replay_identity" => "proposal_id"},
              "properties" => %{"proposal_id" => %{"type" => "string"}}
            },
            "tag" => %{"plural" => "tags", "properties" => %{"title" => %{"type" => "string"}}}
          },
          "relations" => %{
            "tagged" => %{
              "from" => ["widget"],
              "to" => ["tag"],
              "max_outgoing" => 1,
              "component" => %{"key" => "T-{key}", "values" => %{"title" => "{key}"}}
            }
          }
        })

    def __rela__(:description) do
      %{
        extension: %{
          "entities" => %{"widget" => %{"create" => %{"replay_identity" => "proposal_id"}}}
        }
      }
    end
  end

  defmodule UniquePreflight do
    @behaviour AtlasFacts.Rela
    defdelegate description(pid), to: AtlasFacts.FakeRela
    defdelegate list(pid, plural), to: AtlasFacts.FakeRela
    defdelegate get(pid, plural, key), to: AtlasFacts.FakeRela
    defdelegate incoming(pid, plural, key, relation), to: AtlasFacts.FakeRela
    defdelegate create(pid, plural, key, values, links), to: AtlasFacts.FakeRela
    defdelegate change(pid, plural, key, values, version, links), to: AtlasFacts.FakeRela
    defdelegate delete(pid, plural, key, version), to: AtlasFacts.FakeRela

    def check_create(pid, plural, key, values, links) do
      identity = values["proposal_id"]

      if is_binary(identity) and
           Enum.any?(AtlasFacts.FakeRela.facts(pid), fn {_, {props, _}} ->
             props["proposal_id"] == identity
           end) do
        {:ok, ["proposal_id must be unique"]}
      else
        AtlasFacts.FakeRela.check_create(pid, plural, key, values, links)
      end
    end
  end

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:atlas_bus, :store, "state-#{System.unique_integer([:positive])}")
    rela = FakeRela.start()
    server = start_supervised!({AtlasFacts.Server, rela: {FakeRela, rela}, data_dir: dir})
    :ok = AtlasBus.attach("tester-#{System.unique_integer([:positive])}")
    %{rela: rela, dir: dir, server: server}
  end

  defp fact(op, key, values \\ %{}, opts \\ []) do
    envelope = Envelope.new("fact", Keyword.get(opts, :kind, "widget"), Keyword.take(opts, [:id]))
    content = %{"op" => op, "key" => key, "values" => values, "version" => opts[:version]}

    content =
      for name <- [:links, :cause, :by],
          opts[name] != nil,
          into: content,
          do: {Atom.to_string(name), opts[name]}

    send_and_wait(envelope, content)
  end

  # Facts again, on `model`, and a rela that serves its schema.
  defp restart(rela, dir, model, opts \\ []) do
    FakeRela.serve(rela, model)
    stop_supervised!(AtlasFacts.Server)

    start_supervised!(
      {AtlasFacts.Server, [rela: {FakeRela, rela}, data_dir: dir, model: model] ++ opts}
    )
  end

  defp read(kind, content \\ %{}) do
    {"answer", answer, _} = send_and_wait(Envelope.new("read", kind), content)
    answer
  end

  defp send_and_wait(envelope, content) do
    :ok = AtlasBus.send(envelope, content)
    id = envelope.id
    assert_receive {:atlas_bus, %Envelope{id: ^id} = reply, answer}, 1_000
    {reply.class, answer, reply.position}
  end

  test "the composed read boundary selects the model and serves a plain fact", %{server: server} do
    target = Contract.target(AtlasFacts.Workshop)
    assert target.collection("widget") == "widgets"
    assert target.collection("new_kind") == :not_described

    assert {"stored", _, _} = fact("create", "W-boundary", %{"title" => "Boundary"})
    assert :sys.get_state(server).boundary == target

    caller = self()
    tracer = spawn(fn -> receive do: (event -> send(caller, event)) end)
    :erlang.trace_pattern({target, :collection, 1}, true, [:local])
    :erlang.trace(caller, true, [:call, {:tracer, tracer}])

    answer =
      try do
        answer = read("widget", %{"key" => "W-boundary", "plain" => true})
        assert_receive {:trace, ^caller, :call, {^target, :collection, ["widget"]}}
        answer
      after
        :erlang.trace(caller, false, [:call])
        :erlang.trace_pattern({target, :collection, 1}, false, [:local])
      end

    assert %{
             "fact" => %{
               "key" => "W-boundary",
               "values" => %{"title" => "Boundary"},
               "links" => links,
               "version" => version
             },
             "position" => position
           } = answer

    assert is_map(links)
    assert version != nil
    assert is_integer(position)
    assert %{"fact" => nil} = read("widget", %{"key" => "W-missing", "plain" => true})
    assert %{"error" => _} = read("unknown", %{"key" => "x", "plain" => true})
  end

  test "a missing or stale target keeps the existing read path", %{rela: rela, dir: dir} do
    for {model, key} <- [{Missing, "W-missing-target"}, {Stale, "W-stale-target"}] do
      server = restart(rela, dir, model)
      assert :sys.get_state(server).boundary == nil
      assert {"stored", _, _} = fact("create", key, %{"title" => "Still readable"})

      assert %{"fact" => %{"values" => %{"title" => "Still readable"}}} =
               read("widget", %{"key" => key, "plain" => true})

      assert %{"error" => _} = read("unknown", %{"key" => "x", "plain" => true})
    end
  end

  test "a fact is stored once and answered with stored and a position", %{rela: rela} do
    assert {"stored", %{"op" => "create", "key" => "W-1"}, 1} =
             fact("create", "W-1", %{"title" => "One", "shade" => "dark"})

    assert {"stored", _, 2} = fact("create", "W-2", %{"title" => "Two"})
    assert %{"W-1" => {%{"title" => "One", "shade" => "dark"}, _}} = FakeRela.facts(rela)
  end

  test "identity-protected creates distinguish recorded replay, ambiguous equality and collision",
       %{
         rela: rela,
         dir: dir
       } do
    restart(rela, dir, ReplayIdentity)
    request = Envelope.new("fact", "widget")
    content = %{"op" => "create", "key" => "W-1", "values" => %{"title" => "Legacy"}}

    assert {"stored", _, _} = stored = send_and_wait(request, content)
    assert send_and_wait(request, content) == stored
    restart(rela, dir, ReplayIdentity)
    assert send_and_wait(request, content) == stored

    assert {"refused", %{"code" => "identity_unproven"}, nil} =
             send_and_wait(Envelope.new("fact", "widget"), content)

    assert {"refused", %{"code" => "identity_unproven"}, nil} =
             send_and_wait(
               Envelope.new("fact", "widget"),
               put_in(content, ["values", "title"], "Other")
             )

    assert {%{"title" => "Legacy"}, _} = FakeRela.facts(rela)["W-1"]
  end

  test "a create committed before its ledger answer needs a matching identity to replay", %{
    rela: rela,
    dir: dir
  } do
    FakeRela.serve(rela, ReplayIdentity)
    assert {:ok, []} = FakeRela.create(rela, "widgets", "W-1", %{"title" => "Legacy"}, %{})

    assert {:ok, []} =
             FakeRela.create(
               rela,
               "widgets",
               "W-2",
               %{"title" => "New", "proposal_id" => "P-1"},
               %{}
             )

    restart(rela, dir, ReplayIdentity)

    assert {"refused", %{"code" => "identity_unproven"}, nil} =
             fact("create", "W-1", %{"title" => "Legacy"})

    assert {"stored", _, _} = fact("create", "W-2", %{"title" => "New", "proposal_id" => "P-1"})

    assert {"refused", %{"code" => "exists"}, nil} =
             fact("create", "W-2", %{"title" => "New", "proposal_id" => "P-2"})
  end

  test "a committed create replay recognizes its identity after its values and parent change", %{
    rela: rela,
    dir: dir
  } do
    FakeRela.serve(rela, ReplayIdentity)
    assert {:ok, []} = FakeRela.create(rela, "makers", "M-1", %{"title" => "One"}, %{})
    assert {:ok, []} = FakeRela.create(rela, "makers", "M-2", %{"title" => "Two"}, %{})

    assert {:ok, []} =
             FakeRela.create(
               rela,
               "widgets",
               "W-1",
               %{"title" => "Original", "proposal_id" => "P-1"},
               %{"made_by" => {"maker", ["M-1"]}}
             )

    assert {:ok, []} =
             FakeRela.change(rela, "widgets", "W-1", %{"title" => "Edited"}, nil, %{
               "made_by" => {"maker", ["M-2"]}
             })

    stop_supervised!(AtlasFacts.Server)

    start_supervised!(
      {AtlasFacts.Server, rela: {UniquePreflight, rela}, data_dir: dir, model: ReplayIdentity}
    )

    original = %{
      "op" => "create",
      "key" => "W-1",
      "values" => %{"title" => "Original", "proposal_id" => "P-1"},
      "links" => %{"made_by" => ["M-1"]}
    }

    assert {:ok, [_]} =
             UniquePreflight.check_create(rela, "widgets", "W-1", original["values"], %{})

    assert {"stored", _, _} = send_and_wait(Envelope.new("fact", "widget"), original)

    assert {"refused", %{"code" => "exists"}, nil} =
             send_and_wait(
               Envelope.new("fact", "widget"),
               put_in(original, ["values", "proposal_id"], "P-2")
             )

    assert {"refused", %{"reasons" => ["proposal_id must be unique"]}, nil} =
             send_and_wait(Envelope.new("fact", "widget"), Map.put(original, "key", "W-2"))

    assert {:ok, fact} = FakeRela.get(rela, "widgets", "W-1")
    assert fact.properties["title"] == "Edited"
    assert fact.links["made_by"] == ["M-2"]
  end

  test "model-derived complete offer history is stored with the edit and refuses rewriting", %{
    rela: rela,
    dir: dir
  } do
    model = AtlasFacts.Workshops.Options
    restart(rela, dir, model)

    first = %{
      "id" => "first",
      "text" => "First",
      "details" => "Use the first",
      "effect" => "adopt",
      "rule" => "Use the first",
      "consequences" => "The first holds"
    }

    second = %{
      first
      | "id" => "second",
        "text" => "Second",
        "effect" => "adopt",
        "rule" => "Use the second",
        "consequences" => "The second holds"
    }

    original =
      JSON.encode!(%{
        "question" => "Which example?",
        "options" => [first, second],
        "recommended" => "first",
        "rationale" => "The first example is simpler"
      })

    assert {"stored", _, _} =
             fact("create", "W-choice", %{
               "title" => "Example",
               "decision" => "Original",
               "status" => "proposed",
               "options" => original
             })

    edited = String.replace(original, "First", "Renamed")
    assert {"stored", _, _} = fact("change", "W-choice", %{"options" => edited})
    assert %{"fact" => %{"values" => values}} = read("widget", %{"key" => "W-choice"})
    assert [entry] = JSON.decode!(values["option_history"])
    assert entry["definition"] == original
    assert entry["values"]["decision"] == "Original"
    assert {"refused", _, _} = fact("change", "W-choice", %{"option_history" => "[]"})
    %{"fact" => offered} = read("widget", %{"key" => "W-choice"})

    rule = %{
      "definition" => "options",
      "selected" => "selected_option",
      "snapshot" => "selected_definition",
      "revision" => "selected_revision",
      "history" => "option_history",
      "answered_at" => "decided_at",
      "answered_by" => "decided_by",
      "status" => %{
        "field" => "status",
        "open" => "proposed",
        "adopt" => "accepted",
        "superseded" => "superseded",
        "replaceable" => ["accepted", "superseded"]
      },
      "adopt" => %{"rule" => "decision", "consequences" => "consequences"},
      "content" =>
        ~w(title decision consequences category scope reversibility force enforced_by context no_work),
      "content_links" => ~w(supersedes follows_from delegated_by)
    }

    chosen = JSON.decode!(edited)["options"] |> hd()

    selection =
      RelaDSL.DecisionOptions.values(rule, edited, chosen, offered)
      |> Map.put("decided_at", "2026-11-16T12:00:00Z")

    assert {"stored", _, _} = fact("change", "W-choice", selection)
    restart(rela, dir, model)
    assert %{"fact" => %{"values" => reloaded}} = read("widget", %{"key" => "W-choice"})
    assert [^entry, selected_offer] = JSON.decode!(reloaded["option_history"])
    assert selected_offer["revision"] == reloaded["selected_revision"]
    assert selected_offer["definition"] == edited
    assert reloaded["selected_option"] == "first"
    assert reloaded["selected_definition"] == edited
    assert reloaded["options"] == edited
  end

  test "a resent id is stored once and gets the same answer again", %{rela: rela} do
    first = fact("create", "W-1", %{"title" => "One"}, id: "fixed-id")
    FakeRela.poke(rela, "W-1", %{"title" => "Changed by someone else"})
    assert ^first = fact("create", "W-1", %{"title" => "One"}, id: "fixed-id")
    assert {"stored", _, 1} = first
    assert {"stored", _, 2} = fact("change", "W-1", %{"title" => "Again"})
  end

  test "the answers survive a restart of Facts", %{rela: rela, dir: dir} do
    first = fact("create", "W-1", %{"title" => "One"}, id: "fixed-id")
    stop_supervised!(AtlasFacts.Server)
    start_supervised!({AtlasFacts.Server, rela: {FakeRela, rela}, data_dir: dir})
    assert ^first = fact("create", "W-1", %{"title" => "One"}, id: "fixed-id")
    assert {"stored", _, 2} = fact("create", "W-2", %{"title" => "Two"})
  end

  test "a create that rela already has, after a lost answer, counts as stored", %{rela: rela} do
    {:ok, _} = FakeRela.create(rela, "widgets", "W-1", %{"title" => "One"}, %{})
    assert {"stored", _, 1} = fact("create", "W-1", %{"title" => "One"})

    assert {"refused", %{"reasons" => ["W-1 already exists"], "code" => "exists"}, nil} =
             fact("create", "W-1", %{"title" => "Other"})
  end

  test "values that do not fit the description are refused before rela sees them", %{rela: rela} do
    assert {"refused", %{"reasons" => reasons}, nil} =
             fact("create", "W-1", %{"shade" => "purple", "done" => "yes", "size" => 3})

    assert "shade must be one of light, dark" in reasons
    assert "done must be true or false" in reasons
    assert "size is not described" in reasons
    assert "title is required" in reasons

    assert {"refused", %{"reasons" => ["id must start with W-", "title is required"]}, nil} =
             fact("create", "X-1", %{})

    assert FakeRela.facts(rela) == %{}
  end

  test "an unknown kind is refused", _ do
    assert {"refused", %{"reasons" => ["rela does not describe \"gadget\""]}, nil} =
             fact("create", "G-1", %{"title" => "x"}, kind: "gadget")
  end

  test "a change on an old version is refused, unless it is already applied", %{rela: rela} do
    fact("create", "W-1", %{"title" => "One"})
    %{"fact" => %{"version" => version}} = read("widget", %{"key" => "W-1"})
    assert {"stored", _, _} = fact("change", "W-1", %{"title" => "Two"}, version: version)
    assert {"stored", _, _} = fact("change", "W-1", %{"title" => "Two"}, version: version)

    assert {"refused", %{"reasons" => ["W-1 changed meanwhile; open it again"]}, nil} =
             fact("change", "W-1", %{"title" => "Three"}, version: version)

    assert {%{"title" => "Two"}, _} = FakeRela.facts(rela)["W-1"]
  end

  test "strict changes replay only the same request and refuse an identical independent write", %{
    rela: rela
  } do
    assert {"stored", _, _} = fact("create", "W-1", %{"title" => "One"})
    %{"fact" => %{"version" => version}} = read("widget", %{"key" => "W-1"})
    request = Envelope.new("fact", "widget")

    content = %{
      "op" => "change",
      "key" => "W-1",
      "values" => %{"title" => "One\nSuggested: A"},
      "version" => version,
      "strict_version" => true
    }

    assert {"stored", _, _} = first = send_and_wait(request, content)
    after_first = FakeRela.facts(rela)["W-1"]
    assert send_and_wait(request, content) == first
    assert FakeRela.facts(rela)["W-1"] == after_first

    assert {"refused", %{"reasons" => ["W-1 changed meanwhile; open it again"]}, nil} =
             send_and_wait(Envelope.new("fact", "widget"), content)

    assert FakeRela.facts(rela)["W-1"] == after_first
  end

  test "a strict change requires a version and refuses even an unrelated intervening write", %{
    rela: rela
  } do
    assert {"stored", _, _} =
             fact("create", "W-1", %{"title" => "One", "shade" => "light"})

    %{"fact" => %{"version" => version}} = read("widget", %{"key" => "W-1"})

    content = %{
      "op" => "change",
      "key" => "W-1",
      "values" => %{"title" => "One\nSuggested: A"},
      "was" => %{"title" => "One"},
      "version" => version,
      "strict_version" => true
    }

    assert {"refused", %{"reasons" => [_ | _]}, nil} =
             send_and_wait(Envelope.new("fact", "widget"), Map.delete(content, "version"))

    assert {"stored", _, _} = fact("change", "W-1", %{"shade" => "dark"})
    before = FakeRela.facts(rela)["W-1"]

    assert {"refused", %{"reasons" => ["W-1 changed meanwhile; open it again"]}, nil} =
             send_and_wait(Envelope.new("fact", "widget"), content)

    assert FakeRela.facts(rela)["W-1"] == before
  end

  # IS-Atlas-84: rela lists no versions, so a fact Facts loaded at start had none, and an
  # edit based on a read of it was stored over whatever was written since.
  test "a stale edit of a fact loaded at start is refused", %{rela: rela, server: server} do
    {:ok, _} = FakeRela.create(rela, "widgets", "W-1", %{"title" => "One"}, %{})
    :ok = AtlasFacts.Server.reload(server)
    assert [%{"key" => "W-1", "version" => nil}] = read("widget")["facts"]

    # Two readers open it; the first read finds no version and reads it from rela, once.
    %{"fact" => %{"version" => version}} = read("widget", %{"key" => "W-1"})
    assert version != nil
    assert %{"fact" => %{"version" => ^version}} = read("widget", %{"key" => "W-1"})

    assert {"stored", _, _} = fact("change", "W-1", %{"title" => "Two"}, version: version)

    assert {"refused", %{"reasons" => ["W-1 changed meanwhile; open it again"]}, nil} =
             fact("change", "W-1", %{"title" => "Three"}, version: version)

    assert {%{"title" => "Two"}, _} = FakeRela.facts(rela)["W-1"]
  end

  test "a fact changed past Facts keeps no version until Facts hears of the change",
       %{rela: rela, server: server} do
    {:ok, _} = FakeRela.create(rela, "widgets", "W-1", %{"title" => "One"}, %{})
    :ok = AtlasFacts.Server.reload(server)
    FakeRela.poke(rela, "W-1", %{"title" => "Changed past Facts"})

    # Not rela's fact as held here: its version is not taken for the copy.
    assert %{"fact" => %{"version" => nil, "values" => %{"title" => "One"}}} =
             read("widget", %{"key" => "W-1"})
  end

  test "an old version is no conflict when only other fields changed meanwhile (was)",
       %{rela: rela} do
    fact("create", "W-1", %{"title" => "One", "shade" => "light"})
    %{"fact" => %{"version" => version}} = read("widget", %{"key" => "W-1"})
    read_with = %{"title" => "One", "shade" => "light"}

    # Someone else (Flow, a connector) changes another field meanwhile.
    FakeRela.poke(rela, "W-1", %{"done" => true})

    assert {"stored", _, _} =
             send_and_wait(Envelope.new("fact", "widget"), %{
               "op" => "change",
               "key" => "W-1",
               "values" => %{"title" => "Uno", "shade" => "light"},
               "version" => version,
               "was" => read_with
             })

    # The user's change and the other writer's both stay.
    assert {%{"title" => "Uno", "shade" => "light", "done" => true}, _} =
             FakeRela.facts(rela)["W-1"]
  end

  test "an old version is refused when a field it sets changed meanwhile, or without was",
       %{rela: rela} do
    fact("create", "W-1", %{"title" => "One", "shade" => "light"})
    %{"fact" => %{"version" => version}} = read("widget", %{"key" => "W-1"})
    FakeRela.poke(rela, "W-1", %{"shade" => "dark"})

    change = fn content ->
      send_and_wait(
        Envelope.new("fact", "widget"),
        Map.merge(%{"op" => "change", "key" => "W-1", "version" => version}, content)
      )
    end

    assert {"refused", %{"reasons" => ["W-1 changed meanwhile; open it again"]}, _} =
             change.(%{
               "values" => %{"title" => "Uno", "shade" => "light"},
               "was" => %{"title" => "One", "shade" => "light"}
             })

    # Without was, any change meanwhile is a conflict, as before.
    FakeRela.poke(rela, "W-1", %{"done" => true})

    assert {"refused", _, _} = change.(%{"values" => %{"title" => "Uno"}})
    assert {%{"title" => "One", "shade" => "dark"}, _} = FakeRela.facts(rela)["W-1"]
  end

  test "an old version is refused when a field its was names changed meanwhile, set or not",
       %{rela: rela} do
    fact("create", "W-1", %{"title" => "One", "shade" => "light"})
    %{"fact" => %{"version" => version}} = read("widget", %{"key" => "W-1"})

    # The change sets the title only, made over the shade it read (a guard).
    change = %{
      "op" => "change",
      "key" => "W-1",
      "values" => %{"title" => "Uno"},
      "version" => version,
      "was" => %{"title" => "One", "shade" => "light"}
    }

    FakeRela.poke(rela, "W-1", %{"shade" => "dark"})

    assert {"refused", %{"reasons" => ["W-1 changed meanwhile; open it again"]}, _} =
             send_and_wait(Envelope.new("fact", "widget"), change)

    assert {%{"title" => "One", "shade" => "dark"}, _} = FakeRela.facts(rela)["W-1"]

    # Another field changing meanwhile is still no conflict.
    FakeRela.poke(rela, "W-1", %{"shade" => "light", "done" => true})

    assert {"stored", _, _} = send_and_wait(Envelope.new("fact", "widget"), change)

    assert {%{"title" => "Uno", "shade" => "light", "done" => true}, _} =
             FakeRela.facts(rela)["W-1"]
  end

  test "an empty optional value clears it; a required one cannot be cleared", %{rela: rela} do
    fact("create", "W-1", %{"title" => "One", "shade" => "dark"})
    assert {"stored", _, _} = fact("change", "W-1", %{"shade" => ""})
    assert {%{"title" => "One"}, _} = FakeRela.facts(rela)["W-1"]

    assert {"refused", %{"reasons" => ["title is required"]}, nil} =
             fact("change", "W-1", %{"title" => ""})
  end

  test "a delete on an old version is refused", %{rela: rela} do
    fact("create", "W-1", %{"title" => "One"})
    %{"fact" => %{"version" => version}} = read("widget", %{"key" => "W-1"})
    FakeRela.poke(rela, "W-1", %{"title" => "Changed by someone else"})

    assert {"refused", %{"reasons" => ["W-1 changed meanwhile; open it again"]}, nil} =
             fact("delete", "W-1", %{}, version: version)
  end

  test "a deleted id is reserved for a while, and Facts says so", _ do
    fact("create", "W-1", %{"title" => "One"})
    assert {"stored", %{"op" => "delete"}, _} = fact("delete", "W-1")
    assert {"stored", _, _} = fact("delete", "W-1")

    assert {"refused", %{"reasons" => [reason], "code" => "reserved"}, nil} =
             fact("create", "W-1", %{"title" => "One"})

    assert reason =~ "deleted a moment ago"
  end

  test "when rela is down, Facts still answers, and the id can be stored later", %{rela: rela} do
    FakeRela.down(rela)

    assert {"refused", %{"reasons" => ["rela is not reachable"], "code" => "not_ready"}, nil} =
             fact("create", "W-1", %{"title" => "One"}, id: "later")

    FakeRela.up(rela)
    assert {"stored", _, 1} = fact("create", "W-1", %{"title" => "One"}, id: "later")
  end

  test "reads: the description, all facts of a kind, one fact with what points at it", _ do
    fact("create", "W-1", %{"title" => "One"})
    fact("create", "W-2", %{"title" => "Two"})
    fact("create", "P-1", %{"title" => "Part"}, kind: "part", links: %{"of_widget" => ["W-1"]})

    assert %{"description" => %{"entities" => %{"widget" => _}}, "position" => 3} =
             read("_description")

    assert %{"facts" => [%{"key" => "W-1"}, %{"key" => "W-2"}]} = read("widget")

    assert %{
             "fact" => %{"key" => "W-1", "values" => %{"title" => "One"}, "version" => "v0"},
             "incoming" => %{"of_widget" => ["P-1"]}
           } = read("widget", %{"key" => "W-1"})

    assert %{"fact" => nil} = read("widget", %{"key" => "W-9"})
    assert %{"error" => "rela does not describe \"gadget\""} = read("gadget")
  end

  test "a plain read answers the fact and its links only", %{rela: rela} do
    fact("create", "W-1", %{"title" => "One"})
    FakeRela.link(rela, "P-1", "W-1")

    assert %{"fact" => %{"key" => "W-1", "values" => %{"title" => "One"}} = plain} =
             answer = read("widget", %{"key" => "W-1", "plain" => true})

    refute Map.has_key?(answer, "incoming")
    refute Map.has_key?(plain, "progress")
    assert %{"fact" => nil} = read("widget", %{"key" => "W-9", "plain" => true})
  end

  test "the description Facts answers is rela's schema, none of the model's additions", %{
    rela: rela,
    dir: dir
  } do
    restart(rela, dir, Asked)

    %{"description" => description} = read("_description")
    assert description == Asked.rela_schema()
    refute Map.has_key?(description["entities"]["widget"], "create")
    assert description["entities"]["widget"]["plural"] == "widgets"
    refute Map.has_key?(description, "_about")
  end

  @tag :capture_log
  test "Facts does not start on a rela that serves another schema, and says why", %{
    rela: rela,
    dir: dir
  } do
    stop_supervised!(AtlasFacts.Server)
    FakeRela.serve(rela, AtlasFacts.Workshops.Tagged)

    assert {:error, {{:schema_mismatch, reason}, _}} =
             start_supervised(
               {AtlasFacts.Server,
                rela: {FakeRela, rela}, data_dir: dir, model: AtlasFacts.Workshop}
             )

    assert reason =~ "rela serves another schema than this build's model AtlasFacts.Workshop"
    assert reason =~ "entities.tag is served, but not built"
    assert reason =~ "Deploy rela and the core from the same build"
  end

  @tag :capture_log
  test "a rela not reachable at boot is read, and checked, on the first request", %{
    rela: rela,
    dir: dir
  } do
    stop_supervised!(AtlasFacts.Server)
    FakeRela.down(rela)
    start_supervised!({AtlasFacts.Server, rela: {FakeRela, rela}, data_dir: dir})
    assert %{"error" => "rela is not reachable", "error_kind" => "unreachable"} = read("widget")

    # rela comes back with another build's schema: no write goes by it.
    FakeRela.serve(rela, AtlasFacts.Workshops.Tagged)
    FakeRela.up(rela)

    assert {"refused", %{"reasons" => [reason]}, nil} = fact("create", "W-1", %{"title" => "x"})
    assert reason =~ "rela serves another schema"
    assert %{"error" => ^reason, "error_kind" => "answered"} = read("widget")
    assert FakeRela.facts(rela) == %{}

    # Its own build again: Facts goes on.
    FakeRela.serve(rela, AtlasFacts.Workshop)
    assert {"stored", _, _} = fact("create", "W-1", %{"title" => "x"})
  end

  @tag :capture_log
  test "a write before Facts has read its facts is refused as not ready, unrecorded", %{
    rela: rela,
    dir: dir
  } do
    stop_supervised!(AtlasFacts.Server)
    FakeRela.down(rela)
    start_supervised!({AtlasFacts.Server, rela: {FakeRela, rela}, data_dir: dir})

    assert {"refused", %{"code" => "not_ready", "reasons" => [reason]}, nil} =
             fact("create", "W-1", %{"title" => "One"}, id: "early")

    assert reason =~ "not ready"

    # Ready now: the same id is stored, as it was never answered.
    FakeRela.up(rela)

    assert {"stored", %{"key" => "W-1"}, _} =
             fact("create", "W-1", %{"title" => "One"}, id: "early")
  end

  # A widget has a tag, made and deleted with it (a made-up component, as the Assignment).
  test "a fact's components are made in the same write, and deleted with it", %{
    rela: rela,
    dir: dir
  } do
    restart(rela, dir, AtlasFacts.Workshops.Tagged)

    assert {"stored", _, _} = fact("create", "W-1", %{"title" => "One"}, cause: "made")
    assert {%{"title" => "W-1"}, _} = FakeRela.facts(rela)["T-W-1"]
    assert %{"fact" => %{"links" => %{"tagged" => ["T-W-1"]}}} = read("widget", %{"key" => "W-1"})

    # Sent again after a lost answer: stored, once.
    assert {"stored", _, _} = fact("create", "W-1", %{"title" => "One"})
    assert map_size(FakeRela.facts(rela)) == 2

    # A fact that is refused leaves no component behind.
    assert {"refused", _, _} = fact("create", "W-2", %{"title" => "Two", "shade" => "red"})
    refute Map.has_key?(FakeRela.facts(rela), "T-W-2")

    # Never alone while its fact exists; with it, always.
    assert {"refused", %{"reasons" => ["T-W-1 goes with W-1; delete that instead"]}, _} =
             fact("delete", "T-W-1", %{}, kind: "tag")

    assert {"stored", _, _} = fact("delete", "W-1")
    assert FakeRela.facts(rela) == %{}
  end

  test "conditional deletion checks stable identity and original parent before deleting components",
       %{
         rela: rela,
         dir: dir
       } do
    assert {:ok, []} = FakeRela.create(rela, "makers", "M-1", %{"title" => "One"}, %{})
    assert {:ok, []} = FakeRela.create(rela, "makers", "M-2", %{"title" => "Two"}, %{})
    restart(rela, dir, ConditionalTagged)

    assert {"stored", _, _} =
             fact("create", "W-1", %{"title" => "Original", "proposal_id" => "P-1"},
               links: %{"made_by" => ["M-1"]}
             )

    condition = %{"values" => %{"proposal_id" => "P-1"}, "links" => %{"made_by" => ["M-1"]}}
    delete = %{"op" => "delete", "key" => "W-1", "delete_if" => condition}

    assert {"stored", _, _} =
             send_and_wait(
               Envelope.new("fact", "widget"),
               put_in(delete, ["delete_if", "values", "proposal_id"], "P-2")
             )

    assert {"stored", _, _} =
             send_and_wait(
               Envelope.new("fact", "widget"),
               put_in(delete, ["delete_if", "links", "made_by"], ["M-2"])
             )

    assert Map.has_key?(FakeRela.facts(rela), "W-1")
    assert Map.has_key?(FakeRela.facts(rela), "T-W-1")

    assert {:ok, []} =
             FakeRela.change(rela, "widgets", "W-1", %{}, nil, %{"made_by" => {"maker", ["M-2"]}})

    assert {"stored", _, _} = send_and_wait(Envelope.new("fact", "widget"), delete)
    assert Map.has_key?(FakeRela.facts(rela), "W-1")
    assert Map.has_key?(FakeRela.facts(rela), "T-W-1")

    assert {:ok, []} =
             FakeRela.change(rela, "widgets", "W-1", %{}, nil, %{"made_by" => {"maker", ["M-1"]}})

    assert {:ok, []} = FakeRela.change(rela, "widgets", "W-1", %{"title" => "Edited"}, nil, %{})
    assert {"stored", _, _} = send_and_wait(Envelope.new("fact", "widget"), delete)
    refute Map.has_key?(FakeRela.facts(rela), "W-1")
    refute Map.has_key?(FakeRela.facts(rela), "T-W-1")
    assert {"stored", _, _} = send_and_wait(Envelope.new("fact", "widget"), delete)
  end

  test "a kind rela does not describe says so; never 'not reachable'", _ do
    assert %{"error" => "rela does not describe \"ghost\"", "error_kind" => "answered"} =
             read("ghost")

    assert {"refused", %{"reasons" => ["rela does not describe \"ghost\""]}, nil} =
             fact("create", "G-1", %{"title" => "x"}, kind: "ghost")
  end

  test "reads carry how far a fact is, from the facts under it, as the description's rule says",
       %{rela: rela, dir: dir} do
    server = restart(rela, dir, AtlasFacts.Workshops.Phased)

    fact("create", "W-1", %{"title" => "One"})
    fact("create", "W-2", %{"title" => "Two", "shade" => "dark"})

    for {key, phase} <- [{"P-1", "fine"}, {"P-2", "rough"}, {"P-3", "fine"}] do
      {:ok, _} =
        FakeRela.create(rela, "parts", key, %{"title" => key, "phase" => phase}, %{
          "of_widget" => {"widget", ["W-1"]}
        })
    end

    :ok = AtlasFacts.Server.reload(server)

    assert %{"fact" => %{"progress" => %{"value" => "rough", "count" => 1, "of" => 3}}} =
             read("widget", %{"key" => "W-1"})

    assert %{"fact" => %{"progress" => %{"value" => "dark", "label" => "dark"}}} =
             read("widget", %{"key" => "W-2"})

    # Progress is derived again on every read.
    FakeRela.poke(rela, "P-2", %{"phase" => "fine"})
    :ok = AtlasFacts.Server.reload(server)

    assert %{"fact" => %{"progress" => %{"value" => "fine", "count" => 3, "of" => 3}}} =
             read("widget", %{"key" => "W-1"})

    refute Map.has_key?(elem(FakeRela.facts(rela)["W-1"], 0), "progress")
  end

  test "a create can link to the fact it belongs to; reads show the link and filter by it", _ do
    fact("create", "W-1", %{"title" => "One"})
    fact("create", "W-2", %{"title" => "Two"})

    assert {"stored", _, _} =
             fact("create", "P-1", %{"title" => "Part"},
               kind: "part",
               links: %{"of_widget" => ["W-1"]}
             )

    fact("create", "P-2", %{"title" => "Loose"}, kind: "part")

    assert %{"fact" => %{"links" => %{"of_widget" => ["W-1"]}}} = read("part", %{"key" => "P-1"})

    assert %{"facts" => [%{"key" => "P-1"}]} =
             read("part", %{"linked" => %{"of_widget" => "W-1"}})

    assert %{"facts" => []} = read("part", %{"linked" => %{"of_widget" => "W-2"}})
    assert %{"incoming" => %{"of_widget" => ["P-1"]}} = read("widget", %{"key" => "W-1"})
  end

  test "a key made again under the same parent is the same fact; under another, refused", _ do
    fact("create", "W-1", %{"title" => "One"})
    fact("create", "W-2", %{"title" => "Two"})

    part = fn widget ->
      fact("create", "P-1", %{"title" => "Part"}, kind: "part", links: %{"of_widget" => [widget]})
    end

    assert {"stored", _, _} = part.("W-1")
    assert {"stored", _, _} = part.("W-1")

    assert %{"facts" => [%{"key" => "P-1"}]} =
             read("part", %{"linked" => %{"of_widget" => "W-1"}})

    assert {"refused", %{"reasons" => ["P-1 already exists"], "code" => "exists"}, nil} =
             part.("W-2")

    assert %{"fact" => %{"links" => %{"of_widget" => ["W-1"]}}} = read("part", %{"key" => "P-1"})
  end

  test "a read can filter on what the linked fact points at, one step on", _ do
    fact("create", "M-1", %{"title" => "Maker"}, kind: "maker")
    fact("create", "W-1", %{"title" => "Made"}, links: %{"made_by" => ["M-1"]})
    fact("create", "W-2", %{"title" => "Not made"})
    fact("create", "P-1", %{"title" => "On made"}, kind: "part", links: %{"of_widget" => ["W-1"]})

    fact("create", "P-2", %{"title" => "On other"},
      kind: "part",
      links: %{"of_widget" => ["W-2"]}
    )

    assert %{"facts" => [%{"key" => "P-1"}]} =
             read("part", %{"linked" => %{"of_widget" => %{"made_by" => "M-1"}}})

    assert %{"facts" => []} = read("part", %{"linked" => %{"of_widget" => %{"made_by" => "M-9"}}})
  end

  test "a link the description does not allow, or to nothing, is refused", _ do
    fact("create", "W-1", %{"title" => "One"})

    assert {"refused", %{"reasons" => ["of_gadget is not described"]}, nil} =
             fact("create", "P-1", %{}, kind: "part", links: %{"of_gadget" => ["W-1"]})

    assert {"refused", %{"reasons" => ["of_widget does not start at widget"]}, nil} =
             fact("create", "W-2", %{"title" => "Two"}, links: %{"of_widget" => ["W-1"]})

    assert {"refused", %{"reasons" => ["of_widget allows at most 1"]}, nil} =
             fact("create", "P-1", %{}, kind: "part", links: %{"of_widget" => ["W-1", "W-1"]})

    assert {"refused", %{"reasons" => ["W-9 does not exist"]}, nil} =
             fact("create", "P-1", %{"title" => "x"},
               kind: "part",
               links: %{"of_widget" => ["W-9"]}
             )
  end

  test "a change sets or removes the links it names; reads say since when, by whom and why",
       _ do
    fact("create", "M-1", %{"title" => "Ada"}, kind: "maker")
    fact("create", "W-1", %{"title" => "One"})

    assert {"stored", %{"by" => "ada", "cause" => "made it"}, position} =
             fact("change", "W-1", %{},
               links: %{"made_by" => ["M-1"]},
               by: "ada",
               cause: "made it"
             )

    assert %{"fact" => %{"links" => %{"made_by" => ["M-1"]}, "origins" => origins}} =
             read("widget", %{"key" => "W-1"})

    assert %{"made_by" => %{"keys" => ["M-1"], "by" => "ada", "cause" => "made it"}} = origins
    assert %{"position" => ^position, "since" => since} = origins["made_by"]
    assert {:ok, _, 0} = DateTime.from_iso8601(since)
    # The fake lists every kind's facts at once.
    assert %{"origins" => ^origins} = Enum.find(read("widget")["facts"], &(&1["key"] == "W-1"))

    # Removing it is a fact too: the origin then says who removed it and why.
    assert {"stored", _, _} =
             fact("change", "W-1", %{}, links: %{"made_by" => []}, by: "bob", cause: "not hers")

    assert %{"fact" => fact, "history" => %{"made_by" => [first, second]}} =
             read("widget", %{"key" => "W-1"})

    assert fact["links"] == %{}
    assert %{"made_by" => %{"keys" => [], "by" => "bob", "cause" => "not hers"}} = fact["origins"]
    assert first["keys"] == ["M-1"] and second["keys"] == []
  end

  test "a link set behind Facts' back has no origin", %{rela: rela, server: server} do
    fact("create", "M-1", %{"title" => "Ada"}, kind: "maker")
    fact("create", "W-1", %{"title" => "One"})
    fact("change", "W-1", %{}, links: %{"made_by" => ["M-1"]})
    fact("create", "M-2", %{"title" => "Bob"}, kind: "maker")
    FakeRela.link(rela, "W-1", "M-2", "made_by")
    :ok = AtlasFacts.Server.reload(server)

    assert %{"fact" => %{"links" => %{"made_by" => ["M-2"]}, "origins" => %{}}} =
             read("widget", %{"key" => "W-1"})
  end

  # One owner (at most one link); a new one replaces the old,
  # which stays in the link's history with the cause it was set with.
  test "one owner: a new owner replaces the old; the old stays in the history, with its cause",
       _ do
    fact("create", "M-1", %{"title" => "Coordinator"}, kind: "maker")
    fact("create", "M-2", %{"title" => "Ann"}, kind: "maker")
    fact("create", "W-1", %{"title" => "One"})

    fact("change", "W-1", %{},
      links: %{"made_by" => ["M-1"]},
      by: "agent",
      cause: "owner introduced"
    )

    fact("change", "W-1", %{},
      links: %{"made_by" => ["M-2"]},
      by: "agent",
      cause: "all its parts are done"
    )

    assert %{"fact" => fact, "history" => %{"made_by" => [first, second]}} =
             read("widget", %{"key" => "W-1"})

    assert fact["links"]["made_by"] == ["M-2"]
    assert %{"keys" => ["M-2"], "cause" => "all its parts are done"} = fact["origins"]["made_by"]
    assert %{"keys" => ["M-1"], "by" => "agent", "cause" => "owner introduced"} = first
    assert %{"keys" => ["M-2"], "cause" => "all its parts are done"} = second
  end

  # Only facts of the kinds a relation points at can be linked: here a widget is owned by
  # a maker or a part.
  test "a link to one of several kinds: a key of none of them is refused, naming the kinds",
       %{rela: rela, dir: dir} do
    restart(rela, dir, AtlasFacts.Workshops.Owned)

    fact("create", "M-1", %{"title" => "Coordinator"}, kind: "maker")
    fact("create", "P-1", %{"title" => "Ann"}, kind: "part")
    fact("create", "W-1", %{"title" => "One"})
    fact("create", "W-2", %{"title" => "Two"})

    assert {"stored", _, _} = fact("change", "W-1", %{}, links: %{"owned_by" => ["M-1"]})
    assert {"stored", _, _} = fact("change", "W-1", %{}, links: %{"owned_by" => ["P-1"]})

    assert {"refused", %{"reasons" => ["nobody is not a maker or part"]}, nil} =
             fact("change", "W-1", %{}, links: %{"owned_by" => ["nobody"]})

    # A fact of another kind is no owner either.
    assert {"refused", %{"reasons" => ["W-2 is not a maker or part"]}, nil} =
             fact("change", "W-1", %{}, links: %{"owned_by" => ["W-2"]})

    assert %{"fact" => %{"links" => %{"owned_by" => ["P-1"]}}} = read("widget", %{"key" => "W-1"})
  end

  test "a change's links are checked like a create's", _ do
    fact("create", "W-1", %{"title" => "One"})

    assert {"refused", %{"reasons" => ["made_by allows at most 1"]}, nil} =
             fact("change", "W-1", %{}, links: %{"made_by" => ["M-1", "M-2"]})

    assert {"refused", %{"reasons" => ["M-9 does not exist"]}, nil} =
             fact("change", "W-1", %{}, links: %{"made_by" => ["M-9"]})

    assert {"refused", %{"reasons" => ["of_widget does not start at widget"]}, nil} =
             fact("change", "W-1", %{}, links: %{"of_widget" => []})
  end

  test "a deleted fact's links are forgotten", _ do
    fact("create", "M-1", %{"title" => "Ada"}, kind: "maker")
    fact("create", "W-1", %{"title" => "One"}, links: %{"made_by" => ["M-1"]})
    assert %{"history" => %{"made_by" => [_]}} = read("widget", %{"key" => "W-1"})
    fact("delete", "W-1")
    assert %{"fact" => nil} = read("widget", %{"key" => "W-1"})
  end

  test "a change can move a fact to another parent; reads follow it", %{rela: rela} do
    fact("create", "W-1", %{"title" => "One"})
    fact("create", "W-2", %{"title" => "Two"})
    fact("create", "P-1", %{"title" => "Part"}, kind: "part", links: %{"of_widget" => ["W-1"]})
    %{"fact" => %{"version" => version}} = read("part", %{"key" => "P-1"})

    assert {"stored", %{"op" => "change", "cause" => "moved"}, _} =
             send_and_wait(Envelope.new("fact", "part"), %{
               "op" => "change",
               "key" => "P-1",
               "values" => %{},
               "version" => version,
               "links" => %{"of_widget" => ["W-2"]},
               "cause" => "moved"
             })

    assert %{"fact" => %{"links" => %{"of_widget" => ["W-2"]}}} = read("part", %{"key" => "P-1"})
    assert %{"incoming" => %{"of_widget" => []}} = read("widget", %{"key" => "W-1"})
    assert %{"incoming" => %{"of_widget" => ["P-1"]}} = read("widget", %{"key" => "W-2"})

    # Sent again on the old version after a lost answer: already where it was asked to go.
    assert {"stored", _, _} =
             fact("change", "P-1", %{},
               kind: "part",
               version: version,
               links: %{"of_widget" => ["W-2"]}
             )

    # On the old version to somewhere else: someone changed it meanwhile.
    assert {"refused", %{"reasons" => ["P-1 changed meanwhile; open it again"]}, _} =
             fact("change", "P-1", %{},
               kind: "part",
               version: version,
               links: %{"of_widget" => ["W-1"]}
             )

    assert {"refused", %{"reasons" => ["W-9 does not exist"]}, _} =
             fact("change", "P-1", %{}, kind: "part", links: %{"of_widget" => ["W-9"]})

    assert {"refused", %{"reasons" => ["of_widget allows at most 1"]}, _} =
             fact("change", "P-1", %{}, kind: "part", links: %{"of_widget" => ["W-1", "W-2"]})

    assert FakeRela.facts(rela)["P-1"] |> elem(0) == %{"title" => "Part"}
  end

  test "a stored fact is a hint to listeners of its kind", _ do
    test = self()

    spawn_link(fn ->
      :ok = AtlasBus.attach("listener-#{System.unique_integer([:positive])}")
      :ok = AtlasBus.listen("widget")
      send(test, :listening)

      receive do
        {:atlas_bus, envelope, content} -> send(test, {:hint, envelope, content})
      end
    end)

    assert_receive :listening
    fact("create", "W-1", %{"title" => "One"})

    assert_receive {:hint, %Envelope{class: "stored", kind: "widget", position: 1},
                    %{"key" => "W-1"}}
  end

  # A made-up kind's write rules: a dark or lit widget is never edited except to be lit, and a
  # dark widget that replaces others lights them in the same write.
  test "Facts refuses what a kind's rules forbid, and marks what a stored fact replaces", %{
    rela: rela,
    dir: dir
  } do
    restart(rela, dir, AtlasFacts.Workshops.Lit)

    assert {"stored", _, _} = fact("create", "W-1", %{"title" => "One", "shade" => "dark"})

    assert {"refused", %{"reasons" => ["W-1 is dark"]}, nil} =
             fact("change", "W-1", %{"title" => "Edited"})

    assert {"refused", %{"reasons" => ["W-1 is dark"]}, nil} = fact("delete", "W-1")

    assert {"stored", _, _} = fact("create", "W-3", %{"title" => "Three"})

    assert {"refused", %{"reasons" => ["W-3 is not dark"]}, nil} =
             fact("create", "W-2", %{"title" => "Two", "shade" => "dark"},
               links: %{"replaces" => ["W-3"]}
             )

    assert {"stored", _, _} =
             fact("create", "W-2", %{"title" => "Two", "shade" => "dark"},
               links: %{"replaces" => ["W-1"]}
             )

    assert %{"W-1" => {%{"title" => "One", "shade" => "light"}, _}} = FakeRela.facts(rela)
    assert {"refused", _, nil} = fact("change", "W-1", %{"title" => "Edited"})
    assert {"stored", _, _} = fact("change", "W-3", %{"title" => "Free"})
  end

  # A made-up decider: only the maker a widget names makes it dark, as that maker.
  test "delegation is given by its target and still lets another kind decide", %{
    rela: rela,
    dir: dir
  } do
    error = "only the delegator sets under, to themselves"
    restart(rela, dir, AtlasFacts.Workshops.Delegated)

    for key <- ["M-1", "M-2"] do
      assert {"stored", _, _} = fact("create", key, %{"title" => key}, kind: "maker")
    end

    assert {"stored", _, _} = fact("create", "P-1", %{"title" => "Clerk"}, kind: "part")
    assert {"stored", _, _} = fact("create", "W-1", %{"title" => "One"})

    for writer <- ["P-1", "M-2", nil] do
      assert {"refused", %{"reasons" => [^error]}, nil} =
               fact("change", "W-1", %{}, links: %{"under" => ["M-1"]}, by: writer)
    end

    assert {"refused", %{"reasons" => [^error]}, nil} =
             fact("create", "W-2", %{"title" => "Two", "shade" => "dark"},
               links: %{"under" => ["M-1"], "ruled_by" => ["P-1"]},
               by: "P-1"
             )

    refute Map.has_key?(FakeRela.facts(rela), "W-2")

    assert {"stored", _, _} =
             fact("change", "W-1", %{}, links: %{"under" => ["M-1"]}, by: "M-1")

    for keys <- [[], ["M-2"]] do
      assert {"refused", %{"reasons" => [^error]}, nil} =
               fact("change", "W-1", %{}, links: %{"under" => keys}, by: "P-1")
    end

    assert %{"fact" => %{"links" => %{"under" => ["M-1"]}}} = read("widget", %{"key" => "W-1"})

    assert {"stored", _, _} =
             fact("change", "W-1", %{"shade" => "dark"},
               links: %{"ruled_by" => ["P-1"]},
               by: "P-1"
             )

    assert {"refused", %{"reasons" => ["needs authority"]}, nil} =
             fact("change", "W-1", %{"done" => true}, by: "P-1")
  end

  # A change that decides links its writer as the one it is made by (the model's rule, as
  # Control did for its clients): someone who is no maker of the workshop is no target.
  test "a write that decides is stored only from the one the fact names", %{rela: rela, dir: dir} do
    restart(rela, dir, AtlasFacts.Workshops.Made)

    assert {"stored", _, _} = fact("create", "M-1", %{"title" => "Maker"}, kind: "maker")

    assert {"stored", _, _} =
             fact("create", "W-1", %{"title" => "One"}, links: %{"made_by" => ["M-1"]})

    assert {"refused", %{"reasons" => ["someone does not exist"]}, nil} =
             fact("change", "W-1", %{"shade" => "dark"}, by: "someone")

    assert {"refused", %{"reasons" => ["only its maker makes it dark"]}, nil} =
             fact("change", "W-1", %{"shade" => "dark"})

    assert {"stored", _, _} = fact("change", "W-1", %{"shade" => "dark"}, by: "M-1")
    assert %{"W-1" => {%{"shade" => "dark"}, _}} = FakeRela.facts(rela)
    assert %{"W-1" => %{"made_by" => ["M-1"]}} = FakeRela.links(rela)
  end

  test "a change that decides links the maker who sends it, in the same write", %{
    rela: rela,
    dir: dir
  } do
    restart(rela, dir, AtlasFacts.Workshops.Made)
    fact("create", "M-1", %{"title" => "Maker"}, kind: "maker")
    fact("create", "M-2", %{"title" => "Other maker"}, kind: "maker")
    fact("create", "W-1", %{"title" => "One"}, links: %{"made_by" => ["M-1"]})

    assert {"stored", _, _} = fact("change", "W-1", %{"shade" => "dark"}, by: "M-2")
    assert %{"W-1" => %{"made_by" => ["M-2"]}} = FakeRela.links(rela)

    # A value it has already decides nothing: no link moves.
    assert {"stored", _, _} = fact("change", "W-1", %{"shade" => "dark"}, by: "M-1")
    assert %{"W-1" => %{"made_by" => ["M-2"]}} = FakeRela.links(rela)
  end
end
