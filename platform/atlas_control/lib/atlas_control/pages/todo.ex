defmodule AtlasControl.Pages.Todo do
  @moduledoc false

  require AtlasControl.Blocks, as: Blocks

  alias AtlasControl.Pages.Supervision
  # A to-do with steps (`AtlasControl.Steps`) as a stack of simple blocks: a header (the
  # work's title and key), its why since when it is theirs (the field the section names
  # for it, else the steps' lead paragraph), each step in full, then the
  # answers: the page's next steps (`actions`), each on its key and with its weight, those
  # that ask a note saying so.
  @doc false
  def todo_blocks(todo, key, title, actions) do
    %{why: lead, steps: steps} = AtlasControl.Steps.parse(todo.section.text)
    why = todo.section[:why] || lead

    why =
      if why,
        do: [{"why", Blocks.text(text: why, since: todo.why.since)}],
        else: []

    [{"header", Blocks.header(eyebrow: "TO DO FOR YOU", key: key, title: title)}] ++
      why ++
      for(
        s <- steps,
        do:
          {"step-#{s.n}",
           Blocks.instruction(n: s.n, lines: for(line <- s.lines, do: instruction_line(line)))}
      ) ++
      [{"answers", answers_block(actions, todo.answers)}]
  end

  @doc false
  def page_answer_blocks([], _todo, _offers, _panel_blocks), do: []

  def page_answer_blocks(next, todo, offers, panel_blocks) do
    owner_answers = (todo && todo.answers) || []

    other_answers =
      Enum.map(offers, fn answer ->
        if owner_answers == [] and panel_blocks == [],
          do: answer,
          else: Map.put(answer, :weight, "other")
      end)

    [{"answers", answers_block(next, owner_answers ++ other_answers, panel_blocks == [])}]
  end

  # The page's `actions` as what the viewer can answer, each on its key, as the to-do's
  # answer of the same key gives it (`answers`): whether it asks a note, its weight. One
  # that is no answer of the to-do (Retry, Pick up) weighs other; the first is the main
  # one when no answer is. Under a decision's options (`main?` false), whose own answers
  # carry the main and decline, every one weighs other. Each keeps its action's icon and
  # help.
  @doc false
  def answers_block(actions, answers, main? \\ true) do
    by_key = Map.new(answers, &{&1.key, &1})

    weights =
      for a <- actions,
          do: if(main?, do: (by_key[a["key"]] || %{})[:weight] || "other", else: "other")

    Blocks.answers(
      answers:
        for {a, weight} <- Enum.zip(actions, with_main(weights, main?)) do
          Blocks.panel_answer(
            label: a["label"],
            key: a["key"],
            to: a["to"],
            submit_to: a["submit_to"],
            note: if(by_key[a["key"]][:note], do: true),
            weight: weight,
            button: Supervision.button(a["label"]),
            icon: a["icon"],
            help: a["help"]
          )
        end
    )
  end

  # The weights with exactly one main: the first when none is.
  @doc false
  def with_main([_ | rest] = weights, true),
    do: if("main" in weights, do: weights, else: ["main" | rest])

  def with_main(weights, _main?), do: weights

  defp instruction_line(%{kind: :route, parts: parts}),
    do: Blocks.instruction_line(kind: "route", parts: parts)

  defp instruction_line(%{kind: kind, text: text}),
    do: Blocks.instruction_line(kind: Atom.to_string(kind), text: text)

  # What its owner is to do (IS-Atlas-54), as the model's `todo/4` gives it: what is
  # expected, why it came to them, the instructions, the section of the fact they name.
  # Every word is the model's or the fact's.
  @doc false
  def todo_item(todo),
    do:
      Blocks.item(
        title: "#{todo.title}: #{todo.expected}",
        fields: todo_pairs(todo) ++ section_pairs(todo)
      )

  # Where its owner decides: the to-do, with what is judged of the fact itself under it
  # (the section the state names), then its answers and the page's other next steps
  # (`next`: Retry, Pick up, the restart), each on its key.
  @doc false
  def decide_blocks(todo, next) do
    [
      {"todo", Blocks.item(title: "#{todo.title}: #{todo.expected}", fields: section_pairs(todo))}
    ] ++
      if(next == [],
        do: [],
        else: [{"answers", answers_block(next, todo.answers)}]
      )
  end

  # Why it came to its owner, and how to do it.
  defp todo_pairs(todo) do
    [
      Blocks.pair(
        label: todo.words.why,
        value: todo.why.text,
        origin: todo.why.since && Blocks.origin(since: todo.why.since, by: todo.why.by)
      )
    ] ++
      if(todo.instructions,
        do: [Blocks.pair(label: todo.words.instructions, value: todo.instructions)],
        else: []
      )
  end

  # The section of the fact the state names.
  defp section_pairs(%{section: %{heading: heading, text: text}}),
    do: [Blocks.pair(label: heading, value: text)]

  defp section_pairs(_todo), do: []
end
