# Decide from the Inbox: accept, forward or send a decision back

A decision created with [single-choice options](decision-options.md) is decided by
selecting an option, and `0` aliases recommended choice `1`. This guide describes the
answers of a decision without options: one created without them, or a historical
one. Existing records are not rewritten to manufacture alternatives or selections.
Both are decided the same way (part 2 of the Inbox design): Accept, or Choose an
option, finishes it; Forward and Back to <sender> only move who holds it. Nothing
ends declined.
The page presents its title, context, rule and consequences before its answers.

A proposed decision that its decider gate gives to a person (`for_person`, or
`for_person_always` for a fixed person rule) is that person's: its own Assignment
is in their **Inbox**, expecting **Decide it**, under the project the decision was
raised in ([Placement](#placement) below). Its page shows the decision's question and
options and offers the answers. The answers come from the flow definition, as for use
cases (IS-Atlas-56, [UC-Atlas-29](uc-atlas-29.md)): actions on the page and in the `?`
legend, for its holder only, and every answer is written on the decision, as you.
Forward and Back to <sender> are the Assignment's own actions, which every assigned
item has (see [instructions.md](instructions.md)).

## Start

```sh
atlas tui --env test
```

## Try

| Step | Keys | What you should see |
|---|---|---|
| A decision for a person | in the **Inbox**: `D-NNNN  <title>  Decide it`, `↵` | **What to do: Decide it**, with **Answers** `a Accept`, and the instruction "Choose an option (Finished). Unclear, a question or none of the options: send it back to its sender with that reason, or forward it to someone else; it waits here meanwhile." Besides them `f Forward`, `B Back to <sender>` (when someone else sent it to you) and `u Update`; there is no `d Delete`. The TUI's bottom line, from the Inbox list too, is its action bar: `◆ Decide it   a Accept   │   f Forward   B Back to <sender>   ? Keys` (Update under `?`). **Deadline** is the time the answer limit ends (`for_person` only). `?` lists the same; the Mac shows each one's `help` as its tooltip. |
| Accept | `a`, `y` | Stored as one change: `status` accepted, `decided_by` you, `decided_at` now, on the decision. Flow moves it to accepted and it leaves your Inbox. |
| Forward | on another one: `f`, a person or a machinery (never an agent) with ←/→, an optional message and deadline, `ctrl-s` | Its Assignment is theirs: "Forwarded to <to> by <you>: <message>", `sent_by` and `forwarded_by` you. It leaves your Inbox and lands in theirs, still **Decide it**: they may decide it. |
| Back to <sender> | `B` (Shift+b; `b` stays back), a reason, a message, `ctrl-s` | Reasons: **Unclear: rewrite it**, **Not for me**, **Won't do**, **Question**, **None of the options** (the last only while a proposal's options are open). Question and None of the options need a message. Its Assignment goes to who sent it to you (`sent_by`), with "Back to <to>: <reason> — <message>"; `forwarded_by` is cleared. The run keeps waiting in **Decide it**. |
| Its proposer improves it | as the proposer, in the **Inbox**: the decision, `↵` | No answers: sent back, they may not finish it. They improve it with `u Update` (word the proposal, add the options or the answer to the question), then `B` to send it back to its decider, or `f` to forward it to someone who decides. Finishing it anyway (an `atlas set … status=accepted`) is refused: "its proposer decides it only once it is forwarded to them; sent back to them, they improve it and send it on". |
| Forwarded to its proposer | the decider: `f`, the proposer, `ctrl-s` | Handed over on purpose (`forwarded_by` equals `sent_by`, and they hold it): now the proposer may decide it, with **Accept**. |
| Update instead | `u`, set Status to accepted, save | Also accepted: setting a deciding status through Update names you as `decided_by` in the same change. Fill **Decided at** yourself there. The proposer rule above applies here too. |
| Not yours | a decision an agent owns (`for_agent`), or one that is someone else's | None of these answers, and no Forward or Back; Update stays. |
| Delete anyway | a client that submits to `/k/decision/D-NNNN/delete` | Not sent; Facts refuses any delete too: "Decisions are an append-only ledger; a decision is never deleted. Record a new one that supersedes it instead." |

A refusal is said in words, for example "It changed since you opened it; open it
again and retry." or "Only the one its decided_by names may make this choice; …".

Decline, Ask and Delegate, the proposer's Propose again and Answer, the `revising` and
`answering` states and the page's Hand to are gone: Back to <sender> with a reason
replaces Decline and Ask, Forward replaces Delegate and Hand to. The old fields
(`alternative`, `question`, `answer`, `delegated_by`, `left_to_proposer`, `returned`)
stay on the decisions that have them, as history.

## Who holds it

- **`for_person`, `for_person_always`:** an `assigned_to` that names a person
  stays: the decider, someone it was forwarded to, or its proposer while it is sent
  back to them. Any other owner, such as the coordinator, is replaced by an earlier
  decider (`decided_by`), else the state default `person/melle`, the deciding person
  in both environments. A running agent turn on it ends first, as with every handover.
- **`for_agent` (left to its proposer by a legacy `delegated_by`):** its proposer:
  `proposed_by`, the person who created it (set on create when a person creates
  it), else the coordinator, which answers on the decision page. Never a worker
  agent.
- **`deciding`, `for_agent_unverified`, accepted, rejected:** as before. The
  subflow owner is the coordinator, and an owner set by hand stays until the state
  changes. Decisions that ended `rejected` before D-0106 stay so.

Flow writes `sent_by` on every move it makes: the supervisor who handed it over, else
the previous holder if a person or machinery, else the decision's proposer
(`proposed_by`). So the decider's **Back to <sender>** goes to its proposer.

## Who may decide

The answers grant no authority. Facts checks the decider gate (`accept_decision`,
version 2) on every write that sets `status` to accepted. A person may always
decide; agents never decide, unless a decider delegated it before part 2 (a legacy
`delegated_by`, D-0106): an agent may then decide only when it is `decided_by` and
a fresh verdict for the decision as written permits it (`delegated`), carrying out
what was delegated; principles and production releases always go to a person. A
timeout never hands a decision to an agent.

On top of the gate, the proposer rule (`only_target.proposer` on `decided_by`, from
`products/software_factory/model/contract/compositions/atlas_eyra.ex`): its proposer
may not decide it while it was sent back to them, only once it was forwarded to them on
purpose (its Assignment's `forwarded_by` equals its `sent_by`, names someone else, and
they hold it), or a legacy `delegated_by` that names someone else left it to them. Facts
checks it on every write that decides, not only one that newly links them.

What these rules read is guarded too:

- `decided_by` is taken, to oneself, only in the write that accepts or rejects; a person
  may take it in anyone's place, so nobody blocks a decider by claiming it first, while
  an agent never replaces someone else (it sets it only while it is empty). A write that
  only links it is refused.
- `delegated_by` is history: only the migration writes it, so no person or agent sets
  the gate's `delegated` evidence or leaves a decision to themselves.
- `sent_by` and `forwarded_by` change only in a write that moves `assigned_to`: to the
  writer, by its current holder moving it to someone else, or to nobody; Flow and the
  migration name any sender. Every such move is checked, even when it names the keys
  they already have, and a move that leaves them out clears them.

## Placement

A decision names where its question came up: `raised_in`, a project, scene, use case or
issue. Facts requires it when a decision is created (`atlas put decision --raised_in
IS-Atlas-NN …`, or the TUI's create form); decisions made before stay as they are.
`raised_in` only places it in the Inbox: where an accepted decision lands in the
decision record is `decision_for_project` or `decision_for_product`, as before.

- Its Assignment shows under the project `raised_in` reaches: the project itself, else
  up the item's parents (issue → use case → scene → project). The Console's product and
  project filter (Ctrl+P) shows it under that project only; point `raised_in` at an item
  of another project and it moves there.
- A decision raised nowhere, or in an item in no project, is still in its holder's Inbox,
  under no project.
- Its Assignment is the one item in the Inbox for every state of the decide run: it
  expects Decide it, whoever holds it; Forward and Back to <sender> move it on.

## Deadline

While a decision waits in `for_person`, Flow writes the run's `no_answer` due
time on its assignment's **Deadline** (48 hours in prod, five minutes in test).
The decision shows `late` after it, and Flow asks the gate again; whoever holds it
keeps it. In every other state Flow clears it. On decisions, Flow owns this field, so
a deadline set by hand does not stay. `for_person_always` never times out and shows
no deadline.

## How it works

- **Flow contract** (`products/software_factory/model/contract/foundation/decision.ex`): the person states declare
  `owner … default: {:person, config: :decider, producer: :decided_by}, preserve_kind: :person`,
  and `present(answers: [@accept], instructions: …)`. Accept is `change: %{self: :decided_by, values: …}`
  (`"$now"` is filled when it is sent; `self` names the relation the sender is linked by).
  `for_person` has `deadline: :no_answer`. Sent back, the run stays in its state.
- **Assignment contract** (`products/software_factory/model/contract/foundation/assignment.ex`):
  `assigned_to` declares `forward` (`f`, to a person or machinery, `with: [:deadline]`,
  `sender: :sent_by`, `forwarded: :forwarded_by`) and `back` (`B`, `sender: :sent_by`,
  its `reasons`, `message: true` on Question and None of the options, `options: true`
  on the last).
- **Control** (`platform/atlas_control/lib/atlas_control/pages/assign.ex`): an answer is
  `/k/:kind/:key/answer/:answer`, a confirm or a note form; Forward and Back to
  <sender>… are the Assignment's forms. Submitting reads the fact again and checks that
  you still hold it in that state. The proposer holding it sent back gets no answers.
- **Facts:** a kind with `delete_error` (here `decision`, declared in
  `products/software_factory/model/contract/foundation/decision.ex` and generated into `products/software_factory/model/targets/rela/atlas.json`) refuses every delete with that sentence.
  Control then offers no `d`. `only_target.proposer` refuses a proposer's decision
  while it is sent back to them.
- **Runs:** a run keeps its flow and state by name (D-0102), so a live decide run
  continues where it is: state, entry, deadlines and pending work stay. Flow then
  reprojects the owner and the deadline.

## Prod at merge

Deploy as usual: restart the core; rela gets the regenerated description. Live
decide runs continue on boot without moving. The release closes the open Decide,
Revise and Answer To-Dos earlier releases opened (migration); their decisions are in
the Inbox again through their own Assignment. Decisions made before `raised_in`
existed list under no project.
