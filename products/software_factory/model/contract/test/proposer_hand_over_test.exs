defmodule Model.ProposerHandOverTest do
  @moduledoc """
  Who finishes a proposal's Decide step depends on how its holder got it (part 2 of the
  Inbox design): sent back to its proposer with a reason, they improve it and send it on,
  never decide it; forwarded to them on purpose (Forward…, `forwarded_by` as its sender),
  they may. Control offers it so, and Facts enforces it on `decided_by`.
  """
  use ExUnit.Case, async: true

  @key "D-hand"
  @assignment "AS-D-hand"
  @kinds %{"ada" => "person", "bob" => "person", "pat" => "person"}

  defp decision(links \\ %{}) do
    %{
      "key" => @key,
      "values" => %{
        "title" => "Keep it",
        "decision" => "Keep it as it is",
        "status" => "proposed",
        "category" => "technical",
        "scope" => "platform",
        "reversibility" => "two_way",
        "force" => "guideline"
      },
      "links" => Map.merge(%{"proposed_by" => ["pat"], "assignment" => [@assignment]}, links)
    }
  end

  # Its Assignment: held by `holder`, sent by `sender`, forwarded on purpose by `forwarded`.
  defp held(holder, sender, forwarded) do
    %{
      "assigned_to" => [holder],
      "sent_by" => List.wrap(sender),
      "forwarded_by" => List.wrap(forwarded)
    }
  end

  defp item(fact, links) do
    decide = Enum.find(Model.AtlasEyra.subflows(:test), &(&1.name() == "decide"))

    presentation =
      decide.present("for_person", fact["values"])
      |> Map.merge(%{"owner" => links["assigned_to"], "actionable" => true})

    %{
      "fact" => fact,
      "parts" => %{"assignment" => %{"links" => links, "presentation" => presentation}}
    }
  end

  defp viewer(key), do: %{key: key, kind: "person"}

  # Facts' check of `writer` accepting it, its Assignment linked as `links`.
  defp accept(fact, links, writer) do
    lookup = %{
      "current" => fn -> fact end,
      "fact" => fn
        "assignment", @assignment -> %{key: @assignment, properties: %{}, links: links}
        of, key -> if @kinds[key] == of, do: %{key: key, properties: %{}, links: %{}}
      end,
      "list" => fn _ -> {:ok, []} end,
      "incoming" => fn _, _, _ -> [] end,
      "fingerprint" => &AtlasBus.SubjectFingerprint.of/2
    }

    Model.AtlasEyra.check(
      "decision",
      %{
        "op" => "change",
        "key" => @key,
        "values" => %{"status" => "accepted", "decided_at" => "2026-12-09T12:00:00Z"},
        "links" => %{"decided_by" => [writer]}
      },
      %{"by" => writer},
      lookup
    )
  end

  @refusal "its proposer decides it only once it is forwarded to them; sent back to them, they improve it and send it on"

  test "sent back to its proposer with a reason, they may not finish it" do
    fact = decision()
    links = held("pat", "ada", nil)
    item = item(fact, links)

    todo = Model.AtlasEyra.todo("decision", fact, item["parts"], viewer("pat"))
    assert todo.answers == []
    assert todo.instructions =~ "sent back to them, they improve it and send it on"
    assert {:refuse, _} = Model.AtlasEyra.answer("decision", "a", item, viewer("pat"))

    assert {:refuse, reasons} = accept(fact, links, "pat")
    assert @refusal in reasons
  end

  test "forwarded to its proposer on purpose, they may finish it" do
    fact = decision()
    links = held("pat", "ada", "ada")
    item = item(fact, links)

    todo = Model.AtlasEyra.todo("decision", fact, item["parts"], viewer("pat"))
    assert "a" in Enum.map(todo.answers, & &1.key)
    assert {:write, _} = Model.AtlasEyra.answer("decision", "a", item, viewer("pat"))
    assert :ok = accept(fact, links, "pat")

    # A forward a later move replaced (another sender) no longer hands it over.
    assert {:refuse, _} = accept(fact, held("pat", "bob", "ada"), "pat")
  end

  test "forwarded to another person, that holder may finish it; its decider still may" do
    fact = decision()
    links = held("bob", "ada", "ada")
    item = item(fact, links)

    assert {:write, _} = Model.AtlasEyra.answer("decision", "a", item, viewer("bob"))
    assert :ok = accept(fact, links, "bob")

    decider = held("ada", "pat", nil)

    assert {:write, _} =
             Model.AtlasEyra.answer("decision", "a", item(fact, decider), viewer("ada"))

    assert :ok = accept(fact, decider, "ada")
  end

  test "left to its proposer by the old delegation, they still decide on its behalf" do
    fact = decision(%{"delegated_by" => ["ada"]})
    assert :ok = accept(fact, held("pat", "ada", nil), "pat")
  end
end
