defmodule AtlasControl.InboxMembership do
  @moduledoc """
  Membership of the work screens, independent of a client session. The caller supplies
  coherent Facts reads and persists successful snapshots; a failed read is not an empty
  screen. Separate reads can observe different Facts positions, and reconciliation can
  miss transitions between snapshots. Profiles with assignments but no supervision
  relation cannot identify human kinds and return `:missing_person_kind`.
  """

  alias AtlasControl.Pages

  @doc "Build the Control catalog for the configured model."
  def catalog(model), do: AtlasControl.Model.catalog(model)

  @doc """
  Return `{:ok, [{scope, kind, key, person}]}` or `{:error, reason}`. Open is shared
  (`person` is nil); assigned and supervised belong to the person. `read` accepts the
  same list of reads as `Pages.reads/2` and returns `{:ok, answers}` or `{:error, reason}`.
  Session-local pending marks are deliberately not included.
  """
  def snapshot(catalog, read) do
    with {:ok, human_kinds} <- human_kinds(catalog),
         {:ok, assigned_targets} <- person_kinds(catalog, Pages.assigned_rule(catalog)),
         {:ok, supervised_targets} <- person_kinds(catalog, Pages.supervised_rule(catalog)),
         assigned_kinds = Enum.filter(assigned_targets, &(&1 in human_kinds)),
         supervised_kinds = Enum.filter(supervised_targets, &(&1 in human_kinds)),
         kinds = Enum.uniq(assigned_kinds ++ supervised_kinds),
         {:ok, people} <- answers(read, Enum.map(kinds, &{&1, %{}})),
         {:ok, open} <- open(catalog, read),
         {:ok, personal} <-
           personal(catalog, read, kinds, people, assigned_kinds, supervised_kinds) do
      {:ok, Enum.sort(Enum.uniq(open ++ personal))}
    end
  end

  defp human_kinds(catalog) do
    rule = Pages.supervised_rule(catalog) || Pages.open_for_you_rule(catalog)

    case {rule, Pages.assigned_rule(catalog)} do
      {nil, nil} -> {:ok, []}
      {nil, _} -> {:error, :missing_person_kind}
      {rule, _} -> person_kinds(catalog, rule)
    end
  end

  defp person_kinds(_catalog, nil), do: {:ok, []}

  defp person_kinds(catalog, %{relation: relation}) do
    case catalog.relations[relation] do
      %{to: kinds} when is_list(kinds) -> {:ok, kinds}
      _ -> {:error, {:invalid_membership_relation, relation}}
    end
  end

  defp person_kinds(_catalog, rule), do: {:error, {:invalid_membership_rule, rule}}

  defp answers(_read, []), do: {:ok, []}

  defp answers(read, reads) do
    case read.(reads) do
      {:ok, answers} when is_list(answers) and length(answers) == length(reads) ->
        if Enum.all?(answers, &valid_answer?/1),
          do: {:ok, answers},
          else: {:error, :invalid_membership_answers}

      {:error, reason} ->
        {:error, reason}

      _ ->
        {:error, :invalid_membership_answers}
    end
  end

  defp valid_answer?(%{"facts" => facts} = answer) when is_list(facts) do
    not Map.has_key?(answer, "error") and
      Enum.all?(facts, &(is_map(&1) and is_binary(&1["key"])))
  end

  defp valid_answer?(_), do: false

  defp open(catalog, read) do
    if Pages.open_for_you_rule(catalog) do
      with {:ok, answers} <- answers(read, Pages.reads({:open_for_you, nil}, catalog)) do
        rows =
          for {_span, items} <- Pages.open_for_you_facts(catalog, answers),
              item <- items,
              do: item

        {:ok, entries("open", nil, rows)}
      end
    else
      {:ok, []}
    end
  end

  defp personal(catalog, read, kinds, people, assigned_kinds, supervised_kinds) do
    Enum.zip(kinds, people)
    |> Enum.reduce_while({:ok, []}, fn {kind, %{"facts" => facts}}, {:ok, acc} ->
      Enum.reduce_while(facts, {:ok, acc}, fn %{"key" => person}, {:ok, acc} ->
        with {:ok, assigned} <- assigned(catalog, read, person, kind in assigned_kinds),
             {:ok, supervised} <- supervised(catalog, read, person, kind in supervised_kinds) do
          {:cont, {:ok, assigned ++ supervised ++ acc}}
        else
          {:error, _} = error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, _} = result -> {:cont, result}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp assigned(_catalog, _read, _person, false), do: {:ok, []}

  defp assigned(catalog, read, person, true) do
    with {:ok, answers} <- answers(read, Pages.reads({:assigned, person}, catalog)) do
      {:ok, entries("assigned", person, Pages.assigned_facts(catalog, answers))}
    end
  end

  defp supervised(_catalog, _read, _person, false), do: {:ok, []}

  defp supervised(catalog, read, person, true) do
    with {:ok, answers} <- answers(read, Pages.reads({:supervised_by_you, person}, catalog)) do
      {rows, _running} = Pages.supervised_facts(catalog, person, answers)
      {:ok, entries("supervised", person, rows)}
    end
  end

  defp entries(scope, person, rows) do
    for {kind, fact, _work} <- rows, do: {scope, kind, fact["key"], person}
  end
end
