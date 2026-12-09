# Decide by selecting one option

New decisions ask a short question and offer concrete alternatives. Choosing an
alternative makes the decision. An `adopt` option applies only its exact `rule` and
`consequences`, using the existing decider authority. Choosing none ends nothing
(D-0106): its decider sends it back to its sender (None of the options, with a
message) or forwards it (see [Forward, or back to its sender](#forward-or-back-to-its-sender)).
Recommendations and labels never grant permission. Adoption alone starts
existing supersession and follow-through. Classification and supersedes links on
the decision apply to all its adopting options; author the set under that authority.

Create a decision through the existing CLI or creation form. Supply `options` as
JSON; `--options-file` reads it from a file. The private example at
`products/software_factory/e2e/fixtures/decision-options.json` shows the complete format. Each option has a
distinct stable lowercase ID, exact text, details, effect `adopt`, rule and
consequences. A definition holds alternatives only, at least one (one proposal, or
alternatives), and no "no" option: none of the options is a reason to send it back,
so a definition with a `decline` option is refused with "A decision has no 'no'
option; Decline is always available" (the wording predates Back to <sender>…). There
must be one `recommended` ID, first in the options array,
and a short `rationale`. An open decision with a legacy decline option still shows
its question and adopting alternatives; the old decline option is never selectable.
The complete original definition remains in the selection snapshot or offer history.
Any newly supplied definition must omit the decline option.

```sh
atlas put decision --env test --title 'Example storage' \
  --raised_in PJ-02 --decision 'Choose how to store this example' \
  --options-file /path/to/options.json --category product \
  --scope software --reversibility two_way --force direction
```

The example command creates a proposal; it does not select anything. In the TUI,
the recommended alternative is choice 1, followed by the remaining alternatives.
`0` submits the same semantic answer as `1`; it is never a stored alternative.
`2` and `3` choose the second and third alternatives. Invalid numbers, displaying
the recommendation and waiting do not decide. Numeric shortcuts are active only
while browsing; digits remain text in editing contexts. Tabs use Tab/Shift+Tab.
When a page supplies multi-digit shortcuts, type the complete number and press
Enter; Esc cancels the pending number. No timeout submits it.

`options` is one authoritative Facts value owned by its decision. An answer stores
`selected_option`, the exact `selected_definition`, and `selected_revision` together
with existing decided_by/decided_at evidence. Its revision covers the definition
and presented authorization content, including supersedes targets. Editing an
unanswered proposal invalidates old semantic answer calls. Facts independently
checks snapshot membership, revision, typed effect and actor authority, including
direct writes. An answer cannot change its offer or classification while selecting.
A selected definition and selection cannot be rewritten. An offer sent back to its
proposer is unanswered: its proposer may edit it.
Accepted decisions keep the existing permitted no_work, tally and supersession
maintenance without changing what was offered or chosen.

No option entities, parallel database or new event stream are introduced. Facts'
existing retry ledger retains acknowledgements rather than complete old values.
`option_history` therefore retains prior complete offer revisions on the decision,
derived in the same Facts write; callers cannot replace this history. If stored history
is malformed, Facts refuses any write that would replace an offer, including a decline
that adds an alternative, until the history is repaired. The selected snapshot is also
present on the decision itself and survives reload.
Options are optional. A decision created without them, and every historical
decision, keeps its existing rule and status without invented alternatives or
selections; its decider has the same answers (Accept instead of Choose). An
alternative given by a legacy Decline stays in its `alternative` field only.
Decisions that ended `rejected` before D-0106 stay so.

The native model's semantic answer IDs include the displayed revision and stable
option ID. Control shows the offer as a stack of simple blocks (D-0104): a
`header` (YOUR DECISION, the key, the question), a `text` (the rationale, an intro paragraph without a label),
then the options to adopt (contract 0.39.0). One proposal is one `option` card
(`alone`: no answer, badge or number on it, its Rule and Consequences in full) and below it an `answers` block: Accept (`main`, the
proposal's answer). Several alternatives are a card each, the
recommended one first: its number, its text, a badge (`★ Recommended`, or
`melle's alternative` on one a decider added with a legacy Decline), its Rule and Consequences and
its own Choose (the recommended `main`, the rest `other`). Accept or Choose finishes
it; there is no Decline, Ask or Delegate any more. Beside the answers the page has
its Assignment's actions: `f Forward…` and `B Back to <sender>…` (the reasons, with
None of the options while the options are open). Every answer and action says in
full what it does (`help`, contract 0.41.0: a client's tooltip; Forward…: "Forward it
to a person or a machinery, with a message: the step stays as it is, only who holds
it changes"). Every answer sends exactly its option's answer. No Mac button says
what follows its click (no "…", no "· note"). A radio, dropdown or cards renderer can use the same answers
without a model, schema or Flow change. Keyboard shortcuts are projection data.
The TUI invokes a generic declared call and does not recognize decision kinds or
interpret option effects. It draws each option as a filled card (rounded with
half blocks, no lines; without truecolor or with a non-empty `NO_COLOR`, cards
use bars ▌ and ▉ for unselected and selected). In that monochrome mode selection
and focus are also reversed and list state tones are named. With truecolor the
selected card has a primary-tinted surface and is marked ▸; ↑/↓ select an option, starting on the
recommended one, and never answer; Enter answers the selected one exactly as its
key does. The Mac shows each option as a card with its own button; Forward… and
Back to <sender>… are in the window's toolbar after Edit, their tooltip their `help`.

The single-choice mechanism in `products/software_factory/model/generator` (`RelaDSL.DecisionOptions`) is generic:
it knows no decision fields, statuses or wording. A kind passes them in with its
`decision_options` annotation, which `products/software_factory/model/contract/foundation/decision.ex` gives
for decisions. Next to the fields holding the definition, selection, snapshot,
revision and history, the annotation gives `adopt` (which option payload goes into
which field: `rule` into `decision`, `consequences` into `consequences`),
`answered_at` and `answered_by` (`decided_at` and the `decided_by` relation),
`status` (the status field, its open and adopt values, which statuses
may still become superseded, and `returned`: those an unanswered offer is back with
its proposer in, history), `alternative` (the field whose text, written with the legacy revising
status, became a new adopt option), `delegated` (the relation naming who left the
choice to its proposer, legacy), `content` and `content_links` (the fields and
relations an offer revision covers), `legacy_fingerprint` (the gate fingerprint
that decisions without options keep matching) and `errors` (the wording of the
refusals; the DSL has neutral fallbacks).

Private native acceptance is `products/software_factory/e2e/decision_choices_native.exs`, run from
`products/software_factory/model/contract` with the supported Elixir and `mix run --no-start`, the assigned
private scratch path and prepared Rela bin directory. It creates only private
fixture actors/data. Read its current delivery evidence for execution status;
source code alone is not evidence of a passed terminal/persistence proof.

Some pages where the owner decides also carry a `panel` block, declared per state
by the kind's `panel(...)` rule; Control fills it and names no kinds. ◆ TO ACCEPT
(a use case or scene in accepting) lists what is to be built, with What / Done /
Needs per item. ◆ TO MERGE (an issue in merging) shows CI, the review's verdict and
GitHub's state, with only the keys the page has (open on GitHub, full review).
Every answer is one of the page's existing actions with its own key; Not
accepted is `n`, and a no answer opens the note form. Stuck work (a panel with
`choose`) is no panel but the same stack as a decision: YOUR DECISION and its
title, the task, the failed attempt and how long it has been stuck, the recorded
failure in a "What went wrong" text with role error (Mac: a red-tinted card; TUI:
a card, its heading in the error colour), then each answer as an `option`, the
first recommended, with what it does (Then), and the agent's log among the other
answers.

## Forward, or back to its sender

A proposed decision's holder (D-0106, part 2 of the Inbox design) finishes it or
moves it; nothing ends it declined, and moving it never changes its step: the run
keeps waiting in **Decide it**.

- **Accept / Choose:** it ends `accepted`, as above (Finished).
- **Forward…** (`f`): to a person or a machinery, never an agent, with an optional
  message and the deadline. Its Assignment's cause is "Forwarded to {to} by {by}:
  <message>", with `sent_by` and `forwarded_by` you. It leaves your Inbox and lands
  in theirs; they may decide it.
- **Back to <sender>…** (`B`, Shift+b; only when someone else sent it to you): a
  reason, Unclear: rewrite it · Not for me · Won't do · Question · None of the
  options (the last only while the options are open), and a message, required for
  Question and None of the options. The cause is "Back to {to}: {reason} —
  <message>"; `forwarded_by` is cleared. Flow wrote the proposer (`proposed_by`) as
  the sender of its move to the decider, so it goes back to them.

Sent back to its proposer, they hold it and improve the proposal or answer the
question (Update: word it, add an alternative to the options), then send it back
(`B`) or forward it (`f`). They never finish it: Control shows them no answers and
Facts refuses `decided_by` = proposer with "its proposer decides it only once it is
forwarded to them; sent back to them, they improve it and send it on"
(`only_target.proposer`). A deliberate Forward hands the decision over: whoever
holds it after a Forward may decide it, its proposer too when it was forwarded to
them on purpose (its Assignment's `forwarded_by` equals `sent_by` and they hold it).
The decider gate and the principle rules are unchanged.

Decline, Ask and Delegate (and the proposer's Propose again and Answer, the
`revising` and `answering` states) were the answers before part 2. A legacy
`delegated_by` (left to its proposer, D-0106) still lets the proposer decide on the
decider's behalf: Facts lets the one the assignment names replace the decider in
`decided_by` only while `delegated_by` names exactly that decider
(`only_target.delegated`), recorded as "decided by coordinator on behalf of ada,
delegated". The old fields (`alternative`, `question`, `answer`, `delegated_by`) stay
as history. A timeout never hands a decision to an agent; the answer limit (48
hours, five minutes on test) still asks the gate again, and whoever holds it keeps it.
