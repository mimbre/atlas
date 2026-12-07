defmodule AtlasControl.Session.Delivery do
  @moduledoc false

  alias AtlasControl.Freshness.Marks
  alias AtlasControl.Freshness.ReadSet
  alias AtlasControl.Freshness.Recent
  alias AtlasControl.Freshness.RowKey
  alias AtlasControl.Pages
  alias AtlasControl.Session.Client
  alias AtlasControl.Session.Inbox
  alias AtlasControl.Session.Page
  alias AtlasControl.Session.Routing

  # How many recent pages, besides the one on screen, one batch of hints pushes.
  @pushes 3

  @doc false
  def pushes, do: @pushes

  @doc false
  def show(state, route, reason, position, refused \\ nil, welcome \\ nil) do
    route = Routing.start(route, state)

    state =
      case route do
        {:worker_page, :worker_guidance, _} ->
          %{
            state
            | form:
                Map.put_new_lazy(state.form, :worker_client_key, fn ->
                  :crypto.strong_rand_bytes(18) |> Base.url_encode64(padding: false)
                end)
          }

        _ ->
          state
      end

    {page, answers, set} = Page.page(state, route, state.form)
    state = count(state, route, page, set)

    # Remember the version a change form was made from, so the change names it; the values
    # it was read with, so only a change to the same fields refuses it; and the parents the
    # fact had, so only a parent that differs moves it.
    form =
      case {route, answers} do
        {{:edit, kind, _}, [%{"fact" => %{"version" => version} = fact} | _]} ->
          parents = Pages.Forms.parent_values(state.model, kind, fact)

          Map.merge(state.form, %{
            version: version,
            parents: parents,
            was: fact["values"] || %{},
            links: fact["links"] || %{}
          })

        _ ->
          state.form
      end

    as_of = position || Enum.find_value(answers, & &1["position"])
    message = message(state, route, page, reason, as_of, refused)
    flagged = deliver_marked(state, message, set.row_keys, welcome)
    recent = Recent.viewed(state.recent, message["path"], entry(route, set, message, flagged))
    state = seen(%{state | route: route, form: form, recent: recent}, set.as_of)
    Inbox.read_inbox_page(state, route, message, set.row_keys)
  end

  # A recent page off screen, read again and pushed (reason "hint"), without the form or
  # the route on screen.
  @doc false
  def push(state, path, position) do
    %{route: route} = Recent.get(state.recent, path)
    {page, _answers, set} = Page.page(state, route, %{})
    message = message(state, route, page, "hint", position, nil)
    flagged = deliver_marked(state, message, set.row_keys, nil)
    recent = Recent.sent(state.recent, path, entry(route, set, message, flagged))
    state = seen(%{state | recent: recent}, set.as_of)

    if state.inbox_page && state.inbox_page.route == route &&
         state.inbox_page.message["path"] == path,
       do: Inbox.read_inbox_page(state, route, message, set.row_keys),
       else: state
  end

  # A page as it goes out: its rows flagged by the session's marks. Returns the marked
  # keys the flags stand for; the page is kept without them.
  @doc false
  def deliver_marked(state, message, row_keys, welcome) do
    {blocks, flagged} = Marks.overlay(message["blocks"], row_keys, state.marks)
    deliver(state, %{message | "blocks" => blocks}, welcome)
    flagged
  end

  # The recent pages whose flags, as the client has them, differ from the marks now: each
  # sent again as it was last sent, with the same position, flagged anew (`reason:
  # "pending"`), at most `@pushes`, the most recently viewed first. No read; a form is
  # left as it is.
  @doc false
  def sync_marks(state) do
    state.recent
    |> Recent.paths()
    |> Enum.map(&{&1, Recent.get(state.recent, &1)})
    |> Enum.filter(fn {_path, entry} ->
      not Pages.form?(entry.route) and
        Marks.flagged(entry.view["blocks"], entry.row_keys, state.marks) !=
          Map.get(entry, :marked, [])
    end)
    |> Enum.take(@pushes)
    |> Enum.reduce(state, fn {path, entry}, state ->
      message =
        %{entry.view | "reason" => "pending", "at" => Client.now()}
        |> then(&if(text = count_text(state), do: Map.put(&1, "count", text), else: &1))

      flagged = deliver_marked(state, message, entry.row_keys, nil)
      %{state | recent: Recent.sent(state.recent, path, %{entry | marked: flagged})}
    end)
  end

  # How far the session has seen: a hint at `position`, or a page read at it.
  @doc false
  def seen(state, position) when is_integer(position),
    do: %{state | seen: max(state.seen, position)}

  def seen(state, _position), do: state

  # `view`: the page as it was sent, without its flags; `marked`: the marked keys its
  # flags stood for.
  defp entry(route, set, message, marked),
    do: %{
      route: route,
      deps: set.deps,
      row_keys: set.row_keys,
      view: message,
      marked: marked,
      as_of: set.as_of,
      until: set.until,
      last_sent: Client.now_ms()
    }

  # A refusal's reasons go with the page (`refused`) unless the page has a form, whose
  # errors say them: a client that submits without opening the page first (an agent) gets
  # a confirm page, which says nothing by itself.
  defp message(state, route, page, reason, position, refused) do
    blocks = RowKey.put(page.blocks)
    refused = if refused && not Enum.any?(blocks, &(&1["type"] == "form")), do: refused

    %{
      "op" => "page",
      "path" => Routing.current_path(route),
      "title" => page.title,
      "back" => page.back,
      "blocks" => blocks,
      "markup" => page.markup,
      "reason" => reason,
      "position" => position,
      "at" => Client.now()
    }
    |> then(
      &if(AtlasControl.Scope.enabled?(state.model),
        do: Map.put(&1, "scope", if(state.scope, do: state.scope.label, else: "All products")),
        else: &1
      )
    )
    |> then(&if(refused, do: Map.put(&1, "refused", refused), else: &1))
    |> then(&if(text = count_text(state), do: Map.put(&1, "count", text), else: &1))
    |> Map.put(:console_actions, Map.get(page, :console_actions, []))
  end

  defp deliver(state, message, welcome) do
    {console_actions, message} = Map.pop(message, :console_actions)

    projected =
      if state.surface == "console" do
        with {:ok, shell} <-
               AtlasControl.Shell.boot(
                 state.model,
                 state.by_kind,
                 nil,
                 nil,
                 state.by_name
               ) do
          AtlasControl.Console.project(
            message,
            shell["tabs"],
            console_actions,
            AtlasControl.Console.scope_enabled?(state.model, state.specs)
          )
        end
      else
        {:ok, message}
      end

    case projected do
      {:ok, message} ->
        if welcome, do: Client.send_client(state, welcome)
        Client.send_client(state, message)

      {:error, why} ->
        Client.send_client(state, %{
          "op" => "bye",
          "text" => "Console projection unavailable: #{why}"
        })

        send(self(), :presentation_failed)
    end
  end

  # Hints

  # The header's count: from the page when it is the start page of assignments (or one of
  # its groups, which reads the same), else read with the page when what it was read from
  # changed (its own read set) or it was never read.
  defp count(state, {:group, :assigned, _key, by}, page, set),
    do: count(state, {:assigned, by}, page, set)

  defp count(state, {:assigned, _}, %{group_total: n}, set) when is_integer(n) do
    rule = Pages.WorkScreens.assigned_rule(state.model)
    text = String.replace(rule.count || "{count}", "{count}", Integer.to_string(n))
    %{state | count: %{text: text, set: set}}
  end

  defp count(%{count: %{set: nil}} = state, _route, _page, _set) do
    if Pages.WorkScreens.assigned_start?(state.model, state.by_kind) do
      route = {:assigned, state.by}
      {page, _answers, set} = Page.page(state, route, %{}, false)

      case page do
        %{group_total: _} -> count(state, route, page, set)
        _ -> %{state | count: %{text: nil, set: set}}
      end
    else
      %{state | count: %{text: nil, set: ReadSet.none()}}
    end
  end

  defp count(state, _route, _answers, _set), do: state

  defp count_text(%{count: %{text: text}}), do: text
end
