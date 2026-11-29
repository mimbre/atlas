defmodule AtlasFacts.Inbox do
  @moduledoc """
  Private Rela-backed work inbox state. Calls must be serialized by the Facts owner;
  `person` must come from an already verified session, never a client assertion.
  Reconciliation takes a complete, successfully computed membership snapshot. It is
  not a transaction: an interruption or backend failure can leave a partial capture.
  A baseline records when membership was observed, not when it originally arrived.
  """
  alias AtlasFacts.Rela

  @occurrences "inbox_occurrences"
  @receipts "inbox_receipts"
  @kinds ~w(inbox_occurrence inbox_receipt)

  def private_kind?(kind), do: kind in @kinds

  @doc "Reconcile a complete snapshot of {scope, subject kind, subject key, person or nil}."
  def reconcile(rela, members, origin)
      when is_list(members) and origin in ["baseline", "transition"] do
    if Enum.all?(members, &valid_member?/1) do
      with {:ok, facts} <- Rela.list(rela, @occurrences) do
        environment = AtlasBus.environment()

        active =
          Enum.filter(
            facts,
            &(&1.properties["environment"] == environment and &1.properties["active"] == true)
          )

        wanted = MapSet.new(members)
        existing = MapSet.new(active, &member/1)
        now = timestamp()

        with :ok <- close_missing(rela, active, wanted, now),
             :ok <-
               start_missing(rela, MapSet.difference(wanted, existing), environment, origin, now) do
          {:ok, if(MapSet.equal?(wanted, existing), do: :unchanged, else: :changed)}
        end
      end
    else
      {:error, :invalid_snapshot}
    end
  end

  def reconcile(_, _, _), do: {:error, :invalid_snapshot}

  @doc "Return shared Open and this verified person's active occurrences with read state."
  def active(rela, person) when is_binary(person) and person != "" do
    environment = AtlasBus.environment()

    with {:ok, occurrences} <- Rela.list(rela, @occurrences),
         {:ok, receipts} <- Rela.list(rela, @receipts) do
      read =
        receipts
        |> Enum.filter(
          &(&1.properties["environment"] == environment and &1.properties["person"] == person)
        )
        |> MapSet.new(& &1.properties["occurrence"])

      {:ok,
       for(
         fact <- occurrences,
         visible?(fact.properties, environment, person),
         fact.properties["active"] == true,
         do:
           fact.properties
           |> Map.put("key", fact.key)
           |> Map.put("read", MapSet.member?(read, fact.key))
       )}
    end
  end

  def active(_, _), do: {:error, :invalid_person}
  @doc "Preflight a subject-fenced mark or an exact replay of an existing receipt."
  def markable(rela, person, kind, subject, occurrence) do
    environment = AtlasBus.environment()

    with :ok <- valid_arguments([person, kind, subject, occurrence]),
         {:ok, fact} <- Rela.get(rela, @occurrences, occurrence),
         true <- visible?(fact.properties, environment, person),
         true <-
           fact.properties["subject_kind"] == kind and fact.properties["subject_key"] == subject do
      markable_occurrence(rela, fact, environment, person, occurrence)
    else
      false -> {:error, :forbidden}
      error -> error
    end
  end

  defp markable_occurrence(
         _rela,
         %{properties: %{"active" => true}},
         _environment,
         _person,
         _occurrence
       ),
       do: :ok

  defp markable_occurrence(rela, _fact, environment, person, occurrence) do
    with {:ok, existing} <-
           Rela.get(rela, @receipts, receipt_key(environment, person, occurrence)),
         {:ok, _} <- receipt(existing, environment, person, occurrence) do
      :ok
    else
      {:error, :not_found} -> {:error, :stale_occurrence}
      error -> error
    end
  end

  @doc "Mark an occurrence read for the verified person; retrying preserves its first timestamp."
  def mark(rela, person, occurrence) do
    environment = AtlasBus.environment()

    with :ok <- valid_arguments([person, occurrence]),
         {:ok, fact} <- Rela.get(rela, @occurrences, occurrence),
         true <- visible?(fact.properties, environment, person) do
      mark_receipt(rela, fact, environment, person, occurrence)
    else
      false -> {:error, :forbidden}
      error -> error
    end
  end

  defp mark_receipt(rela, fact, environment, person, occurrence) do
    key = receipt_key(environment, person, occurrence)

    case Rela.get(rela, @receipts, key) do
      {:ok, stored} -> receipt(stored, environment, person, occurrence)
      {:error, :not_found} -> create_receipt(rela, fact, key, environment, person, occurrence)
      error -> error
    end
  end

  defp create_receipt(
         rela,
         %{properties: %{"active" => true}},
         key,
         environment,
         person,
         occurrence
       ) do
    properties = %{
      "environment" => environment,
      "person" => person,
      "occurrence" => occurrence,
      "read_at" => timestamp()
    }

    case Rela.create(rela, @receipts, key, properties, %{}) do
      {:ok, []} ->
        {:ok, Map.put(properties, "key", key)}

      {:error, :exists} ->
        with {:ok, stored} <- Rela.get(rela, @receipts, key),
             do: receipt(stored, environment, person, occurrence)

      {:ok, warnings} ->
        {:error, {:stored_with_warnings, warnings}}

      error ->
        error
    end
  end

  defp create_receipt(_, _, _, _, _, _), do: {:error, :stale_occurrence}

  defp valid_arguments(values) do
    if Enum.all?(values, &(is_binary(&1) and &1 != "")),
      do: :ok,
      else: {:error, :invalid_operation}
  end

  defp receipt_key(environment, person, occurrence),
    do:
      "IR-" <>
        (:crypto.hash(:sha256, JSON.encode!([environment, person, occurrence]))
         |> Base.encode16(case: :lower))

  defp receipt(fact, environment, person, occurrence) do
    if Map.take(fact.properties, ~w(environment person occurrence)) ==
         %{"environment" => environment, "person" => person, "occurrence" => occurrence} do
      {:ok, Map.put(fact.properties, "key", fact.key)}
    else
      {:error, :identity_conflict}
    end
  end

  defp valid_member?({"open", kind, key, nil}), do: nonempty?(kind) and nonempty?(key)

  defp valid_member?({scope, kind, key, person}) when scope in ["assigned", "supervised"],
    do: nonempty?(kind) and nonempty?(key) and nonempty?(person)

  defp valid_member?(_), do: false
  defp nonempty?(value), do: is_binary(value) and String.trim(value) != ""

  defp member(fact) do
    p = fact.properties
    {p["scope"], p["subject_kind"], p["subject_key"], p["person"]}
  end

  defp visible?(p, environment, person) do
    p["environment"] == environment and
      ((p["scope"] == "open" and is_nil(p["person"])) or
         (p["scope"] in ["assigned", "supervised"] and p["person"] == person))
  end

  defp close_missing(rela, active, wanted, now) do
    Enum.reduce_while(active, :ok, fn fact, :ok ->
      if MapSet.member?(wanted, member(fact)) do
        {:cont, :ok}
      else
        close_one(rela, fact, now)
      end
    end)
  end

  defp close_one(rela, fact, now) do
    case Rela.change(
           rela,
           @occurrences,
           fact.key,
           %{"active" => false, "closed_at" => now},
           fact.version,
           %{}
         ) do
      {:ok, []} -> {:cont, :ok}
      {:ok, warnings} -> {:halt, {:error, {:stored_with_warnings, warnings}}}
      error -> {:halt, error}
    end
  end

  defp start_missing(rela, members, environment, origin, now) do
    Enum.reduce_while(members, :ok, fn {scope, kind, key, person}, :ok ->
      id = "IO-" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

      properties = %{
        "environment" => environment,
        "scope" => scope,
        "subject_kind" => kind,
        "subject_key" => key,
        "started_at" => now,
        "origin" => origin,
        "active" => true
      }

      properties = if person, do: Map.put(properties, "person", person), else: properties

      case Rela.create(rela, @occurrences, id, properties, %{}) do
        {:ok, []} -> {:cont, :ok}
        {:ok, warnings} -> {:halt, {:error, {:stored_with_warnings, warnings}}}
        error -> {:halt, error}
      end
    end)
  end

  defp timestamp, do: DateTime.utc_now() |> DateTime.to_iso8601()
end
