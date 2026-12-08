defmodule RelaDSL.SchemaTest do
  use ExUnit.Case, async: true

  alias RelaDSL.Example

  @decide "[pass: :ok, changes_required: :no, uncertain: :person, error: :person]"

  @smart [
    version: "1",
    flavor: ":smart",
    purpose: ":flow",
    advice: ":advisor",
    verdicts: "[:ok, :no, :person]",
    decide: @decide
  ]

  @rule [
    version: "1",
    flavor: ":rule",
    purpose: ":flow",
    evidence: "[:a, :b]",
    rule: ~s([all: [{:equals, :a, "x"}, {:same, :a, :b}]]),
    verdicts: "[:ok, :no, :person]",
    decide: @decide
  ]

  # A valid task's options as source, each a text (`task_problems/2` changes them).
  @task [
    role: ":developer",
    profile: ":deep_coding",
    input: ~s([repository: "example.invalid/r", base: "develop"]),
    check: ~s(["bin/check"]),
    instructions: ~s("Do it."),
    records: ~s([kind: "task", relation: "task_of"]),
    machinery: ~s("machinery"),
    on: "[completed: :b, check_failed: :c, stuck: :c, abandoned: :c]"
  ]
  @asked "[completed: :b, check_failed: :c, stuck: :c, abandoned: :c, asked: :c]"
  @creates ~s([kind: :page, file: "pages.json"])
  @proposes ~s([kind: :page, file: "pages.json", identity: :proposal_id])
  @writes ~s([field: :plan, file: "plan.md"])
  @snapshot "[field: :s, into: :designed, known: :known]"

  test "refuses missing and non-gate modules with their source location" do
    for {gates, message} <- [
          {"String", "String defines no gates"},
          {"RelaDSL.MissingGatesForTest", "the gates module RelaDSL.MissingGatesForTest is"}
        ] do
      source = "defmodule RelaDSL.BadGatesFixture do\n  use RelaDSL.Schema, gates: #{gates}\nend"

      error = assert_raise CompileError, fn -> Code.compile_string(source, "bad_gates.ex") end
      assert error.file == "bad_gates.ex"
      assert error.line == 1
      assert error.description =~ message
    end
  end

  describe "a definition compiles to plain data" do
    test "the subflow header, in the order written" do
      assert [flow] = Example.__flows__()

      assert %{
               name: :letter,
               label: "Letter",
               subject: :letter,
               run_as: "system:post",
               per_subject: :one,
               owner: %{via: :desk, relation: :held_by, default: %{kind: :team, key: :post_room}},
               channel: :mail,
               initial: :draft,
               start: [
                 %{on: :create, when: nil},
                 %{on: :predicate, when: "entity.kind == 'reply'"}
               ]
             } = flow

      assert String.ends_with?(flow.file, "test/support/example.ex")

      assert Enum.map(flow.states, & &1.name) ==
               [:draft, :proofread, :post, :sent, :stuck, :answered, :dropped]
    end

    test "waiting for people expands into its reset and one branch per value, theirs only" do
      draft = state(:draft)
      assert draft.mechanism == nil
      assert {draft.status, draft.waiting_for} == {:input_required, ["writer"]}
      assert draft.set == [draft_result: :none]

      assert branches(draft) == [
               {:proofread, ["writer"], "entity.draft_result == 'delivered'"},
               {:stuck, ["writer"], "entity.draft_result == 'failed'"}
             ]

      assert [%{name: :slow, period: "1d", to: :stuck, label: "The writer did not finish"}] =
               draft.timers
    end

    test "a gate expands into its verdicts and carries its version" do
      gate = state(:proofread)
      assert gate.mechanism == {:gate, %{gate: :proofread, version: 2}}
      assert gate.set == [gate_result: :none]
      assert Enum.map(branches(gate), &elem(&1, 0)) == [:post, :draft, :stuck]
    end

    test "an effect writes its own field and keeps its spec" do
      post = state(:post)

      assert {:effect, %{action: :post_letter, field: :post_result, also: [reply: :none]}} =
               post.mechanism

      assert post.set == [post_result: :none]
      assert [%{type: :receipt, relate: :receipt_of}] = post.creates
      assert {:sent, ["atlas-flow"], "entity.post_result == 'done'"} = hd(branches(post))
    end

    test "a task keeps its spec; its result is the run's, so nothing resets it" do
      module = compile!(task_source(""))
      [%{states: [a | _]}] = module.__flows__()

      assert {:task,
              %{
                kind: :author,
                field: :task_result,
                role: :developer,
                profile: :deep_coding,
                cost_class: :standard,
                input: [repository: "example.invalid/r", base: "develop"],
                check: ["bin/check"],
                records: [kind: "task", relation: "task_of"],
                machinery: "machinery"
              }} = a.mechanism

      assert a.set == []

      assert for(b <- a.branches, do: {b.to, b.roles, b.when}) == [
               {:b, ["atlas-flow"], "entity.task_result == 'completed'"},
               {:c, ["atlas-flow"], "entity.task_result == 'check_failed'"},
               {:c, ["atlas-flow"], "entity.task_result == 'stuck'"},
               {:c, ["atlas-flow"], "entity.task_result == 'abandoned'"}
             ]
    end

    test "branches keep the order written, mechanisms included" do
      assert branches(state(:sent)) == [
               {:answered, ["atlas-flow"], "entity.urgent == true"},
               {:answered, ["atlas-flow"], "entity.reply == 'received'"},
               {:stuck, ["atlas-flow"], "entity.reply == 'lost'"}
             ]

      assert state(:sent).awaits == [:reply]
    end

    test "wait_for puts the state in the roles' inbox" do
      stuck = state(:stuck)
      assert stuck.waiting_for == ["editor"]
      assert stuck.status == :input_required
      assert stuck.set == [choice: :none]

      assert branches(stuck) == [
               {:draft, ["editor"], "entity.choice == 'retry'"},
               {:dropped, ["editor"], "entity.choice == 'drop'"},
               {:dropped, ["admin"], "entity.choice == 'drop'"}
             ]
    end

    test "final states carry their outputs and status" do
      assert %{final: true, set: [archived: true], branches: []} = state(:answered)
      assert %{final: true, status: :cancelled} = state(:dropped)
    end

    test "present is what the owner sees, kept as written" do
      assert state(:stuck).present == %{
               expected: "Decide on it: {reason}",
               why: "it could not go out",
               instructions: "Read what went wrong, then send it back to the writer or drop it.",
               section: %{field: :notes, heading: "What went wrong"},
               answers: [
                 %{key: "r", label: "Retry", set: :retried_by},
                 %{key: "d", label: "Drop", remove: :retried_by}
               ]
             }

      assert %{expected: "Write it", why: nil, section: nil, answers: []} = state(:draft).present
      assert state(:proofread).present == nil
    end

    test "a state may have its own owner; the others have the subflow's" do
      assert state(:stuck).owner == %{default: %{kind: :team, key: :editors}}
      assert state(:draft).owner == nil
    end

    test "an owner may be a default alone" do
      [flow] =
        compile!("""
        subflow :f, subject: :t do # its owner is below
          owner default: {:team, :desk}
          start :create
          initial :a
          state :a do
            wait_for [:editor], on: :choice, reset: false, done: :b
          end
          final :b
        end
        """).__flows__()

      assert flow.owner == %{default: %{kind: :team, key: :desk}}
    end

    test "gates are data" do
      assert [smart, rule] = Example.Gates.__gates__()

      assert %{
               name: :proofread,
               version: 2,
               flavor: :smart,
               verdicts: [:send, :redo, :person],
               person: :person,
               decide: [pass: :send, changes_required: :redo, uncertain: :person, error: :person],
               policy: [max_rounds: 2]
             } = smart

      assert %{
               name: :size_limit,
               flavor: :rule,
               purpose: :flow,
               advice: nil,
               evidence: [:pages, :envelope, :format],
               rule: [all: [{:equals, :pages, 1}, {:same, :envelope, :format}]],
               decide: [
                 pass: :fits,
                 changes_required: :person,
                 uncertain: :person,
                 error: :person
               ]
             } = rule

      assert String.ends_with?(rule.file, "test/support/example.ex")
      assert Example.Gates.__flows__() == []
    end

    test "a valid smart gate and a valid rule gate compile; the fixtures below each break one rule" do
      for base <- [@smart, @rule] do
        assert [%{name: :g}] = compile!(gate_source(base)).__gates__()
      end
    end

    test "a result may lead to a state with a label for its branch" do
      [flow] =
        compile!("""
        subflow :f, subject: :t do
          run_as "system:x"
          start :create
          initial :a
          state :a do
            effect :call, on: [done: :b, refused: {:b, "It was refused; someone looks"}]
          end
          final :b
        end
        """).__flows__()

      assert [
               %{
                 branches: [
                   %{to: :b, label: nil},
                   %{to: :b, label: "It was refused; someone looks"}
                 ]
               }
               | _
             ] =
               flow.states
    end

    test "people a state waits for keep it input_required; reset: false sets nothing" do
      [flow] =
        compile!("""
        subflow :f, subject: :t do
          start :create
          initial :a
          state :a do
            wait_for [:signer], on: :signed, reset: false, yes: :b
            timer :late, "1d", to: :c
          end
          state :c do
            wait_for [:boss, :signer], on: :signed, reset: false, yes: :b
          end
          final :b
        end
        """).__flows__()

      [a, c, _] = flow.states
      assert %{status: :input_required, waiting_for: ["signer"], set: []} = a
      assert %{status: :input_required, waiting_for: ["boss", "signer"], set: []} = c
      assert Enum.map(c.branches, & &1.roles) == [["boss", "signer"]]
    end

    test "pass is no mechanism of the format any more (F0): it does not compile" do
      refute Keyword.has_key?(RelaDSL.Schema.__macros__(), :pass)

      logged =
        ExUnit.CaptureIO.capture_io(:stderr, fn ->
          assert_raise CompileError, fn ->
            compile!("""
            subflow :f, subject: :t do
              run_as "system:x"
              start :create
              initial :a
              state :a do
                pass :writer, on: [delivered: :b, failed: :b]
              end
              final :b
            end
            """)
          end
        end)

      assert logged =~ "undefined function pass/2"
    end
  end

  # One fixture per rule: each is refused at compile time, at the line of the mistake.
  describe "a broken definition does not compile" do
    test "an unreachable state" do
      refused(
        """
        subflow :f, subject: :t do
          start :create
          initial :a
          state :a do
            timer :t, "1d", to: :b
          end
          state :orphan do
            timer :t, "1d", to: :b
          end
          final :b
        end
        """,
        7,
        "unreachable state orphan: no branch or timer leads to it from a"
      )
    end

    test "a state that is not final and has no way out" do
      refused(
        """
        subflow :f, subject: :t do
          start :create
          initial :a
          state :a do
            timer :t, "1d", to: :b
          end
          state :b, label: "Stuck" do
          end
          final :c
        end
        """,
        7,
        "state b: is not final and has no way out"
      )
    end

    test "a final state with a way out" do
      refused(
        """
        subflow :f, subject: :t do
          start :create
          initial :a
          state :a do
            timer :t, "1d", to: :b
          end
          final :b do
            timer :again, "1d", to: :a
          end
        end
        """,
        7,
        "state b: is final, so it has no branches or timers"
      )
    end

    test "a final state with a mechanism" do
      refused(
        gated("""
          state :a do
            timer :t, "1d", to: :b
          end
          final :b do
            gate :size_limit, fits: :a, person: :a
          end
        """),
        8,
        "state b: is final, so it has no mechanism"
      )
    end

    test "a final state that waits for someone" do
      refused(
        """
        subflow :f, subject: :t do
          run_as "system:x"
          start :create
          initial :a
          state :a do
            timer :t, "1d", to: :b
          end
          final :b do
            wait_for [:clerk], on: :choice
          end
        end
        """,
        8,
        "state b: is final, so it waits for no one"
      )
    end

    test "a state only a role can move, that waits for nobody" do
      refused(
        """
        subflow :f, subject: :t do
          start :create
          initial :a
          state :a do
            branch to: :b, roles: [:clerk], when: "entity.done == true"
          end
          final :b
        end
        """,
        4,
        "state a: only clerk can move it, but it does not wait_for them"
      )
    end

    test "a role it waits for, with no branch to take" do
      refused(
        """
        subflow :f, subject: :t do
          run_as "system:x"
          start :create
          initial :a
          state :a do
            wait_for [:clerk], on: :choice
            timer :t, "1d", to: :b
          end
          final :b
        end
        """,
        5,
        "state a: waits for clerk, but no branch lets clerk move it"
      )
    end

    test "a gate verdict no branch takes" do
      refused(
        gated("""
          state :a do
            gate :proofread, send: :b, redo: :b
          end
          final :b
        """),
        6,
        "state a: gate proofread can give person, which no branch takes"
      )
    end

    test "a verdict the gate never gives" do
      refused(
        gated("""
          state :a do
            gate :size_limit, fits: :b, person: :b, maybe: :b
          end
          final :b
        """),
        6,
        "state a: gate size_limit never gives maybe"
      )
    end

    test "a smart gate whose decide misses an evaluator outcome" do
      refused_gate(
        @smart,
        [decide: "[pass: :ok, changes_required: :no, uncertain: :person]"],
        "gate g: decide does not cover the evaluator outcome(s) error"
      )
    end

    test "a rule gate whose decide misses an evaluator outcome" do
      refused_gate(
        @rule,
        [decide: "[pass: :ok, uncertain: :person, error: :person]"],
        "gate g: decide does not cover the evaluator outcome(s) changes_required"
      )
    end

    test "a decide that names an outcome no evaluator gives" do
      refused_gate(
        @rule,
        [decide: String.replace(@decide, "]", ", maybe: :person]")],
        "gate g: decide names unknown outcome(s) maybe"
      )
    end

    test "a decide that maps an outcome twice" do
      refused_gate(
        @smart,
        [decide: String.replace(@decide, "[", "[pass: :no, ")],
        "gate g: decide maps pass twice"
      )
    end

    test "a gate that lets an uncertain outcome through" do
      refused_gate(
        @smart,
        [decide: String.replace(@decide, "uncertain: :person", "uncertain: :ok")],
        "gate g: uncertain must decide person"
      )
    end

    test "a gate that lets an error through" do
      refused_gate(
        @rule,
        [decide: String.replace(@decide, "error: :person", "error: :no")],
        "gate g: error must decide person"
      )
    end

    test "a gate that decides a value it has no verdict for" do
      refused_gate(
        @smart,
        [decide: String.replace(@decide, "pass: :ok", "pass: :maybe")],
        "gate g: decide maps to maybe, which is not a verdict"
      )
    end

    test "a gate without a positive version" do
      refused_gate(@rule, [version: "0"], "gate g: needs version: a positive integer")
    end

    test "a gate of an unknown flavor" do
      refused_gate(@smart, [flavor: ":clever"], "gate g: flavor must be :smart or :rule")
    end

    test "a gate without a purpose" do
      refused_gate(@smart, [purpose: nil], "gate g: purpose must be :flow or :decider")
    end

    test "a gate without verdicts" do
      refused(
        gate_source(@rule, verdicts: "[]"),
        1,
        "gate g: needs verdicts: the values it writes"
      )
    end

    test "a gate that names a verdict twice" do
      refused_gate(@rule, [verdicts: "[:ok, :no, :ok, :person]"], "gate g: names a verdict twice")
    end

    test "a gate whose person verdict is not a verdict" do
      refused(
        gate_source(@rule, person: ":human"),
        1,
        "gate g: its person verdict human is not among its verdicts"
      )
    end

    test "a smart gate without advice" do
      refused_gate(@smart, [advice: nil], "gate g: a smart gate needs advice: who advises it")
    end

    test "a smart gate with a rule" do
      refused_gate(
        @smart,
        [evidence: "[:a]", rule: ~s([all: [{:equals, :a, "x"}]])],
        "gate g: a smart gate decides by its advice; rule: is for rule gates"
      )
    end

    test "a rule gate with advice" do
      refused_gate(
        @rule,
        [advice: ":advisor"],
        "gate g: a rule gate decides by its rule; it takes no advice"
      )
    end

    test "a rule gate without a rule" do
      refused_gate(@rule, [rule: nil], "gate g: a rule gate needs rule: [all: conditions]")
    end

    test "a rule that is not all-of at least one condition" do
      for rule <- ["[any: [{:same, :a, :b}]]", "[all: []]", "{:same, :a, :b}"] do
        refused_gate(@rule, [rule: rule], "gate g: rule must be [all: conditions]")
      end
    end

    test "a rule condition of an unknown form" do
      for condition <- ["{:above, :a, 1}", "{:equals, :a, nil}", "{:same, :a, \"b\"}"] do
        refused_gate(
          @rule,
          [rule: "[all: [#{condition}]]"],
          "gate g: rule condition #{condition} is not {:equals, field, value} or {:same, field, other}"
        )
      end
    end

    test "a rule that reads a field outside its evidence" do
      refused_gate(
        @rule,
        [rule: "[all: [{:same, :a, :c}]]"],
        "gate g: rule reads c, which is not in its evidence"
      )
    end

    test "a gate defined twice" do
      refused(gate_source(@rule) <> gate_source(@rule), 9, "gate g is defined twice")
    end

    test "a gate name Rela does not accept" do
      refused(String.replace(gate_source(@rule), ":g,", ":G,"), 1, "G is not a valid name")
    end

    test "an effect that does not map every result" do
      refused(
        """
        subflow :f, subject: :t do
          run_as "system:x"
          start :create
          initial :a
          state :a do
            effect :call, on: [done: :b]
          end
          final :b
        end
        """,
        6,
        "state a: effect_result can give refused, which no branch takes"
      )
    end

    test "a task that does not map every result" do
      refused(
        task_source("", "on: [completed: :b, check_failed: :c, stuck: :c]"),
        6,
        "state a: task author can give abandoned, which no branch takes"
      )
    end

    # Structural: the problem's tag (`RelaDSL.Schema.input_problem/1`) and where the
    # composition refuses, never the text.
    test "a task never names a path on the machinery's machine (D44)" do
      for input <- [
            [folder: "/Users/someone/work", base: "develop"],
            [repository: "example.invalid/r", base: "develop", path: "/w"],
            [repository: "example.invalid/r"],
            [repository: "", base: "develop"],
            nil
          ] do
        assert RelaDSL.Schema.input_problem(input) == :input_shape, inspect(input)
      end

      refused_at(task_source(~s(input: [folder: "/Users/someone/work", base: "develop"],)), 6)

      refused_at(
        task_source(~s(input: [repository: "example.invalid/r", base: "develop", path: "/w"],)),
        6
      )
    end

    test "a task's input is a Code repository's name and a reference, never a URL (M3 A4)" do
      for input <- [
            [repository: "https://example.invalid/r.git", base: "develop"],
            [repository: "ssh://git@example.invalid/r.git", base: "develop"],
            [repository: "git@example.invalid:owner/r.git", base: "develop"],
            [repository: "file:///srv/r", base: "develop"],
            [repository: "example.invalid/r", base: "https://example.invalid/r.git"]
          ] do
        assert RelaDSL.Schema.input_problem(input) == :input_url, inspect(input)
      end

      for input <- [
            [repository: "github.com/mimbre/atlas", base: "develop"],
            [repository: "example.invalid/r", base: "release/1.2"]
          ],
          do: assert(RelaDSL.Schema.input_problem(input) == nil, inspect(input))

      refused_at(
        task_source(~s(input: [repository: "https://example.invalid/r.git", base: "develop"],)),
        6
      )

      refused_at(
        task_source(~s(input: [repository: "git@example.invalid:owner/r.git", base: "develop"],)),
        6
      )

      assert compile!(task_source(~s(input: [repository: "example.invalid/r", base: "develop"],)))
    end

    test "a task with an unknown kind, profile or option" do
      refused(
        task_source("profile: :light_work,"),
        6,
        "state a: task author: profile: must be one of deep_coding, independent_review"
      )

      refused(task_source("slot: \"s1\","), 6, "state a: task author: knows no slot")

      # Why it ended without a result goes to a field of the subject.
      assert {:task, %{failure: :task_failure}} =
               compile!(task_source("failure: :task_failure,")).__flows__()
               |> hd()
               |> Map.fetch!(:states)
               |> hd()
               |> Map.fetch!(:mechanism)

      refused(
        task_source(~s(failure: "task_failure",)),
        6,
        "state a: task author: failure: is a field of the subject"
      )

      refused(
        String.replace(task_source(""), "task :author", "task :ship"),
        6,
        "state a: task ship: kind must be one of plan, author, review, fix"
      )
    end

    test "a proposal snapshot is compiled and requires three subject fields" do
      creates = ~s(creates: [kind: :page, file: "pages.json", identity: :proposal_id],)

      snapshot =
        "fields: [:suggestions], snapshot: [field: :suggestions, into: :designed, known: :known],"

      [%{states: [a | _]}] = compile!(task_source(creates <> snapshot)).__flows__()

      assert {:task, %{snapshot: [field: :suggestions, into: :designed, known: :known]}} =
               a.mechanism

      refused(
        task_source(creates <> "snapshot: [field: :suggestions],"),
        6,
        "state a: task author: snapshot: must be [field: field, into: field, known: field]"
      )

      refused(
        task_source(
          creates <>
            "fields: [:title], snapshot: [field: :suggestions, into: :designed, known: :known],"
        ),
        6,
        "state a: task author: snapshot: field must be included in fields:"
      )

      refused(
        task_source(~s(creates: [kind: :page, file: "pages.json"],) <> snapshot),
        6,
        "state a: task author: snapshot: creates: requires identity:"
      )
    end

    # A proposing task may ask instead (`asks:`): a result of its own, `asked`, to map.
    test "a task that may ask its questions ends asked, a result it maps" do
      creates = ~s(creates: [kind: :page, file: "pages.json"],)
      asks = ~s(asks: [field: :questions, file: "questions.md"],)
      five = "on: [completed: :b, check_failed: :c, stuck: :c, abandoned: :c, asked: :c]"

      [%{states: [a | _]}] = compile!(task_source(creates <> " " <> asks, five)).__flows__()

      assert {:task, %{asks: [field: :questions, file: "questions.md"]}} = a.mechanism
      assert {:c, ["atlas-flow"], "entity.task_result == 'asked'"} in branches(a)

      refused(
        task_source(creates <> " " <> asks),
        6,
        "state a: task author can give asked, which no branch takes"
      )

      refused(
        task_source(creates, five),
        6,
        "state a: task author never gives asked"
      )

      refused(
        task_source(asks, five),
        6,
        "state a: task author: asks: goes beside creates: or writes:, what it asks instead of"
      )

      refused(
        task_source(creates <> ~s( asks: [field: :questions],), five),
        6,
        "state a: task author: asks: must be [field: field, file: text]"
      )

      refused(
        task_source(creates <> ~s( asks: [field: :questions, file: "pages.json"],), five),
        6,
        "state a: task author: asks: names a file of its own, not its proposal's"
      )
    end

    # IS-Atlas-100: results travel over Git; no task is a step of a review → fix ladder,
    # and none starts from the loop's change set.
    test "a task is no ladder step: ladder: and the loop's [result:, access:] input are refused" do
      refused_at(task_source("ladder: true,"), 6)

      for kind <- [:review, :fix, :author] do
        assert RelaDSL.Schema.input_problem(kind, result: :latest, access: :read) == :input_shape
      end

      review =
        String.replace(
          task_source("input: [result: :latest, access: :read],"),
          "task :author",
          "task :review"
        )

      refused_at(review, 6)

      # A task that is no ladder's has no `ladder` in its spec.
      {:task, spec} = hd(hd(compile!(task_source("")).__flows__()).states).mechanism
      refute Map.has_key?(spec, :ladder)
    end

    test "two mechanisms in one state" do
      refused(
        gated("""
          state :a do
            effect :call, on: [done: :b, refused: :b]
            gate :size_limit, fits: :b, person: :b
          end
          final :b
        """),
        7,
        "state a: has a second mechanism (gate)"
      )
    end

    test "a field set twice in one state" do
      refused(
        """
        subflow :f, subject: :t do
          run_as "system:x"
          start :create
          initial :a
          state :a do
            effect :call, on: [done: :b, refused: :b]
            set effect_result: :ready
          end
          final :b
        end
        """,
        7,
        "state a: sets effect_result twice"
      )
    end

    test "no initial state" do
      refused(
        """
        subflow :f, subject: :t do
          start :create
          final :b
        end
        """,
        1,
        "subflow f: has no initial state"
      )
    end

    test "an initial state that does not exist" do
      refused(
        """
        subflow :f, subject: :t do
          start :create
          initial :nowhere
          final :b
        end
        """,
        3,
        "subflow f: initial names unknown state nowhere"
      )
    end

    test "an initial state that is final" do
      refused(
        """
        subflow :f, subject: :t do
          start :create
          initial :b
          final :b
        end
        """,
        3,
        "subflow f: initial b is final"
      )
    end

    test "no start trigger" do
      refused(
        """
        subflow :f, subject: :t do
          initial :a
          state :a do
            timer :t, "1d", to: :b
          end
          final :b
        end
        """,
        1,
        "subflow f: has no start trigger"
      )
    end

    test "outputs without run_as" do
      refused(
        """
        subflow :f, subject: :t do
          start :create
          initial :a
          state :a do
            set ready: true
            timer :t, "1d", to: :b
          end
          final :b
        end
        """,
        4,
        "state a has outputs, so the subflow needs run_as"
      )
    end

    test "a name Rela does not accept" do
      refused(
        """
        subflow :f, subject: :t do
          start :create
          initial :a
          state :a do
            timer :t, "1d", to: :Done
          end
          final :Done
        end
        """,
        7,
        "state name Done is not a valid name"
      )
    end

    test "more than eight timers" do
      timers = Enum.map_join(1..9, "\n", &"    timer :t#{&1}, \"1d\", to: :b")

      refused(
        """
        subflow :f, subject: :t do
          start :create
          initial :a
          state :a do
        #{timers}
          end
          final :b
        end
        """,
        4,
        "state a: has more than 8 timers"
      )
    end

    test "a branch to a state that does not exist" do
      refused(
        """
        subflow :f, subject: :t do
          start :create
          initial :a
          state :a do
            branch to: :nowhere, when: "entity.done == true"
            timer :t, "1d", to: :b
          end
          final :b
        end
        """,
        4,
        "state a: leads to unknown state nowhere"
      )
    end

    test "a branch that takes every change, before another" do
      refused(
        """
        subflow :f, subject: :t do
          start :create
          initial :a
          state :a do
            branch to: :b
            branch to: :c, when: "entity.done == true"
          end
          final :b
          final :c
        end
        """,
        4,
        "state a: the branch to b takes every change"
      )
    end

    test "a gate that is not defined" do
      refused(
        gated("""
          state :a do
            gate :missing, ok: :b
          end
          final :b
        """),
        6,
        "state a: names gate missing, which is not defined"
      )
    end

    test "an owner that names no one" do
      refused(
        owned("owner via: :desk"),
        2,
        "subflow f: owner needs relation: (the assignee) or default:"
      )
    end

    test "an owner via a type without the relation to the assignee" do
      refused(
        owned("owner via: :desk, default: {:team, :desk}"),
        2,
        "owner via: desk needs relation:"
      )
    end

    test "an owner default that is not {kind, key}" do
      refused(
        owned("owner relation: :held_by, default: :desk"),
        2,
        "owner default must be {kind, key}"
      )

      refused(
        owned(~s|owner default: {:team, "Front Desk"}|),
        2,
        ~s|default's key "Front Desk" is not a valid name|
      )
    end

    test "an owner default may name a configured actor's role instead of a key" do
      module =
        compile!(
          owned(
            "owner relation: :held_by, default: {:clerk, config: :approver}, preserve_kind: :clerk"
          )
        )

      [flow] = module.__flows__()
      assert flow.owner.default == %{kind: :clerk, config: :approver}

      refused(
        owned(~s|owner default: {:team, config: "Front Desk"}|),
        2,
        ~s|default's role "Front Desk" is not a valid name|
      )

      refused(
        owned("owner default: {:team, config: :desk, key: :desk}"),
        2,
        "owner default must be {kind, key} or {kind, config: role}"
      )

      # Kept from the run's supervisor inside a span: the configured actor still.
      kept = compile!(owned("owner default: {:clerk, config: :decider, supervisor: false}"))
      [flow] = kept.__flows__()
      assert flow.owner.default == %{kind: :clerk, config: :decider, supervisor: false}

      # Asks the subject's producer, through a relation; the configured actor when none.
      asked = compile!(owned("owner default: {:clerk, config: :decider, producer: :made_by}"))
      [flow] = asked.__flows__()
      assert flow.owner.default == %{kind: :clerk, config: :decider, producer: :made_by}

      refused(
        owned(~s|owner default: {:clerk, config: :decider, producer: "Made by"}|),
        2,
        ~s|default's producer "Made by" is not a valid name|
      )

      refused(
        owned("owner default: {:clerk, config: :decider, supervisor: true}"),
        2,
        "owner default must be {kind, key} or {kind, config: role}"
      )
    end

    test "preserving an assignee kind needs a matching fallback" do
      module =
        compile!(
          owned("owner relation: :held_by, default: {:clerk, :ada}, preserve_kind: :clerk")
        )

      [flow] = module.__flows__()
      assert flow.owner.preserve_kind == :clerk

      refused(
        owned("owner relation: :held_by, default: {:team, :desk}, preserve_kind: :clerk"),
        2,
        "preserve_kind needs a relation and a default of that kind"
      )
    end

    test "preserving several assignee kinds: a list with the fallback's kind among them" do
      module =
        compile!(
          owned(
            "owner relation: :held_by, default: {:clerk, :ada}, preserve_kind: [:clerk, :robot, :desk]"
          )
        )

      [flow] = module.__flows__()
      assert flow.owner.preserve_kind == [:clerk, :robot, :desk]

      for bad <- [
            "[:robot, :desk]",
            "[]",
            "[:clerk, :clerk]",
            ~s|[:clerk, "Robot"]|,
            "[:clerk, nil]"
          ] do
        refused(
          owned("owner relation: :held_by, default: {:clerk, :ada}, preserve_kind: #{bad}"),
          2,
          "preserve_kind needs a relation and a default of that kind"
        )
      end

      refused(
        owned("owner default: {:clerk, :ada}, preserve_kind: [:clerk, :robot]"),
        2,
        "preserve_kind needs a relation and a default of that kind"
      )
    end

    test "an owner with a key it does not know" do
      refused(owned("owner relation: :held_by, fallback: :desk"), 2, "owner knows no fallback")
    end

    test "a subflow without an owner; each open state without one of its own is named too" do
      error =
        refused(
          """
          subflow :f, subject: :t do # no owner
            start :create
            initial :a
            state :a do
              owner default: {:team, :desk}
              wait_for [:editor], on: :choice, reset: false, done: :c
            end
            state :c do
              wait_for [:editor], on: :choice, reset: false, done: :b
            end
            final :b
          end
          """,
          1,
          "subflow f: has no owner; give owner relation: (the assignee) or default:"
        )

      # State c is at fixture line 8, file line 9.
      assert error.description =~ "line 9: subflow f: state c has no owner"
      refute error.description =~ "state a has no owner"
      refute error.description =~ "state b has no owner"
    end

    test "a state that gives its owner twice is ambiguous" do
      refused(
        presented("owner default: {:team, :a}\n    owner relation: :held_by"),
        6,
        "state a: gives its owner twice; a state has exactly one owner"
      )
    end

    test "a subflow that gives its owner twice is ambiguous" do
      refused(
        owned("owner default: {:team, :a}\n  owner relation: :held_by"),
        2,
        "subflow f: owner is given more than once"
      )
    end

    test "a state's own owner is checked as the subflow's is" do
      refused(presented("owner via: :desk"), 5, "state a: owner needs relation:")
    end

    test "a change answer carries a self relation, values and an optional required note" do
      module =
        compile!(
          presented(
            ~s|present expected: "Review", answers: [[key: "f", label: "Reject", note: true, change: %{self: :signed_by, values: %{phase: :dropped, at: "$now"}}]]|
          )
        )

      [flow] = module.__flows__()

      assert [%{key: "f", note: true, change: %{self: :signed_by}}] =
               hd(flow.states).present.answers
    end

    test "a relation answer may fall back to the configured decider" do
      module =
        compile!(
          presented(
            ~s|present expected: "Review", answers: [[key: "s", label: "Suggest", by: :produced_by, fallback: :decider, change: %{values: %{phase: :dropped}}]]|
          )
        )

      [flow] = module.__flows__()
      assert [%{by: :produced_by, fallback: :decider}] = hd(flow.states).present.answers

      for options <- ["fallback: :decider", "by: :produced_by, fallback: :other"] do
        refused(
          presented(
            ~s|present expected: "Review", answers: [[key: "s", label: "Suggest", #{options}, change: %{values: %{phase: :dropped}}]]|
          ),
          5,
          "fallback: :decider"
        )
      end
    end

    test "a change answer may link nobody, but always writes values or adds a line" do
      module =
        compile!(
          presented(
            ~s|present expected: "Review", answers: [[key: "f", label: "Reject", note: true, change: %{values: %{phase: :dropped}}]]|
          )
        )

      [flow] = module.__flows__()

      assert [%{key: "f", change: %{values: %{phase: :dropped}} = change}] =
               hd(flow.states).present.answers

      refute Map.has_key?(change, :self)

      refused(
        presented(
          ~s|present expected: "A", answers: [[key: "f", label: "F", change: %{self: :signed_by, values: %{}}]]|
        ),
        5,
        "or change: %{values:, self:, append:}]"
      )
    end

    test "a final state that has an owner" do
      refused(
        """
        subflow :f, subject: :t do
          start :create
          initial :a
          state :a do
            wait_for [:editor], on: :choice, reset: false, done: :b
          end
          final :b do
            owner default: {:team, :desk}
          end
        end
        """,
        7,
        "state b: is final, so it has no owner"
      )
    end

    test "a state that presents twice" do
      refused(
        presented(~s|present expected: "A"\n    present expected: "B"|),
        6,
        "state a: presents twice"
      )
    end

    test "a present without expected, or with another key" do
      refused(presented(~s|present why: "late"|), 5, "state a: present needs expected: a text")

      refused(
        presented(~s|present expected: "A", note: "x"|),
        5,
        "state a: present knows no note"
      )
    end

    test "a present's To-Do has a title, instructions and the To-Do's own values" do
      assert compile!(
               presented(
                 ~s|present expected: "A", to_do: [title: "Do {title}", instructions: "Why: it waits.", values: [action: :decide]]|
               )
             )

      for bad <- [
            ~s|to_do: [title: "T"]|,
            ~s|to_do: [title: "T", instructions: "I", owner: :ada]|,
            ~s|to_do: [title: "T", instructions: "I", values: [action: [1]]]|
          ] do
        assert_raise CompileError, fn ->
          compile!(presented(~s|present expected: "A", #{bad}|))
        end
      end
    end

    test "a present whose section is not a field and a heading" do
      refused(
        presented(~s|present expected: "A", section: [field: :body]|),
        5,
        "section: must be [field: name, heading: text]"
      )

      # A whole field under a label is a section too; a heading and a label at once is not.
      assert compile!(presented(~s|present expected: "A", section: [field: :body, label: "B"]|))

      error =
        assert_raise CompileError, fn ->
          compile!(
            presented(
              ~s|present expected: "A", section: [field: :body, label: "B", heading: "C"]|
            )
          )
        end

      assert error.line == 6
    end

    test "an answer that sets and removes, or gives a key twice" do
      refused(
        presented(
          ~s|present expected: "A", answers: [[key: "a", label: "A", set: :r, remove: :r]]|
        ),
        5,
        "must be [key:, label:, and set: or remove: a relation, or change: %{values:, self:, append:}]"
      )

      refused(
        presented(
          ~s|present expected: "A", answers: [[key: "a", label: "A", set: :r], [key: "a", label: "B", remove: :r]]|
        ),
        5,
        "present gives answer key a twice"
      )
    end

    test "an answer's help is a text; a delegation words both its choices" do
      assert compile!(
               presented(
                 ~s|present expected: "A", answers: [[key: "a", label: "A", help: "Does A", set: :r]]|
               )
             )

      refused(
        presented(~s|present expected: "A", answers: [[key: "a", label: "A", help: 1, set: :r]]|),
        5,
        "help: a text"
      )

      delegation = fn choices ->
        presented(
          ~s|present expected: "A", answers: [[key: "l", label: "Delegate", hand_over: true, | <>
            ~s|change: %{self: :r, values: %{left: true}}#{choices}]]|
        )
      end

      assert compile!(
               delegation.(
                 ~s|, choices: [change: [label: "The proposer", help: "Decides"], hand_over: [label: "Another person"]]|
               )
             )

      refused(delegation.(""), 5, "with hand_over: true choices:")

      refused(
        delegation.(~s|, choices: [change: [label: "The proposer"]]|),
        5,
        "with hand_over: true choices:"
      )
    end

    test "a final state that presents" do
      refused(
        """
        subflow :f, subject: :t do
          start :create
          initial :a
          state :a do
            wait_for [:editor], on: :choice, reset: false, done: :b
          end
          final :b do
            present expected: "Nothing"
          end
        end
        """,
        7,
        "state b: is final, so nothing is presented to an owner"
      )
    end

    test "a state outside a subflow" do
      refused("state :a do\nend\n", 1, "state belongs inside a subflow")
    end

    test "every mistake is reported, the first at its line" do
      error =
        refused(
          """
          subflow :f, subject: :t do
            start :create
            initial :a
            state :a do
              branch to: :nowhere, when: "entity.done == true"
            end
            state :orphan do
              timer :t, "1d", to: :a
            end
          end
          """,
          4,
          "state a: leads to unknown state nowhere"
        )

      assert error.description =~ "line 8: subflow f: unreachable state orphan"
    end
  end

  # Every problem a task declaration gives, word for word and in order, and the
  # declarations it accepts ([]): each case a kind, the changes to a valid task's options
  # and the problems.
  describe "a task declaration's problems" do
    test "its options, kind, role, profile and cost class" do
      assert_task_problems([
        {:author, [], []},
        {:diagnose, [], []},
        {:author, [field: ":outcome"], []},
        {:author, [slot: ~s("s1"), lane: ":x"], ["task author: knows no slot, lane"]},
        {:ship, [], ["task ship: kind must be one of plan, author, review, fix, diagnose"]},
        {:author, [role: ":tester"],
         ["task author: role: must be one of architect, developer, investigator"]},
        {:author, [role: nil],
         ["task author: role: must be one of architect, developer, investigator"]},
        {:author, [profile: ":light_work"],
         ["task author: profile: must be one of deep_coding, independent_review, deep_coding_max"]},
        {:author, [profile: nil],
         ["task author: profile: must be one of deep_coding, independent_review, deep_coding_max"]},
        {:author, [cost_class: ":high"], []},
        {:author, [cost_class: ":free"],
         ["task author: cost_class: must be one of low, standard, high"]},
        {:author, [cost_class: "nil"],
         ["task author: cost_class: must be one of low, standard, high"]}
      ])
    end

    test "its input" do
      shape =
        "input: must be [repository: name, base: ref]; a task never names a path on the " <>
          "machinery's machine"

      url =
        "input: repository and base are a Code repository's name and a reference, never a URL"

      latest = ~s([repository: "example.invalid/r", result: :latest])
      update = ~s([repository: "example.invalid/r", base: "develop", update: :pr])

      assert_task_problems([
        {:author, [input: nil], ["task author: " <> shape]},
        {:author, [input: ~s([folder: "/w", base: "develop"])], ["task author: " <> shape]},
        {:author, [input: ~s([repository: "https://example.invalid/r.git", base: "develop"])],
         ["task author: " <> url]},
        {:author, [input: latest],
         ["task author: input: only a review or fix starts from the latest result"]},
        {:review, [input: latest],
         ["task review can give changes_required, which no branch takes"]},
        {:review, [input: update],
         ["task review: input: only a review or fix starts from the latest result"]},
        {:fix, [input: update], []},
        {:fix,
         [input: ~s([repository: "git@example.invalid:o/r.git", base: "develop", update: :pr])],
         ["task fix: " <> url]}
      ])
    end

    test "its check, instructions, fields, records and machinery" do
      check = "task author: check: must be a command, a list of texts"
      fields = "task author: fields: must be a list of the subject's fields"
      parents = "task author: parents: must be a list of the parents' fields"
      children = "task author: children: must be a list of the fields of the facts under it"
      records = "task author: records: must be [kind: text, relation: text]"
      machinery = "task author: machinery: must be the kind of its assignee"

      assert_task_problems([
        {:author, [check: nil], []},
        {:author, [check: "[]"], [check]},
        {:author, [check: ~s("bin/check")], [check]},
        {:author, [check: ~s(["bin/check", " "])], [check]},
        {:author, [instructions: nil], ["task author: instructions: must be a text"]},
        {:author, [instructions: ~s(" ")], ["task author: instructions: must be a text"]},
        {:author, [fields: "[:title]", parents: "[:owner]", children: "[:step]"], []},
        {:author, [fields: ~s([:title, "body"])], [fields]},
        {:author, [fields: ":title"], [fields]},
        {:author, [parents: ~s([:owner, "x"])], [parents]},
        {:author, [parents: ":owner"], [parents]},
        {:author, [children: ~s([:step, "x"])], [children]},
        {:author, [children: ":step"], [children]},
        {:author, [records: nil], [records]},
        {:author, [records: ~s("task")], [records]},
        {:author, [records: ~s([kind: "task"])], [records]},
        {:author, [records: ~s([kind: "", relation: "task_of"])], [records]},
        {:author, [records: ~s([kind: "task", relation: "task_of", extra: "x"])], [records]},
        {:author, [machinery: nil], [machinery]},
        {:author, [machinery: ~s("")], [machinery]},
        {:author, [machinery: ":machinery"], [machinery]}
      ])
    end

    test "what it creates, notes and writes" do
      creates =
        "task author: creates: must be [kind: kind, file: text], with fields: [field], " <>
          "values: [field: value], order: field and discard: true"

      note = "task author: note: must be [field: field, heading: text]"
      writes = "task author: writes: must be [field: field, file: text]"
      page = ~s(kind: :page, file: "pages.json")

      assert_task_problems([
        {:author,
         [
           creates:
             "[#{page}, fields: [:title], values: [state: :draft], order: :rank, " <>
               "discard: true, identity: :proposal_id]"
         ], []},
        {:author, [creates: @creates], []},
        {:author, [creates: "[kind: :page]"], [creates]},
        {:author, [creates: ~s([kind: "page", file: "pages.json"])], [creates]},
        {:author, [creates: "[#{page}, size: 2]"], [creates]},
        {:author, [creates: ~s([#{page}, fields: [:title, "x"]])], [creates]},
        {:author, [creates: "[#{page}, values: :draft]"], [creates]},
        {:author, [creates: ~s([#{page}, order: "rank"])], [creates]},
        {:author, [creates: "[#{page}, identity: true]"], [creates]},
        {:author, [creates: ~s([#{page}, identity: "id"])], [creates]},
        {:author, [creates: "[#{page}, discard: false]"], [creates]},
        {:author, [creates: ~s("pages.json")], [creates]},
        {:author, [note: ~s([field: :notes, heading: "Notes"])], []},
        {:author, [note: "[field: :notes]"], [note]},
        {:author, [note: ~s([field: "notes", heading: "Notes"])], [note]},
        {:author, [note: ~s([field: :notes, heading: ""])], [note]},
        {:author, [note: ~s("notes")], [note]},
        {:author, [writes: @writes], []},
        {:author, [writes: "[field: :plan]"], [writes]},
        {:author, [writes: ~s([field: "plan", file: "plan.md"])], [writes]},
        {:author, [writes: ~s([field: :plan, file: " "])], [writes]},
        {:author, [writes: ~s("plan.md")], [writes]},
        {:author, [creates: @creates, writes: @writes],
         ["task author: creates: and writes: exclude each other"]},
        {:author, [creates: "[kind: :page]", writes: "[field: :plan]"],
         [creates, writes, "task author: creates: and writes: exclude each other"]}
      ])
    end

    test "what it asks" do
      asks = "task author: asks: must be [field: field, file: text]"
      beside = "task author: asks: goes beside creates: or writes:, what it asks instead of"
      own = "task author: asks: names a file of its own, not its proposal's"
      questions = ~s([field: :questions, file: "questions.md"])

      assert_task_problems([
        {:author, [creates: @creates, asks: questions, on: @asked], []},
        {:author, [writes: @writes, asks: questions, on: @asked], []},
        {:author, [asks: questions, on: @asked], [beside]},
        {:author, [asks: questions],
         [beside, "task author can give asked, which no branch takes"]},
        {:author, [creates: @creates, asks: "[field: :questions]", on: @asked], [asks]},
        {:author, [creates: @creates, asks: ~s([field: nil, file: "q.md"]), on: @asked], [asks]},
        {:author, [creates: @creates, asks: ~s([field: "q", file: "q.md"]), on: @asked], [asks]},
        {:author, [creates: @creates, asks: ~s("questions.md"), on: @asked], [asks]},
        {:author,
         [creates: @creates, asks: ~s([field: :questions, file: "pages.json"]), on: @asked],
         [own]},
        {:author, [writes: @writes, asks: ~s([field: :questions, file: "plan.md"]), on: @asked],
         [own]}
      ])
    end

    test "its snapshot" do
      snapshot = "task author: snapshot: must be [field: field, into: field, known: field]"
      beside = "task author: snapshot: goes beside creates: or writes:"
      identity = "task author: snapshot: creates: requires identity:"
      field = "task author: snapshot: field must be included in fields:"

      assert_task_problems([
        {:author, [creates: @proposes, fields: "[:s]", snapshot: @snapshot], []},
        {:author, [writes: @writes, fields: "[:s]", snapshot: @snapshot], []},
        {:author, [creates: @proposes, snapshot: @snapshot], []},
        {:author, [snapshot: @snapshot], [beside]},
        {:author, [creates: @creates, snapshot: @snapshot], [identity]},
        {:author, [creates: @proposes, fields: "[:title]", snapshot: @snapshot], [field]},
        {:author, [creates: @proposes, fields: "[:s]", snapshot: "[field: :s]"], [snapshot]},
        {:author,
         [creates: @proposes, fields: "[:s]", snapshot: "[field: :s, into: true, known: :k]"],
         [snapshot]},
        {:author,
         [creates: @proposes, fields: "[:s]", snapshot: "[field: :s, into: nil, known: :k]"],
         [snapshot]},
        {:author,
         [creates: @proposes, fields: "[:s]", snapshot: ~s([field: :s, into: "d", known: :k])],
         [snapshot]},
        {:author, [snapshot: ~s("s")], [snapshot, beside]},
        {:author, [snapshot: "[field: :s]"], [snapshot, beside]},
        {:author, [creates: @creates, fields: "[:s]", snapshot: "[field: :s]"],
         [snapshot, identity]}
      ])
    end

    test "its follow-ups, findings, failure and read_first" do
      assert_task_problems([
        {:author, [follow_ups: ":task"], []},
        {:author, [follow_ups: ~s("task")], ["task author: follow_ups: must be a kind"]},
        {:author, [findings: ":findings"],
         ["task author: findings: is a field of the subject, for a fix only"]},
        {:fix, [findings: ":findings"], []},
        {:fix, [findings: ~s("findings")],
         ["task fix: findings: is a field of the subject, for a fix only"]},
        {:author, [failure: ":task_failure"], []},
        {:author, [failure: ~s("task_failure")],
         ["task author: failure: is a field of the subject"]},
        {:author, [read_first: "true"], []},
        {:author, [read_first: "false"], ["task author: read_first: is true or left out"]},
        {:author, [read_first: ~s("yes")], ["task author: read_first: is true or left out"]}
      ])
    end

    test "all at once, in the order given" do
      assert_task_problems([
        {:author,
         [
           role: nil,
           profile: nil,
           input: nil,
           check: nil,
           instructions: nil,
           records: nil,
           machinery: nil
         ],
         [
           "task author: role: must be one of architect, developer, investigator",
           "task author: profile: must be one of deep_coding, independent_review, deep_coding_max",
           "task author: input: must be [repository: name, base: ref]; a task never names a " <>
             "path on the machinery's machine",
           "task author: instructions: must be a text",
           "task author: records: must be [kind: text, relation: text]",
           "task author: machinery: must be the kind of its assignee"
         ]},
        {:ship,
         [
           slot: "1",
           role: ":x",
           profile: ":x",
           cost_class: ":x",
           input: nil,
           check: "[]",
           instructions: ~s(""),
           fields: ~s(["b"]),
           parents: ":x",
           children: ":x",
           records: nil,
           creates: ~s([kind: :page, file: "same.md"]),
           note: ":x",
           writes: ~s([field: :w, file: "w.md"]),
           asks: ~s([field: :q, file: "same.md"]),
           snapshot: "[field: :s]",
           follow_ups: ~s("x"),
           findings: ":f",
           failure: ~s("x"),
           read_first: "false",
           machinery: ~s(""),
           on: @asked
         ],
         [
           "task ship: knows no slot",
           "task ship: kind must be one of plan, author, review, fix, diagnose",
           "task ship: role: must be one of architect, developer, investigator",
           "task ship: profile: must be one of deep_coding, independent_review, deep_coding_max",
           "task ship: cost_class: must be one of low, standard, high",
           "task ship: input: must be [repository: name, base: ref]; a task never names a " <>
             "path on the machinery's machine",
           "task ship: check: must be a command, a list of texts",
           "task ship: instructions: must be a text",
           "task ship: fields: must be a list of the subject's fields",
           "task ship: parents: must be a list of the parents' fields",
           "task ship: children: must be a list of the fields of the facts under it",
           "task ship: records: must be [kind: text, relation: text]",
           "task ship: note: must be [field: field, heading: text]",
           "task ship: creates: and writes: exclude each other",
           "task ship: asks: names a file of its own, not its proposal's",
           "task ship: snapshot: must be [field: field, into: field, known: field]",
           "task ship: snapshot: creates: requires identity:",
           "task ship: snapshot: field must be included in fields:",
           "task ship: follow_ups: must be a kind",
           "task ship: findings: is a field of the subject, for a fix only",
           "task ship: failure: is a field of the subject",
           "task ship: read_first: is true or left out",
           "task ship: machinery: must be the kind of its assignee"
         ]},
        {:author,
         [
           asks: "[field: :q]",
           snapshot: "[field: :s, into: :i, known: :k]",
           fields: "[:t]",
           note: "[]",
           on: @asked
         ],
         [
           "task author: note: must be [field: field, heading: text]",
           "task author: asks: must be [field: field, file: text]",
           "task author: asks: goes beside creates: or writes:, what it asks instead of",
           "task author: snapshot: goes beside creates: or writes:",
           "task author: snapshot: field must be included in fields:"
         ]}
      ])
    end
  end

  defp state(name), do: Enum.find(hd(Example.__flows__()).states, &(&1.name == name))
  defp branches(state), do: Enum.map(state.branches, &{&1.to, &1.roles, &1.when})

  # A sound subflow with the owner line at line 2.
  defp owned(owner) do
    """
    subflow :f, subject: :t do # its owner is below
      #{owner}
      start :create
      initial :a
      state :a do
        wait_for [:editor], on: :choice, reset: false, done: :b
      end
      final :b
    end
    """
  end

  # A sound subflow whose state a holds `present`, from line 5.
  defp presented(present) do
    """
    subflow :f, subject: :t do
      start :create
      initial :a
      state :a do
        #{present}
        wait_for [:editor], on: :choice, reset: false, done: :b
      end
      final :b
    end
    """
  end

  defp gated(states) do
    """
    subflow :f, subject: :t do
      run_as "system:x"
      start :create
      initial :a
    #{states}end
    """
  end

  # A gate fixture: a valid gate's options as source, one of them changed or (nil) dropped.
  defp gate_source(base, changes \\ []) do
    opts =
      Enum.reduce(changes, base, fn
        {k, nil}, acc -> Keyword.delete(acc, k)
        {k, v}, acc -> Keyword.put(acc, k, v)
      end)

    "defgate :g,\n" <> Enum.map_join(opts, ",\n", fn {k, v} -> "  #{k}: #{v}" end) <> "\n"
  end

  # A task in state a of a subflow f, with `extra` options first (each ends with a comma)
  # and its result mapping.
  defp task_source(extra, on \\ "on: [completed: :b, check_failed: :c, stuck: :c, abandoned: :c]") do
    input = ~s(input: [repository: "example.invalid/r", base: "develop"],)
    input = if extra =~ "input:", do: "", else: input

    """
    subflow :f, subject: :t do
      run_as "system:x"
      start :create
      initial :a
      state :a do
        task :author, #{extra} role: :developer, profile: :deep_coding, #{input} check: ["bin/check"], instructions: "Do it.", records: [kind: "task", relation: "task_of"], machinery: "machinery", #{on}
      end
      final :b
      final :c
    end
    """
    |> then(
      &if(extra =~ "profile:", do: String.replace(&1, "profile: :deep_coding, ", ""), else: &1)
    )
  end

  defp assert_task_problems(cases) do
    for {kind, changes, problems} <- cases,
        do: assert(task_problems(kind, changes) == problems, inspect({kind, changes}))
  end

  # The problems a task of `kind` in state a, with a valid task's options and `changes`
  # (a source text each; nil drops the option), is refused with, in order and each without
  # its "state a: "; [] when it compiles.
  defp task_problems(kind, changes) do
    opts =
      Enum.reduce(changes, @task, fn
        {k, nil}, acc -> Keyword.delete(acc, k)
        {k, v}, acc -> Keyword.delete(acc, k) ++ [{k, v}]
      end)

    compile!("""
    subflow :f, subject: :t do
      run_as "system:x"
      start :create
      initial :a
      state :a do
        task #{inspect(kind)}, #{Enum.map_join(opts, ", ", fn {k, v} -> "#{k}: #{v}" end)}
      end
      final :b
      final :c
    end
    """)

    []
  rescue
    error in CompileError ->
      assert error.line == 7, error.description

      for problem <- String.split(error.description, "\n  line 7: "),
          do: String.replace_prefix(problem, "state a: ", "")
  end

  # The change breaks exactly the one rule the message names.
  defp refused_gate(base, changes, message) do
    error = refused(gate_source(base, changes), 1, message)
    refute error.description =~ "\n  line ", "more than one problem: #{error.description}"
  end

  # The body sits at line 1 of the fixture file; `use` is on the same line as defmodule.
  # Every fixture subflow gets an owner on its subflow line, so its other lines keep
  # their numbers; one that names its own owner, or none, ends that line with a comment.
  defp compile!(body) do
    body =
      String.replace(body, ~r/^(\s*subflow .* do)$/m, "\\1 owner default: {:team, :desk}",
        global: false
      )

    module = :"Elixir.RelaDSL.Fixture#{System.unique_integer([:positive])}"
    file = "fixture_#{System.unique_integer([:positive])}.ex"

    src =
      "defmodule #{inspect(module)} do use RelaDSL.Schema, " <>
        "gates: RelaDSL.Example.Gates\n#{body}end\n"

    [{^module, _}] = Code.compile_string(src, file)
    module
  end

  # Refused at fixture line `line`, whatever its text says.
  defp refused_at(body, line) do
    error = assert_raise CompileError, fn -> compile!(body) end
    assert error.file =~ ~r/fixture_\d+\.ex$/
    assert error.line == line + 1, "expected line #{line + 1}, got #{error.line}"
    error
  end

  defp refused(body, line, message) do
    error = assert_raise CompileError, fn -> compile!(body) end
    assert error.description =~ message
    assert error.file =~ ~r/fixture_\d+\.ex$/
    # Fixture line N is file line N + 1 (the defmodule line comes first).
    assert error.line == line + 1,
           "expected line #{line + 1}, got #{error.line}: #{error.description}"

    error
  end
end
