defmodule AtlasTui.View.Footer do
  @moduledoc false

  alias AtlasTui.Columns
  alias AtlasTui.Console
  alias AtlasTui.Model
  alias AtlasTui.Text

  @doc false
  def console_notice(%Model{console: %{action_error: error}}) when is_binary(error),
    do: [{:error, " Console: " <> error}]

  def console_notice(%Model{console: %{key_buffer: buffer}}) when buffer != "",
    do: [{:dim, "Shortcut: #{buffer} · Enter to select · Esc to cancel"}]

  def console_notice(%Model{console: %{key_prefix: prefix}}) when prefix != "",
    do: [{:dim, "#{prefix} … · Esc to cancel"}]

  # Closed by Control: its words are the status line's (`status/2`), not said twice.
  def console_notice(%Model{connected: false, closed: true}), do: []

  def console_notice(model), do: notice(model)

  # Footer

  @doc false
  def footer_help(%Model{console: %{expected: target, restoring: false}, path: path})
      when target != nil and target != path,
      do: []

  def footer_help(%Model{console: %{legend: legend}}) when legend != nil, do: []

  def footer_help(%Model{ask: text}) when is_binary(text),
    do: [[{:bold, " Request "}, {:plain, text}, {:cursor, " "}]]

  # The action bar while an item the viewer has a step on is open (`View.ActionBar`), from
  # whichever column; else in columns the keys of the column with the focus, and the
  # legend's own key.
  def footer_help(model) when is_map(model) do
    {width, _height} = model.console.viewport

    cond do
      Columns.narrow_preview?(model) ->
        [
          [{:dim, " "}, {:key, "Enter"}, {:dim, " Open preview"}] ++
            List.flatten(AtlasTui.LegendView.affordance(model))
        ]

      bar = AtlasTui.View.ActionBar.line(model, width) ->
        [bar]

      true ->
        column_footer_help(model)
    end
  end

  defp column_footer_help(model) do
    if Columns.shown?(model) and AtlasTui.Interactions.content_context(model) == "browse" do
      legend =
        case AtlasTui.Legend.opener(model) do
          nil -> []
          action -> [{Enum.join(action["props"]["keys"], ", "), action["props"]["label"]}]
        end

      keys =
        (Columns.keys(model) ++ legend)
        |> Enum.map(fn {key, label} -> [{:key, key}, {:dim, " " <> label}] end)
        |> Enum.intersperse([{:dim, " · "}])
        |> Enum.concat()

      [[{:dim, " "} | keys]]
    else
      AtlasTui.LegendView.affordance(model)
    end
  end

  defp notice(%Model{notice: nil}), do: []

  defp notice(%Model{notice: notice}) do
    tone =
      if notice[:tone] in ["ok", "error", "pending", "info"],
        do: String.to_atom(notice.tone),
        else: :info

    icon = %{ok: "✓", error: "✗", pending: "…", info: "i"}[tone]
    [{tone, " #{icon} #{notice.text}"}]
  end

  # The connection, compact and in plain words, as lines: connected (what the page on
  # screen is and how it stays current), or not, with why and what happens next, wrapped
  # when it does not fit, so what to do is never cut off.
  @doc false
  def status(%Model{connected: true} = model, reconcile_seconds, _width) do
    updated =
      case model.updated do
        nil ->
          ""

        u ->
          " · #{reason(u.reason)} at #{u.at}" <>
            if(u.position, do: " · position #{u.position}", else: "")
      end

    hint =
      case model.status_line.last_hint do
        %{reason: "hint"} = h when h != model.updated -> " · last hint at #{h.at}"
        _ -> ""
      end

    [
      [{:ok, " ● connected"} | versions(model)] ++
        [{:dim, waiting(model) <> updated <> hint <> " · reconciles every #{reconcile_seconds}s"}]
    ]
  end

  def status(model, _reconcile_seconds, width) do
    {why, retries} = offline(model)
    retries = if retries, do: " · retries every #{div(Console.retry_ms(), 1_000)}s", else: ""
    mark = "○ not connected"

    [first | rest] = Text.wrap("#{mark} · #{why}#{retries}", width - 1)

    first =
      case String.split_at(first, String.length(mark)) do
        {^mark, after_mark} -> [{:error, " " <> mark}, {:dim, after_mark}]
        _ -> [{:error, " " <> first}]
      end

    [first | Enum.map(rest, &[{:dim, " " <> &1}])]
  end

  defp waiting(%Model{console: %{error: error}}) when is_binary(error),
    do: " · the tabs could not be refreshed (#{error}); the last ones stay and are asked again"

  defp waiting(%Model{blocks: []}), do: " · waiting for Control's first page"

  defp waiting(_model), do: ""

  # Why there is no Control content, and what happens next; and whether it is tried again
  # every few seconds (a Control that answered but refused this TUI is not asked again until
  # it restarts).
  defp offline(%Model{closed: true, notice: %{text: text}}), do: {text, true}

  defp offline(%Model{status_line: %{offline: :no_tunnel}}),
    do: {"the tunnel to Control is closed; any atlas command opens it", true}

  defp offline(%Model{status_line: %{offline: :unreachable}}),
    do: {"Control cannot be reached; connects by itself once it answers", true}

  defp offline(%Model{status_line: %{offline: :silent}}),
    do: {"Control is down or restarting; connects once it answers", true}

  defp offline(%Model{status_line: %{offline: :refused}, env: env}),
    do: {"Control #{env} refused this TUI as its Console; connects once Control restarts", false}

  defp offline(_model), do: {"connecting to Control", false}

  # Different contract versions are informational; the session remains usable.
  @doc false
  def versions(%Model{connected: true, status_line: %{control_spec: theirs}, env: env})
      when is_binary(theirs) do
    ours = AtlasTui.Protocol.version()

    cond do
      theirs == ours ->
        []

      AtlasTui.Console.newer?(theirs) ->
        [
          {:warning,
           " · #{env} speaks #{short(theirs)}, this TUI #{short(ours)} · some parts may look plain"}
        ]

      true ->
        [{:warning, " · this TUI is newer than #{env} (#{short(ours)} vs #{short(theirs)})"}]
    end
  end

  def versions(_model), do: []

  # A version in short: 0.33.0 is 0.33.
  defp short(version), do: String.replace_suffix(version, ".0", "")

  defp reason("open"), do: "opened"

  defp reason("hint"), do: "updated by hint"

  defp reason("reconcile"), do: "reconciled"

  defp reason("stored"), do: "stored"

  defp reason("refused"), do: "refused"

  defp reason("cache"), do: "from cache"

  defp reason("pending"), do: "updated"

  defp reason(other), do: to_string(other)

  # Text
end
