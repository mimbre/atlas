defmodule AtlasControl.Scope do
  @moduledoc "Session scope options and ancestry, derived from the model's declared relations."

  alias AtlasControl.Pages.Kinds

  def enabled?(model), do: is_map(Map.get(model, :scope))

  def reads(model) do
    config = model.scope
    relations = relations(model)

    kinds =
      [config["product"], config["project"], config["program"]] ++
        Enum.flat_map(relations, & &1.to)

    kind_reads(kinds)
  end

  defp kind_reads(kinds) do
    kinds
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(&{&1, %{"plain" => true, "linked" => %{}}})
  end

  def fetch(model, ask), do: fetch_reads(reads(model), ask)

  def fetch_options(model, ask), do: fetch_reads(option_reads(model), ask)

  defp fetch_reads(reads, ask) do
    case ask.("_page", %{"reads" => Enum.map(reads, fn {kind, read} -> [kind, read] end)}) do
      %{"answers" => answers} when is_list(answers) and length(answers) == length(reads) ->
        if Enum.all?(answers, &match?(%{"facts" => facts} when is_list(facts), &1)),
          do: {:ok, answers},
          else: {:error, "Scope is unavailable"}

      _ ->
        {:error, "Scope is unavailable"}
    end
  end

  def options(model, answers) do
    index = index(option_reads(model), answers)
    config = model.scope
    projects = facts(index, config["project"])

    facts(index, config["product"])
    |> Enum.map(fn product ->
      children =
        projects
        |> Enum.filter(fn project ->
          member?(model, index, config["project"], project, config["product"], product["key"])
        end)
        |> Enum.map(&option/1)
        |> sort_options()

      Map.put(option(product), "projects", children)
    end)
    |> sort_options()
  end

  def resolve(model, answers, request) do
    config = model.scope
    index = index(reads(model), answers)
    product = request["product"]
    project = request["project"]
    program = request["program"]

    with true <-
           Enum.all?([product, project, program], &(is_nil(&1) or (is_binary(&1) and &1 != ""))),
         true <- is_nil(project) or not is_nil(product),
         true <- exists?(index, config["product"], product),
         true <- exists?(index, config["project"], project),
         true <- exists?(index, config["program"], program),
         true <-
           is_nil(project) or
             member?(
               model,
               index,
               config["project"],
               index[{config["project"], project}],
               config["product"],
               product
             ) do
      labels =
        for {kind, key} <- [
              {config["product"], product},
              {config["project"], project},
              {config["program"], program}
            ],
            key != nil,
            do: label(index[{kind, key}])

      {:ok,
       %{
         product: product,
         project: project,
         program: program,
         label: if(labels == [], do: "All products", else: Enum.join(labels, " › "))
       }}
    else
      _ -> {:error, "Invalid or unavailable scope"}
    end
  end

  def predicate(model, scope, answers) do
    index = index(reads(model), answers)
    config = model.scope

    fn kind, fact ->
      Enum.all?(
        [{"product", scope.product}, {"project", scope.project}, {"program", scope.program}],
        fn
          {_axis, nil} -> true
          {axis, key} -> member?(model, index, kind, fact, config[axis], key)
        end
      )
    end
  end

  defp exists?(_index, _kind, nil), do: true
  defp exists?(index, kind, key), do: Map.has_key?(index, {kind, key})

  defp index(reads, answers) do
    Enum.zip(reads, answers)
    |> Enum.reduce(%{}, fn {{kind, _}, answer}, acc ->
      Enum.reduce(answer["facts"] || [], acc, fn fact, acc ->
        Map.put(acc, {kind, fact["key"]}, fact)
      end)
    end)
  end

  defp facts(index, kind), do: for({{^kind, _}, fact} <- index, do: fact)
  defp label(fact), do: get_in(fact, ["values", "name"]) || fact["key"]
  defp option(fact), do: %{"key" => fact["key"], "label" => label(fact)}

  defp sort_options(options),
    do: Enum.sort_by(options, &{String.downcase(&1["label"]), &1["key"]})

  defp relations(model),
    do: Enum.map(model.scope["through"], &Kinds.rel(model, &1)) |> Enum.reject(&is_nil/1)

  defp option_reads(model) do
    product = model.scope["product"]
    project = model.scope["project"]
    kind_reads([product, project | path_kinds(relations(model), project, product, MapSet.new())])
  end

  defp path_kinds(_relations, kind, kind, _seen), do: [kind]

  defp path_kinds(relations, kind, target, seen) do
    if MapSet.member?(seen, kind) do
      []
    else
      seen = MapSet.put(seen, kind)

      paths =
        for relation <- relations,
            kind in relation.from,
            next <- relation.to,
            path = path_kinds(relations, next, target, seen),
            path != [],
            do: [kind | path]

      List.flatten(paths)
    end
  end

  defp member?(model, index, kind, fact, target_kind, target_key) do
    reachable?(relations(model), index, kind, fact, target_kind, target_key, MapSet.new())
  end

  defp reachable?(_relations, _index, kind, %{"key" => key}, kind, key, _seen), do: true

  defp reachable?(relations, index, kind, fact, target_kind, target_key, seen) do
    id = {kind, fact["key"]}

    if MapSet.member?(seen, id) do
      false
    else
      seen = MapSet.put(seen, id)

      Enum.any?(relations, fn relation ->
        kind in relation.from and
          Enum.any?(get_in(fact, ["links", relation.name]) || [], fn key ->
            Enum.any?(relation.to, fn next_kind ->
              case index[{next_kind, key}] do
                nil ->
                  false

                next ->
                  reachable?(relations, index, next_kind, next, target_kind, target_key, seen)
              end
            end)
          end)
      end)
    end
  end
end
