defmodule AtlasControl.Pages.ListPage do
  @moduledoc false

  require AtlasControl.Blocks, as: Blocks

  alias AtlasControl.Pages.Frame
  alias AtlasControl.Pages.Kinds
  alias AtlasControl.Pages.RelatedLists
  alias AtlasControl.Pages.Values
  alias AtlasControl.Pages.WorkScreens
  @doc false
  def home(m, kinds) do
    rows =
      for kind <- kinds do
        k = Kinds.kind(m, kind)

        Blocks.row(
          label: k.plural,
          detail: Values.first_line(k.about),
          to: AtlasControl.Pages.path({:list, kind})
        )
      end

    Frame.page("Atlas", nil, [
      Blocks.list(
        title: "Atlas",
        rows: rows,
        empty: "Nothing here yet.",
        actions: WorkScreens.start_actions(m)
      )
    ])
  end

  @doc false
  def page({:list, kind}, kind, k, m, answers, form) do
    if WorkScreens.open_work?(m, kind),
      do:
        WorkScreens.open_work(m, kind, answers, WorkScreens.marked(form), form[:by], form[:scope]),
      else: list_page(kind, k, m, answers, form)
  end

  defp list_page(kind, k, m, [answer | rest], form) do
    # The only top kind's list is the start page; there is nothing to go back to.
    start? = Kinds.top_kinds(m) == [kind]
    # With a start page of assignments, the plan is one key away from it, and back.
    first? = start? and not WorkScreens.assigned_start?(m, form[:by_kind])
    {count_answers, status_answers} = Enum.split(rest, length(Kinds.counts(m, kind)))

    case answer do
      %{"facts" => facts} ->
        counted = Values.counted(m, kind, count_answers)
        written = presented_parts(m, kind, status_answers)

        rows =
          facts
          |> Enum.filter(&WorkScreens.in_scope?(form[:scope], kind, &1))
          |> Values.sort_facts(k)
          |> Enum.map(fn fact ->
            {tone, since} = Values.status(fact, written.(fact) ++ [fact], form[:by])

            Blocks.row(
              id: fact["key"],
              label: Values.label(k, fact),
              detail: Values.join_detail(Values.detail(k, fact), counted.(fact["key"])),
              kind: k.label,
              icon: Kinds.kind_icon(m, kind),
              to: AtlasControl.Pages.path({:item, kind, fact["key"]}),
              links: RelatedLists.links(k, fact),
              tone: tone,
              since: since
            )
          end)

        creates? = AtlasControl.Pages.by_hand?(m, kind, :create)

        list =
          Blocks.list(
            title: k.plural,
            rows: rows,
            empty: "No #{String.downcase(k.plural)} yet.",
            actions:
              AtlasControl.Pages.page_actions(
                if(creates?,
                  do: [
                    AtlasControl.Pages.action(:create, k, AtlasControl.Pages.path({:new, kind}))
                  ],
                  else: []
                ) ++
                  if(start?, do: WorkScreens.start_actions(m, kind), else: [])
              )
          )

        back = if first?, do: nil, else: "/"
        Frame.page(k.plural, back, [list])

      %{"error" => _} = failed ->
        Frame.unavailable(failed, "/")
    end
  end

  # For a fact of `kind`, its components whose work Facts presents, from the answers to
  # `AtlasControl.Pages.status_reads/2` (in its order): `fact -> [component fact]`. A failed read is left out:
  # its rows then say nothing of where they stand.
  defp presented_parts(m, kind, answers) do
    found =
      for {{relation, _, _}, %{"facts" => facts}} <-
            Enum.zip(Kinds.presented_components(m, kind), answers),
          do: {relation, Map.new(facts, &{&1["key"], &1})}

    fn fact ->
      for {relation, by_key} <- found,
          key <- get_in(fact, ["links", relation]) || [],
          part = by_key[key],
          part != nil,
          do: part
    end
  end
end
