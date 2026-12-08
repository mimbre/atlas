# To-Dos

A To-Do is an action for a person or an agent; its title starts with a verb. It has
one of two actions: **Perform** (carry out its steps; the default) or **Decide** (make
a choice about its context). Open To-Dos from the start page and create one with a
title, its action and instructions, the project whose inbox it sits in (`in_inbox`)
and the item it acts on (`context`: a decision, scene, use case, issue or pull
request). Title, instructions, inbox and context are required. Atlas assigns the next
`TD-NN` id and starts it in `open`; a Decide To-Do moves on to `deciding` at once.

```sh
atlas put to_do --in PJ-04 --context SC-Atlas-06 --action perform \
  --title "Update the Mac mini to macOS 26.7.3" --instructions -
```

The inbox places it: the Console's product and project filter (Ctrl+P) shows a To-Do
under the project of its inbox, and its product, never by its context. A To-Do Flow
makes when a supervisor hands a run over goes in the inbox of the project the
handed-over item is in, with that item as its context; a hand-over of an item in no
project is refused.

Flow also opens a To-Do for a step of another flow when that step's state declares one
(`present(to_do: [title:, instructions:, values:])`, on a selection whose projection
names a `to_do_field` and a `to_do_in`). Today that is a proposed decision: its decider
gets a Decide To-Do `Decide: <title>`, its proposer a Perform To-Do `Revise: <title>` or
`Answer the question on: <title>`, in the inbox of the project the decision was raised
in, with the decision as its context ([Decide To-Dos](decision-answers.md#decide-to-dos)).
Its page carries the decision's own answers, written on the decision; its own Done /
Decided are not offered. Flow closes it once the decision leaves that step: `done`,
with a note naming where the decision is now, and `closed_by_flow` set, which only Flow
sets and which ends its run. One its owner closed by hand stays closed.

Hand it to a person or agent through its Assignment. Set the optional deadline there;
the To-Do has no separate deadline. The deadline marks assigned work late and does not
close it. Until it is handed on, the configured decider owns it.

The owner of a Perform To-Do (**Do it**) can choose Done with a note on how it was
done, or Won't do with a note on why. The owner of a Decide To-Do (**Decide it**) makes
the choice its context asks for, then chooses Decided with a note on what was chosen, or
Won't decide with a note on why not. Other actors cannot close it. Neither answer is
accepted without a note. Atlas records the note on the To-Do and as the change's cause.
Optional evidence can hold a
link or reference. There is no gate or review: Atlas cannot verify this work.

`done` and `wont_do` end the run. Putting the status back does not start another run;
restarting requires an explicit restart.

The model declares the whole-field instructions section with
`section: [field: :instructions, label: "Instructions", steps: true]`; `steps: true`
shows the field as its numbered steps. Nothing keeps which step is done. This is
generic DSL support;
clients do not name the To-Do kind. An answer can use `"$note"` as a field value to keep
the trimmed answer note, just as `"$now"` keeps the answer time. Facts reads a component
for a choice role only when that role grants update access on the subject's kind.
Stored component links determine that role; a submitted owner link grants no role.
The compiled Facts input mapping carries component definitions, because Rela's public
schema does not include those model rules.

## Steps

The owner sees the instructions as their steps, every step in full, in the TUI, the
Mac app and `atlas get`. Write the instructions in this form:

```text
Why: the hosting bill goes to this account.
1. Open the account.
https://example.com/billing
2. Download the receipt.
> Billing > Invoices > "November > December"
3. Save the receipt in the shared folder.
$ cp ~/Downloads/receipt.pdf ~/Shared/
```

- An optional `Why:` paragraph comes first. It is shown without the `Why:`, as the
  page's intro paragraph, with how long the To-Do has been the owner's.
- Numbered lines (`1.`, `2.`, …) start the steps. Text without numbered steps is
  one step.

A step has four kinds of line, shown in the order they are written:

- **Text**: any other line, the step's own words.
- **Command**: a line starting with `$ `, something to run. It is shown without the
  `$ ` beside a bar, and it is what the copy keys copy.
- **Route**: a line starting with `> `, the way to something in an app, its parts
  separated by ` > `: `> Keychain Access > login > My Certificates`. A part in double
  quotes is one part, even with ` > ` inside, and is shown without its quotes. The TUI
  shows a route as a muted `⌘`, then each part bold in a light colour with a muted `›`
  between them, and wraps a long route at a `›`. The Mac app shows each part as a small
  label with `›` between them. A route is never copied.
- **Link**: a line that is only an http or https address, `https://example.com/billing`.
  An address within other words stays text, as does any other scheme. The TUI shows a
  link as a muted `↗` and its address in the route colour; the Mac app shows it in a
  command's box with an open icon after it, which opens it in the default browser.

Control sends the page as a stack of simple blocks, each client stacking them as it
likes: a `header` (TO DO FOR YOU, the key and the title), a `text` (the why and its
age), one `instruction` per step (its number and its lines), the `answers` (Done and
Won't do, each with a note), the page's other actions (`actions`, quieter), then the details. The same blocks serve other
pages.

In the TUI every step is open, one under the other, their numbers in one column. ↑ and
↓ move a selection (▸) from command or link to the next across all steps:

| Key | Does |
| --- | --- |
| ↓ / ↑ | selects the next or previous command or link |
| `c` | copies the selected command or link |
| `y` | copies all commands of the To-Do, one per line |
| `o` | opens the selected link in the browser |
| `x` / `n` | Done / Won't do, with a note |

The Mac app shows the header on the page, then each step as a card of its own, each
command with a copy icon right after it, each link with an open icon, then the answers
as buttons.

Beside the steps in a wide terminal (under them when narrower, and always under them
in the Mac app, as a recessed card) are the To-Do's details: its key, status, for whom
and from whom since when, what it is about or based on, and its note, evidence and
deadline once filled. Its full text is `atlas get <key>`.

The TUI copies with `pbcopy` when it runs on the Mac itself, and otherwise with OSC 52,
which the terminal must allow. Inside tmux, OSC 52 also needs `set -g set-clipboard on`
or `set -g allow-passthrough on`.

## Isolated verification

The model tests cover selection, owner answers, required notes, instructions, the one
deadline and closed imports. The native fixture
uses a private Rela dataset and Facts process, real Flow reconciliation and projection,
and a private Control listener. It creates work and closes it through the real agent
client, and verifies the actual Console detail screen and agent guidance. It exercises
person and agent owners with both closing outcomes and checks refusals for another
actor and a missing note.

After generation, from `products/software_factory/`, with the pinned Rela binaries already available:

```sh
MIX_ENV=test mix run integration/to_do_native.exs \
  /absolute/writable/private-fixture /absolute/rela-bin
```

The fixture starts and stops its private Rela and Control listener. It installs nothing and does not
use `products/software_factory/environments/test.json` or `products/software_factory/environments/prod.json`. Native execution requires the toolchain and local
socket/process permissions; a sandbox refusal is a verification limit, not a pass.
