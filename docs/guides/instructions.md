# Instructions

An Instruction is steps for a person or an agent to carry out, inside or outside the
platform (set up an account, rotate a key); its title starts with a verb. Open
Instructions from the Console's browse tab **Instructions** (`g i`) and create one with
a title, an optional why, its steps and the project it is for (`for_project`). Title,
steps and project are required. Atlas assigns the next `IN-NN` id and starts it in
`open`.

```sh
atlas put instruction --in PJ-04 \
  --title "Update the Mac mini to macOS 26.7.3" \
  --why "The Runtime needs the new Xcode." --steps -
```

`--in` links it to its project (`for_project`, its parent). The project places it: the
Console's product and project filter (Ctrl+P) shows its Assignment in the **Inbox**
under that project, and its product.

Its Assignment (`assigned_to`) says who holds it. Set the optional deadline there; the
Instruction has no separate deadline. The deadline marks assigned work late and does
not close it. Until it is assigned, the configured decider owns it.

Its holder sees **Carry it out** and chooses **Finished, carried out** (`x`, label
Carried out) with a note on how it was carried out; the cause is "Finished, carried
out: <note>". There is no Won't do answer. Other actors cannot close it, and it is not
accepted without a note. Atlas records the note on the Instruction and as the change's
cause. Optional evidence can hold a link or reference. There is no gate or review:
Atlas cannot verify this work. (Before part 2 of the Inbox design this answer was
called Done.)

Instead of finishing it, its holder can move it, as on every assigned item; neither
changes its step, only who holds it:

- **Forward** (`f`): to a person or a machinery (never an agent), with an optional
  message and the deadline. It leaves your Inbox and lands in theirs; the cause is
  "Forwarded to {to} by {by}: <message>", and `sent_by` and `forwarded_by` are you.
- **Back to <sender>** (`B`, Shift+b; `b` stays back): only when someone else sent it
  to you (`sent_by`). A reason, Unclear: rewrite it · Not for me · Won't do ·
  Question, and a message (required for Question). The cause is "Back to {to}:
  {reason} — <message>"; `forwarded_by` is cleared.

`done` ends the run. Putting the status back does not start another run; restarting
requires an explicit restart.

The model shows the `steps` field as its numbered steps (`section: [field: :steps, …,
steps: true]`), with the `why` field above them. Nothing keeps which step is done. This
is generic DSL support; clients do not name the Instruction kind. An answer can use
`"$note"` as a field value to keep the trimmed answer note, just as `"$now"` keeps the
answer time.

## Steps

The owner sees the steps every step in full, in the TUI, the Mac app and `atlas get`.
Write the steps in this form:

```text
1. Open the account.
https://example.com/billing
2. Download the receipt.
> Billing > Invoices > "November > December"
3. Save the receipt in the shared folder.
$ cp ~/Downloads/receipt.pdf ~/Shared/
```

- The why is its own field, shown as the page's intro paragraph, with how long the
  Instruction has been the owner's.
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
likes: a `header` (its eyebrow, the key and the title), a `text` (the why and its age),
one `instruction` per step (its number and its lines), the `answers` (Carried out, with
a note), the page's other actions (`actions`, quieter: Forward, Back to <sender>), then the details. The same blocks
serve other pages.

In the TUI every step is open, one under the other, their numbers in one column. ↑ and
↓ move a selection (▸) from command or link to the next across all steps:

| Key | Does |
| --- | --- |
| ↓ / ↑ | selects the next or previous command or link |
| `c` | copies the selected command or link |
| `y` | copies all commands of the Instruction, one per line |
| `o` | opens the selected link in the browser |
| `x` | Finished, carried out, with a note |
| `f` | Forward |
| `B` | Back to <sender> |

The TUI's bottom line is the Instruction's action bar while it is open, beside the
Inbox or on its own, whichever column has the focus, and its keys act on it from the list
too: `■ Carry it out   x Carried out   │   f Forward   B Back to <sender>   ? Keys`.
Update and Delete stay under `?` (docs/design/clients.md §7).

The Mac app shows the header on the page, then each step as a card of its own, each
command with a copy icon right after it, each link with an open icon, then the answers
as buttons.

Beside the steps in a wide terminal (under them when narrower, and always under them
in the Mac app, as a recessed card) are the Instruction's details: its key, status, for
whom and from whom since when, its project, and its note, evidence and deadline once
filled. Its full text is `atlas get <key>`.

The TUI copies with `pbcopy` when it runs on the Mac itself, and otherwise with OSC 52,
which the terminal must allow. Inside tmux, OSC 52 also needs `set -g set-clipboard on`
or `set -g allow-passthrough on`.

## Isolated verification

The model tests cover selection, the holder's Finished, carried out, the required note, steps, the one
deadline and closed imports. The native fixture uses a private Rela dataset and Facts
process, real Flow reconciliation and projection, and a private Control listener. It
creates work and closes it through the real agent client, and verifies the actual
Console detail screen and agent guidance. It exercises person and agent owners and
checks refusals for another actor and a missing note.

After generation, from `products/software_factory/`, with the pinned Rela binaries already available:

```sh
MIX_ENV=test mix run integration/instruction_native.exs \
  /absolute/writable/private-fixture /absolute/rela-bin
```

The fixture starts and stops its private Rela and Control listener. It installs nothing and does not
use `products/software_factory/environments/test.json` or `products/software_factory/environments/prod.json`. Native execution requires the toolchain and local
socket/process permissions; a sandbox refusal is a verification limit, not a pass.

## Migration

This release replaces the To-Do kind (`TD-NN`): open To-Dos become Instructions, still
assigned to whom they were, and the retired kind stays only until the migration has
run; a later release removes it.
