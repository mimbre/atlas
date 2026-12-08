defmodule AtlasControl.Session.Page do
  @moduledoc false

  alias AtlasControl.Faults
  alias AtlasControl.Freshness.ReadSet
  alias AtlasControl.PageReads
  alias AtlasControl.Pages
  alias AtlasControl.Session.Carried
  alias AtlasControl.Session.Identity
  alias AtlasControl.Session.Reads

  # The page `route` shows, the answers it was read from and what it depended on.
  @doc false
  def page(state, route, form, alerts \\ true) do
    extra =
      if state.scope && scoped_route?(route), do: AtlasControl.Scope.reads(state.model), else: []

    {answers, scope_answers} =
      route
      |> Reads.page_answers(state.model, extra)
      |> Enum.split(length(Pages.reads(route, state.model)))

    case route do
      route when route == :block_gallery or elem(route, 0) == :block_gallery_sample ->
        {AtlasControl.BlockGallery.render(route), answers, ReadSet.none()}

      # The core's health: never read from Facts, so it shows while Facts is stuck.
      {:worker_page, :health, _} ->
        {health_page(state), answers, ReadSet.none()}

      # The machines: read from Facts as the page is made, with Flow's health answer (each
      # Runtime's last poll and the queue); read again at every reconcile, as it ages.
      {:machine_page, _, _} = machine_route ->
        if Identity.workers_reader?(state) do
          flow = Reads.ask_health()

          {page, read} =
            Reads.recording(fn ask ->
              AtlasControl.MachinesPage.render(machine_route, state.model, ask, flow)
            end)

          reads = for {kind, _} <- read, do: {kind, :rows}
          {page, answers, ReadSet.of(reads, Enum.map(read, &elem(&1, 1)), page.blocks)}
        else
          {AtlasControl.WorkerPages.error("forbidden", "/machines"), answers, ReadSet.none()}
        end

      {:worker_page, _, _} = worker_route ->
        {page, read} =
          Reads.recording(fn ask ->
            AtlasControl.WorkerPages.render(
              worker_route,
              state.model,
              %{key: state.by, kind: Identity.actor_kind(state)},
              ask,
              Map.put(form, :output_capability, &AtlasControl.Output.capability/1)
            )
          end)

        reads = for {kind, _} <- read, do: {kind, :rows}
        {page, answers, ReadSet.of(reads, Enum.map(read, &elem(&1, 1)), page.blocks)}

      {:faults, on} ->
        {Faults.page(route, Faults.offers(on)), answers, ReadSet.none()}

      {:fault, _fault, on} ->
        {Faults.page(route, Faults.offers(on)), answers, ReadSet.none()}

      route ->
        # What this session wrote and Flow has not settled stays on its pages, marked.
        viewer = Map.merge(form, Map.put(Identity.viewer(state), :marked, Map.keys(state.marks)))

        failed =
          Enum.find(scope_answers, &(not match?(%{"facts" => facts} when is_list(facts), &1)))

        viewer =
          if extra != [] and is_nil(failed),
            do:
              Map.put(
                viewer,
                :scope,
                AtlasControl.Scope.predicate(state.model, state.scope, scope_answers)
              ),
            else: viewer

        # A To-Do that carries a step of another fact's work shows that fact's step: its
        # page is read too, and a change to either makes the page stale. Unread, whether
        # it carries the step is unknown: the page is unavailable, never the To-Do as if
        # it carried none, and is read again (its read set is as of no position).
        {carried, carried_set} = Carried.read(route, state.model, answers)
        viewer = if carried, do: Map.put(viewer, :carried, carried), else: viewer

        page =
          cond do
            failed ->
              AtlasControl.Pages.Frame.unavailable(%{"error" => "Scope is unavailable"}, "/")

            unread = Carried.failed(carried) ->
              AtlasControl.Pages.Frame.unavailable(
                unread,
                Pages.path({:list, Pages.kind_of(route)})
              )

            true ->
              route |> Pages.render(state.model, answers, viewer) |> Faults.with_action(route)
          end

        set = ReadSet.of(PageReads.roles(route, state.model), answers, page.blocks)
        set = if carried_set, do: ReadSet.union(set, carried_set), else: set

        set =
          if extra == [],
            do: set,
            else:
              ReadSet.union(
                set,
                ReadSet.of(Enum.map(extra, fn {kind, _} -> {kind, :rows} end), scope_answers, [])
              )

        if alerts, do: with_alerts(state, route, page, answers, set), else: {page, answers, set}
    end
  end

  defp scoped_route?(:home), do: true
  defp scoped_route?({:list, _}), do: true
  defp scoped_route?({:assigned, _}), do: true
  defp scoped_route?({:open_for_you, _}), do: true
  defp scoped_route?({:supervised_by_you, _}), do: true
  defp scoped_route?({:group, _, _, _}), do: true
  defp scoped_route?(_), do: false

  # The decider's start page carries the core's alerts on top (IS-Atlas-117): one per
  # stall, worked out from the health report as the page is made, so nothing is stored
  # or scheduled for them (D-0100). The page is read again when an alert may come or go
  # (`AtlasControl.HealthPage.until/2`), a reconcile reading it then.
  defp with_alerts(state, route, page, answers, set) do
    decider = Pages.AnswerPage.decider(state.model)

    if start_route?(route) and is_binary(decider) and state.by == decider do
      now = DateTime.utc_now()
      report = Reads.health_report()
      view = AtlasControl.HealthPage.alert_view(AtlasControl.HealthPage.alerts(report, now))

      page = %{
        page
        | blocks: view.blocks ++ page.blocks,
          markup: view.markup ++ (page.markup || [])
      }

      until = %ReadSet{as_of: set.as_of, until: AtlasControl.HealthPage.until(report, now)}
      {page, answers, ReadSet.union(set, until)}
    else
      {page, answers, set}
    end
  end

  defp start_route?(:home), do: true

  defp start_route?({:assigned, _by}), do: true

  defp start_route?(_route), do: false

  # The health page (IS-Atlas-117), for those who may read the Workers page: whom the
  # settings name, without asking Facts whether their fact exists, since the page is for
  # when Facts or Flow is stuck. Flow is asked once (`health_timeout_ms`, 1 s); Facts'
  # queue is counted on the Bus, without asking Facts.
  defp health_page(state) do
    if Identity.workers_reader?(state) do
      AtlasControl.HealthPage.render(Reads.health_report())
    else
      AtlasControl.WorkerPages.error("forbidden", "/machines")
    end
  end
end
