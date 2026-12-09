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
  defp accept(fact, links, writer),
    do:
      write(
        fact,
        links,
        writer,
        %{"status" => "accepted", "decided_at" => "2026-12-09T12:00:00Z"},
        %{"decided_by" => [writer]}
      )

  # Facts' check of `writer` writing `values` and `write_links` on it.
  defp write(fact, links, writer, values, write_links) do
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
      %{"op" => "change", "key" => @key, "values" => values, "links" => write_links},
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

    # A forward a later move replaced (another sender) no longer hands it over; nor one
    # that names the proposer as its own forwarder.
    assert {:refuse, _} = accept(fact, held("pat", "bob", "ada"), "pat")
    assert {:refuse, _} = accept(fact, held("pat", "pat", "pat"), "pat")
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

  test "nobody records a delegation any more: not its proposer, not its decider" do
    back = held("pat", "ada", nil)

    # The proposer cannot leave it to themselves, nor the decider set the gate's
    # `delegated` evidence (which would let an agent decide).
    for writer <- ["pat", "ada"] do
      assert {:refuse, _} = write(decision(), back, writer, %{}, %{"delegated_by" => [writer]})
    end

    # A delegation that names the proposer themselves hands them nothing.
    assert {:refuse, _} = accept(decision(%{"delegated_by" => ["pat"]}), back, "pat")
  end

  test "decided_by is taken only by deciding: no claim kept after a forward ends" do
    forwarded = held("pat", "ada", "ada")

    # Linking oneself without deciding is refused, even while it is forwarded to them.
    assert {:refuse, _} = write(decision(), forwarded, "pat", %{}, %{"decided_by" => ["pat"]})

    # Had they linked themselves then, deciding after the forward ended is refused: every
    # write that decides is checked, not only one that newly links them.
    claimed = decision(%{"decided_by" => ["pat"]})
    assert :ok = accept(claimed, forwarded, "pat")
    assert {:refuse, reasons} = accept(claimed, held("pat", "bob", nil), "pat")
    assert @refusal in reasons

    # A link someone took without deciding does not block its decider's Accept.
    squatted = decision(%{"decided_by" => ["bob"]})
    assert :ok = accept(squatted, held("ada", "pat", nil), "ada")
  end
end

defmodule Model.SenderGuardTest do
  @moduledoc """
  Who moved an Assignment (`sent_by`) and who forwarded it on purpose (`forwarded_by`)
  are never forged: Facts takes them only from its holder naming themselves as they move
  it away, from Flow, or from the migration.
  """
  use ExUnit.Case, async: true

  @key "AS-D-hand"
  @kinds %{"ada" => "person", "bob" => "person", "pat" => "person"}

  defp write(stored, links, by) do
    lookup = %{
      "current" => fn -> %{"values" => %{}, "links" => stored} end,
      "fact" => fn of, key ->
        if @kinds[key] == of, do: %{key: key, properties: %{}, links: %{}}
      end,
      "list" => fn _ -> {:ok, []} end,
      "incoming" => fn _, _, _ -> [] end,
      "fingerprint" => &AtlasBus.SubjectFingerprint.of/2
    }

    change = %{"op" => "change", "key" => @key, "values" => %{}, "links" => links}
    [own | _] = Model.AtlasEyra.with_change("assignment", change, lookup)
    {Model.AtlasEyra.check("assignment", own, %{"by" => by}, lookup), own["links"]}
  end

  # Sent back to its proposer by its decider.
  @back %{"assigned_to" => ["pat"], "sent_by" => ["ada"], "forwarded_by" => []}

  test "its proposer cannot forge a forward to themselves" do
    for links <- [
          %{"forwarded_by" => ["ada"]},
          %{"forwarded_by" => ["ada"], "sent_by" => ["ada"]},
          %{"forwarded_by" => ["pat"], "sent_by" => ["pat"]},
          %{"assigned_to" => ["pat"], "forwarded_by" => ["ada"], "sent_by" => ["ada"]}
        ] do
      assert {{:refuse, _}, _} = write(@back, links, "pat"), inspect(links)
    end

    # Moving it by hand without naming a sender clears both: nothing left to decide by.
    assert {:ok, links} = write(@back, %{"assigned_to" => ["bob"]}, "pat")
    assert links["sent_by"] == [] and links["forwarded_by"] == []
  end

  test "its holder's real Forward and Back are stored" do
    held = %{"assigned_to" => ["ada"], "sent_by" => ["pat"]}

    assert {:ok, _} =
             write(
               held,
               %{"assigned_to" => ["pat"], "sent_by" => ["ada"], "forwarded_by" => ["ada"]},
               "ada"
             )

    assert {:ok, _} =
             write(
               held,
               %{"assigned_to" => ["pat"], "sent_by" => ["ada"], "forwarded_by" => []},
               "ada"
             )

    # Not its holder: no sender of its own.
    assert {{:refuse, _}, _} =
             write(held, %{"assigned_to" => ["pat"], "sent_by" => ["bob"]}, "bob")
  end

  test "Flow's moves still name their sender" do
    assert {:ok, _} =
             write(@back, %{"assigned_to" => ["ada"], "sent_by" => ["pat"]}, "flow")
  end

  test "nobody re-sends someone else's forward with a move" do
    forwarded = %{"assigned_to" => ["bob"], "sent_by" => ["ada"], "forwarded_by" => ["ada"]}

    for {links, by} <- [
          {%{"assigned_to" => ["pat"], "sent_by" => ["ada"], "forwarded_by" => ["ada"]}, "pat"},
          {%{"assigned_to" => ["pat"], "forwarded_by" => ["ada"]}, "pat"},
          # not even its holder: they name only themselves
          {%{"assigned_to" => ["pat"], "sent_by" => ["ada"], "forwarded_by" => ["ada"]}, "bob"}
        ] do
      assert {{:refuse, _}, _} = write(forwarded, links, by), inspect({links, by})
    end
  end
end
