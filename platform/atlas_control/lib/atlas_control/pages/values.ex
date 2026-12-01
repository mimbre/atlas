defmodule AtlasControl.Pages.Values do
  @moduledoc false

  require AtlasControl.Blocks, as: Blocks

  # Where a row's work stands for the viewer `by`, with one meaning on every list (a row's
  # `tone` and `since`, platform/atlas_control/backend/README.md): `{tone, since}`, both nil
  # where nothing says. Facts' presentation of the work decides it, on the first of
  # `written` (the component it is presented on, then the fact) that has one, with who it
  # is assigned to (`owners:`) where nothing presents it:
  #
  #   * "done": the fact is completed and no run is still at it (active or blocked), or its
  #     run ended (and it is not reopened);
  #   * "attention": the next step is the viewer's (or it was handed to them by hand), or
  #     its run is blocked and the viewer owns or supervises it;
  #   * "waiting": it was reopened, waits for another fact, is blocked on someone else, or
  #     its next step is nobody's or someone's whose flow nobody drives (no supervisor);
  #   * "active": under way: the viewer's running work is on it (`doing:`), its next step
  #     is someone else's in a flow someone supervises, or Flow is at it.
  #
  # `since` is when the presenting run entered its state, else (`since:`) when it was
  # assigned; for a completed fact, when it was completed.
  @doc false
  def status(fact, written, by, opts \\ []) do
    shown =
      Enum.find_value(written, %{}, fn w ->
        is_map(w) and is_map(w["presentation"]) and w["presentation"]
      end)

    mine? = by != nil and by in (shown["owner"] || opts[:owners] || [])
    supervisor = shown["supervisor"] || []
    since = shown["since"] || opts[:since]

    cond do
      AtlasControl.Pages.completed?(fact) and shown["status"] not in ["active", "blocked"] ->
        {"done", completed_since(fact) || shown["since"]}

      shown["status"] == "completed" and shown["reopened"] != true ->
        {"done", shown["since"]}

      shown["status"] == "blocked" ->
        {if(mine? or (by != nil and by in supervisor), do: "attention", else: "waiting"), since}

      shown["reopened"] == true or is_binary(shown["waiting_for"]) ->
        {"waiting", since}

      mine? and (shown["actionable"] != false or shown["manual"] == true) ->
        {"attention", since}

      opts[:doing] != nil ->
        {"active", since}

      shown["actionable"] == true ->
        {if(supervisor != [], do: "active", else: "waiting"), since}

      shown["status"] == "active" ->
        {"active", since}

      true ->
        {nil, nil}
    end
  end

  # When a completed fact was completed: the fact that set the link that completes it.
  defp completed_since(fact) do
    case fact["completion"] do
      %{"by" => relation} -> get_in(fact, ["origins", relation, "since"])
      _ -> nil
    end
  end

  # What Facts' presentation of the work says of `name`: on the component it is presented
  # on (`link`), or on the fact itself; nil when neither says anything.
  @doc false
  def shown(fact, link, name) do
    Enum.find_value([link, fact], fn written ->
      case written["presentation"] do
        %{^name => value} when value not in [nil, "", false, []] -> value
        _ -> nil
      end
    end)
  end

  # `newest_first` lists a kind newest first (by key, which counts up).
  @doc false
  def sort_facts(facts, k) do
    direction = if k && k.newest_first, do: :desc, else: :asc
    Enum.sort_by(facts, &key_order(&1["key"]), direction)
  end

  # How keys sort wherever rows go by key: their numbers as numbers, so IS-Atlas-100 comes
  # after IS-Atlas-99, not between IS-Atlas-07 and IS-Atlas-11. Equal numbers (07, 7) go
  # by the key itself.
  @doc false
  def key_order(key) when is_binary(key) do
    parts =
      for part <- Regex.split(~r/\d+/, key, include_captures: true, trim: true) do
        case Integer.parse(part) do
          {n, ""} -> n
          _ -> part
        end
      end

    {parts, key}
  end

  def key_order(key), do: {[], key}

  # Supervision (work acquisition decision 2026-11-17, §5.6–5.8; M3b P4)

  # Every text the page's main blocks show (`{id, block}`): their texts, titles and field
  # values, whitespace-normalized, so details leave out what is already on the page.
  @doc false
  def shown_texts(blocks) do
    blocks
    |> Enum.flat_map(fn {_id, block} -> texts_in(block["props"]) end)
    |> MapSet.new(&normalize_text/1)
    |> MapSet.delete("")
  end

  defp texts_in(%{} = map),
    do:
      Enum.flat_map(map, fn
        {k, v} when k in ["text", "title", "value"] and is_binary(v) -> [v]
        {_k, v} -> texts_in(v)
      end)

  defp texts_in(list) when is_list(list), do: Enum.flat_map(list, &texts_in/1)

  defp texts_in(_), do: []

  @doc false
  def normalize_text(text) when is_binary(text),
    do: text |> String.replace(~r/\s+/u, " ") |> String.trim()

  def normalize_text(_), do: ""

  @doc false
  def dash(""), do: "—"

  def dash(text), do: text

  @doc """
  A fact's name: its primary value; while it is empty (a connector has not filled it yet),
  the value the id is made from; else the key.
  """
  def label(nil, fact), do: fact["key"]

  def label(k, fact) do
    [k.primary, k.id.from]
    |> Enum.map(&to_text((fact["values"] || %{})[&1]))
    |> Enum.find(fact["key"], &(&1 != ""))
  end

  # When a connector last read a copy of an outside fact, and why its last read failed.
  @doc false
  def copy(%{"source" => source} = copy) do
    read = copy["read_at"] && "#{moment(copy["read_at"])} from #{source}"

    failed =
      copy["failure"] &&
        "the read at #{moment(copy["failed_at"])} failed: #{copy["failure"]}; it is tried again"

    value =
      case {read, failed} do
        {nil, nil} -> nil
        {read, nil} -> read
        {nil, failed} -> "never from #{source}; #{failed}"
        {read, failed} -> "#{read}; #{failed}"
      end

    if value, do: [Blocks.pair(label: "Last read", value: value)], else: []
  end

  def copy(_none), do: []

  defp moment(iso) do
    case DateTime.from_iso8601(iso || "") do
      {:ok, at, _} -> Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")
      _ -> to_text(iso)
    end
  end

  @doc """
  A moment in plain words, in this machine's local time: "3 Nov 17:14"; anything that is
  no ISO 8601 time as it is.
  """
  def short_moment(iso) do
    case DateTime.from_iso8601(iso || "") do
      {:ok, at, _} ->
        {{y, mo, d}, {h, mi, _}} =
          at
          |> DateTime.to_naive()
          |> NaiveDateTime.to_erl()
          |> :calendar.universal_time_to_local_time()

        Calendar.strftime(NaiveDateTime.from_erl!({{y, mo, d}, {h, mi, 0}}), "%-d %b %H:%M")

      _ ->
        to_text(iso)
    end
  end

  # A fact's label and what it is about: the first line of its first text of several
  # lines that says something, without the marks of a heading.
  @doc false
  def about(k, fact) do
    line =
      Enum.find_value(k.fields, fn f ->
        f.multiline &&
          fact["values"][f.name]
          |> to_text()
          |> String.split("\n")
          |> Enum.map(&(&1 |> String.trim() |> String.trim_leading("#") |> String.trim()))
          |> Enum.find(&(&1 != ""))
      end)

    if line, do: "#{label(k, fact)} — #{line}", else: label(k, fact)
  end

  # A kind with a progress rule shows how far a fact is (Facts works it out from the facts
  # under it) in place of its own field and the field that marks it done.
  @doc false
  def detail(nil, _fact), do: nil

  def detail(k, fact) do
    hidden = if k.progress, do: k.progress.hidden, else: []

    shown =
      for f <- k.fields,
          f.name != k.primary,
          f.name not in hidden,
          v = fact["values"][f.name],
          v not in [nil, "", false] do
        cond do
          is_list(f.values) -> show(f, v)
          f.type == "boolean" -> humanize(f.name) |> String.downcase()
          true -> nil
        end
      end

    progress = if k.progress, do: progress_text(fact["progress"]), else: nil
    # The id is the row's own; the detail does not repeat it.
    case Enum.reject([review_text(fact) | shown] ++ [progress, late_detail(k, fact)], &is_nil/1) do
      [] -> nil
      parts -> Enum.join(parts, " · ")
    end
  end

  # For a key, its row's counts as text ("3 assigned"), from the answers to the reads
  # `AtlasControl.Pages.counts/2` adds: the facts of each kind that point at it through the relation, added up
  # over those kinds. A count whose read failed is left out, never shown as 0.
  @doc false
  def counted(m, kind, answers) do
    found =
      m
      |> AtlasControl.Pages.counts(kind)
      |> Enum.zip(answers)
      |> Enum.group_by(fn {c, _} -> {c.relation, c.text} end, &elem(&1, 1))
      |> Enum.flat_map(fn {{relation, text}, answers} ->
        if Enum.all?(answers, &match?(%{"facts" => _}, &1)),
          do: [{relation, text, Enum.flat_map(answers, & &1["facts"])}],
          else: []
      end)

    fn key ->
      texts =
        for {relation, text, facts} <- found do
          n = Enum.count(facts, &(key in (get_in(&1, ["links", relation]) || [])))
          String.replace(text, "{count}", Integer.to_string(n))
        end

      if texts == [], do: nil, else: Enum.join(texts, " · ")
    end
  end

  @doc false
  def join_detail(nil, more), do: more

  def join_detail(detail, nil), do: detail

  def join_detail(detail, more), do: detail <> " · " <> more

  # A kind with a late rule (`late`: after, label) shows the time in `after`, and its label
  # while Facts says the fact is late (worked out on every read).
  @doc false
  def late(%{late: %{after: name} = rule}, %{"late" => true}, name),
    do: " · " <> (rule.label || "late")

  def late(_k, _fact, _name), do: ""

  # In a list, late comes first, so a narrow column never cuts it off, and the time is
  # short: `Late · deadline 2026-11-04 17:00`.
  @doc false
  def late_detail(%{late: %{after: name} = rule} = k, fact) do
    case fact["values"][name] do
      value when value in [nil, ""] ->
        nil

      value ->
        f = AtlasControl.Pages.field(k, name) || %{label: humanize(name), type: nil, labels: %{}}
        time = "#{f.label} #{String.trim_trailing(show(f, value), " UTC")}"

        if fact["late"] == true,
          do: String.capitalize(rule.label || "late") <> " · " <> String.downcase(time),
          else: time
    end
  end

  def late_detail(_k, _fact), do: nil

  # A fact Facts says is to be reviewed (`review`, worked out on every read) shows the rule's
  # label and the fact that makes it so: first in a list, and as its own line on a page.
  defp review_text(%{"review" => %{"label" => label} = why}),
    do: Enum.join(Enum.reject([label, why["key"]], &(&1 in [nil, ""])), " · ")

  defp review_text(_fact), do: nil

  @doc false
  def review_pair(%{"review" => %{"label" => label} = why}) do
    value = Enum.join(Enum.reject([why["key"], why["value"]], &(&1 in [nil, ""])), " ")
    [Blocks.pair(label: label, value: value)]
  end

  def review_pair(_fact), do: []

  defp progress_text(%{"label" => label, "count" => count, "of" => of}),
    do: "#{label} · #{count}/#{of}"

  defp progress_text(%{"label" => label}), do: label

  defp progress_text(_), do: nil

  # How far the fact is, and why it is completed when it is (Facts works both out):
  # "Done · 12/12 · accepted by ada", with the fact that accepted it; "Done · PR-1 merged".
  @doc false
  def progress_pair(m, k, fact) do
    text = progress_text(fact["progress"])

    {why, origin} =
      case fact["completion"] do
        %{"by" => relation, "keys" => keys} ->
          label =
            (AtlasControl.Pages.rel(m, relation) || AtlasControl.Pages.missing_relation(relation)).label

          origin = get_in(fact, ["origins", relation])

          {"#{label} #{Enum.join(keys, ", ")}",
           origin &&
             Blocks.origin(since: origin["since"], by: origin["by"], cause: origin["cause"])}

        %{"key" => key, "value" => value} ->
          {"#{key} #{value}", nil}

        _ ->
          # Not done, but showing something else while another fact holds.
          case get_in(fact, ["progress", "while"]) do
            %{"key" => key, "value" => value} -> {"#{key} #{value}", nil}
            _ -> {nil, nil}
          end
      end

    text =
      cond do
        text && why -> "#{text} · #{why}"
        why -> "#{k.done_label || "Done"} · #{why}"
        true -> text
      end

    # Its own field already says how far a fact without children is, until it is done.
    shown? = why != nil or Map.has_key?(fact["progress"] || %{}, "count")

    if text && shown? && k.shows_progress,
      do: [Blocks.pair(label: "Progress", value: text, origin: origin)],
      else: []
  end

  @doc false
  def show(%{type: "boolean"}, value), do: if(value in [true, "true"], do: "yes", else: "no")

  def show(_f, value) when value in [nil, ""], do: "—"

  def show(%{type: "datetime"}, value), do: moment(value)

  def show(%{labels: labels}, value) when is_map(labels), do: labels[value] || to_text(value)

  def show(_f, value), do: to_text(value)

  @doc false
  def to_text(nil), do: ""

  def to_text(value) when is_binary(value), do: value

  def to_text(value), do: to_string(value)

  @doc false
  def count(keys), do: Integer.to_string(length(keys))

  @doc false
  def singular(m, kind),
    do: (AtlasControl.Pages.kind(m, kind) || AtlasControl.Pages.unknown_kind(kind)).label

  @doc false
  def humanize(name), do: name |> String.replace("_", " ") |> String.capitalize()

  @doc false
  def first_line(nil), do: nil

  def first_line(text), do: text |> String.split("\n") |> hd()
end
