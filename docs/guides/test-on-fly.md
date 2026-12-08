# Atlas test on Fly

Test's core (Bus, Facts, Flow, Control) and its rela run on Fly, in organisation eyra, on test's own private network; nothing of it has a public address. Runtime and the agents stay on the MacBook. Why two apps and how they connect: `docs/adr/0003-test-on-fly.md` (IS-Atlas-26).

| | App | Machine | Data |
|---|---|---|---|
| Core | `eyra-atlas-test` | shared-cpu-1x, 512 MB, ams | volume `core_data` at `/data` (Facts' own: `/data/beam`) |
| rela | `eyra-atlas-test-rela` | shared-cpu-1x, 512 MB, ams (256 MB until Postgres came beside rela) | volume `rela_data` at `/data`: `/data/rela`, and once moved `/data/postgres` and `/data/backups` (`docs/guides/prod.md`, "Postgres beside rela") |

## Use it

The default commands below still use the shared Fly tunnel. Optional Control-only TLS
selection is `ATLAS_CONTROL_ENDPOINT=tls://<full-node-name>.tail8263c4.ts.net:<port>`;
it reaches only the explicitly selected TLS endpoint and never falls back. Empty or
invalid values and certificate/hostname failures refuse the connection before hello
or grants. Unset it to restore the default. The optional server startup is disabled
by default and has not been activated or verified on Fly. Its separate policy,
certificate, enrollment prerequisites and rollback are documented in
[prod.md](prod.md#optional-control-tls-ingress-not-activated); test activation needs
the same explicit exposure review. Bus/Runtime and `atlas-ops` retain their existing
paths.

```sh
atlas tui --env test        # opens the tunnel to test's Control on Fly, then the TUI
atlas list scene --env test # the agents' commands too; each opens the tunnel when it is closed
atlas-ops status --env test        # the tunnel, and both apps' machines, checks and deployed build
atlas-ops logs --env test          # the core's log on Fly (rela's: fly logs -a eyra-atlas-test-rela)
atlas-ops tunnel close --env test  # closes this Mac's tunnel; test keeps running on Fly
```

The tunnel is `fly proxy 7693:7691 -a eyra-atlas-test`, flyctl's WireGuard into test's network, running in the background like the core used to. It needs flyctl logged in to organisation eyra (`fly auth whoami`); nothing else on the Mac (no VPN, no root). Its files are in `~/.local/share/atlas/test-on-fly/`.

Before passing the tunnel to a client, the launcher checks a read-only Control
handshake, not only the local port. An existing tunnel is shared by every client on
the Mac, so a slow Control does not drop it: after three failed hellos (10 s each) it is
reopened only if its `fly proxy` has died or its port no longer accepts; otherwise the
launcher says `Control is slow or not answering through the tunnel` and goes on. It waits
up to a minute for a new proxy to reach Control. `status` reports a broken
upstream as unavailable even if flyctl still listens locally. This restarts no Fly
machine and replays no client writes. A hello refusal is left to the client to
report; a handshake alone does not prove Facts/rela health.

`atlas-ops up`, `stop` and `restart` refuse for test: a merge to develop deploys test (CI job `deploy-test`, which runs `platform/ops/deploy.sh test`):

Test deployment waits for the focused generator, contract, core, TUI and agent jobs,
not the full native end-to-end suite. End-to-end checks still run independently;
production deployment continues to require them. Data compatibility checks, paired
deployment serialization and the deployed read-only smoke remain mandatory.
When the merged tree already passed every test job (on its pull request), those jobs are
skipped and test deploys right away; see `docs/guides/prod.md`, "CI tests a tree once".

1. `bin/generate model`: the model's targets (the Rela project both images carry), generated with the pinned rela; they are not kept in git, so every deploy writes them from the tree it deploys.
2. On rela's machine, on a copy of its data: does this build's description describe all of it? When it does not, nothing is deployed and test keeps its build; that data needs a migration first (below).
3. The open runs (neither completed nor ended, from rela's own API on loopback): does this build's model keep the flow and state of every one the running core's model has (`platform/ops/runs-fit.py`, the running model from the deployed core, the new one from `mix model.flows --env test`)? A run continues by its flow's and state's names (D-0102), so removing or renaming a flow or a state goes through only once no run is in it. When one is, nothing is deployed and the job lists those runs: let them finish or move on, then deploy again.
4. rela, then the core.
5. A smoke check that reads only (`platform/ops/smoke.sh test`).

The test deployment job serializes the entire rela/core pair without cancelling
an in-flight update. Pending jobs queue instead of replacing one another. After
acquiring its slot, `platform/ops/deploy-test-current.sh` compares the checkout/build label
with the current authenticated `origin/develop` head. A stale job exits successfully
without any Fly operations; unresolved or inconsistent identities fail closed.
Every current tested develop head deploys, including a client-only change: an
earlier Fly-changing job may have skipped itself as stale. This can redeploy an
unchanged Fly tree. If develop advances after admission, the admitted pair
finishes normally and the newer head deploys afterward. The CI slot does not
serialize direct invocations of `deploy.sh`; do not run those concurrently with CI.
Production is unchanged.

A successful stale skip is not delivery evidence: confirm the intended paired
image labels, manifest checks and positive smoke result in the deployment log.

The deployment verifies the packaged description manifest on both apps before smoke.

Compatibility preflight uses the same `platform/atlas_facts/rela/scripts/fits.sh` and data snapshot helper as local startup. A first-upgrade image with legacy files and only `/app/bin/rela` needs no `sqlite3`, SQLite CLI or package installation: the flat-schema check uses that existing filesystem CLI. For a SQLite store, preflight requires native `sqlite3` and stages the hash-pinned current tools in `/tmp/next/bin`, leaving the old image's installed binaries untouched. If native `sqlite3` is absent, deployment refuses with a prerequisite error. Provision it through a reviewed image/held-store operations path before retrying; preflight never installs live packages. New images include Debian's `sqlite3` package.

SQLite fits/counts use read-only native online backup, then native export from a private project containing the original description. They do not directly export the active server or copy its DB/WAL/SHM independently. Validation applies the proposed schema to the exported view and refuses removed populated fields, kinds or relations. Transfer counts therefore count real SQLite entities/links rather than empty markdown directories. Moving SQLite data also requires a headless SQLite destination image with its native tools. Archive transfer itself still uses the existing stopped-service holds/ownership protocol and complete file manifests; the private view is only for checking/counting, never a replacement archive.

A removed field that holds nothing (`null`, `~`, `""` or `''` in every entity that has it, as Facts leaves a cleared field) does not refuse: fits reports it as `kind.field (empty, removed after deploy)`. Once the new pair runs (and once `move-to-fly` has moved data), the script runs `description.sh gc` on the rela machine: rela's own `rela migrate gc --scan`, then `--apply`, only when the orphans rela lists are exactly those empty fields, and it logs what rela deleted.

Smoke checks the image label and reads Control's advertised kinds. Ordinary kinds
must return successful lists. Kinds mapped by the packaged description's guidance
roles must instead return CLI exit 2 with the exact typed Facts code
`exact_identity_required`. A timeout, missing code, malformed JSON, unavailable
backend, unknown kind, or unexpected list success fails smoke with the kind and cause.
It never infers a code from the human error text or skips a kind without probing it.

This verifies the deployed scoped-read guard and the Control/CLI path, without
enumerating restricted collections or creating live guidance facts. It does not prove
positive scoped reads of stored guidance on the deployed environment. Actual Facts
tests use private synthetic execution, interaction and receipt records to prove valid
exact/execution/parent scopes, invalid scopes and writer authority separately. Private
composition tests run smoke's client against the real CLI, Control, Facts and rela.

Facts failure codes pass through the existing failure confirm's optional `code` field
and CLI JSON errors. Human text and exit statuses stay the same. Clients that ignore
the optional field keep working; smoke fails closed if an older server drops the code.

`atlas-ops status --env test` shows the build as the image label `develop-<commit>`. Prod is deployed the same way from master: `docs/guides/prod.md`.

## Test-only worker access

Test's settings add them, not the model: `control.workers` (the grants) in `products/software_factory/environments/test/core.json`,
which test's core runs on, and in `products/software_factory/environments/test.json` for a local test instance;
`config/runtime.exs` hands them to Control. The Machines tab is the model's (it replaced
the Workers tab the settings added). Production's settings grant the same
with only `melle` as reader and submitter (`docs/guides/prod.md`). In test, named actors `melle` and `releasewriter` may read and
submit; `releaseviewer` may only read. All other actors remain denied. A listed actor must still exist in
Facts; the grant does not create a person or authenticate a new identity.

Test enables release RPC only on loopback (`atlas@localhost`, loopback EPMD and
distribution sockets), reachable administratively through Fly SSH. This permits
synthetic execution fixtures to use the real Bus/Facts admission path without
exposing a remote Runtime writer endpoint or changing production distribution.
Fixture scripts must first require `AtlasBus.environment() == "test"`, use distinct
fixture keys and stop/end only their own synthetic turns. Immutable guidance and
receipt evidence remains retained; no raw deletion bypass is used for cleanup.

## The secrets CI needs

Two repository secrets, one deploy token per app (each can manage only its own app):

```sh
fly tokens create deploy -a eyra-atlas-test -n "eyra/atlas CI"        # secret FLY_API_TOKEN_TEST
fly tokens create deploy -a eyra-atlas-test-rela -n "eyra/atlas CI"   # secret FLY_API_TOKEN_TEST_RELA
```

Until both are there, the deploy job fails on its first step and names the missing one.

## Move data from the MacBook

Test's data moved on 3 Nov 2026 (from `~/.local/share/atlas/test-backup-20261103T204658Z-before-fly`). A move works the same any time, from a folder with `rela/` and `beam/`:

```sh
atlas-ops move-to-fly --env test --from <folder> --dry-run                   # checks and counts; sends nothing
atlas-ops move-to-fly --env test --from <folder> --replace-live              # the move
```

1. The dry run checks that this build's description describes all of that data, and counts the items per kind and the links per relation. It also shows what Fly holds now.
2. The move sends both folders and restarts rela, then the core. The copy is put in place at boot, before anything serves it.
3. It compares the result item by item. Every file must arrive as sent (SHA-256 of each, both apps), and the counts on Fly must be the ones sent.
4. What Fly held before stays there, in `/data/before-move/` on both apps.

`--replace-live` is needed because test's clients use Fly: the data there is the live one. A move refuses while a rela on this Mac still serves the folder.

## Back up the data on Fly

```sh
atlas-ops fetch-from-fly --env test --to ~/.local/share/atlas/test-backup-$(date -u +%Y%m%dT%H%M%SZ)
```

It first refuses, changing nothing, when either app already has a hold or a pending move (`/data/incoming/<name>.tar.gz`): a restart would end that hold or apply that move. It holds both apps for about a minute: the machines stay up but serve nothing, so the copy is whole. It then copies `/data/rela` and `/data/beam` into `<folder>/rela` and `<folder>/beam`, the layout `move-to-fly` takes back. Last, it releases both apps.

Once test is on Postgres (`docs/guides/prod.md`, "Postgres beside rela", the same for test), rela's data comes as a `pg_dump`, `<folder>/rela.dump`, restored into `<folder>/postgres` when this Mac has Postgres 18 (Postgres.app). Each night the machine also keeps a dump in `/data/backups`.

## A migration

A migration command (today `atlas migrate-done-owner`) reads rela on the Mac, so `atlas` refuses it for an environment on Fly. A migration runs on a copy, on the Mac, as it always has, and the migrated copy goes back:

1. **Hold and copy.** `atlas-ops fetch-from-fly --env test --to <folder> --hold`. Test on Fly now serves nothing, so nothing writes to it during the migration. The TUI says Control does not answer.
2. **Migrate the copy on a private instance.**
   - Write a settings file like `products/software_factory/environments/test.json` without `"fly"`, with `rela.data`, `rela.bin` and `facts.data` pointing into `<folder>`, and with free ports.
   - Run the migration with `ATLAS_ENV_FILE=<that file>`, exactly as its guide says, for example `atlas migrate-done-owner --env test --dry-run`, then the real run.
   - It runs on the build the migration expects; a private instance never meets the Mac's or Fly's.
   - Start that instance first with `atlas-ops restart --env test`, and stop it after with `atlas-ops stop --rela --env test`, with the same `ATLAS_ENV_FILE`.
   - On Postgres, the folder has `postgres/` beside `rela/`, and a private instance on it starts that Postgres itself (`platform/atlas_facts/rela/scripts/postgres.sh`); `atlas-ops stop --rela` stops it again.
3. **Deploy the build the migrated data needs.** Merge its pull request (or re-run `deploy-test`). A held environment is deployed without health checks or smoke check, and serves nothing yet.
4. **Bring it back.** `atlas-ops move-to-fly --env test --from <folder> --replace-live`. That checks every file and count, and ends the hold: test serves the migrated data on the new build.

If the deploy in step 3 comes first while test is not held, `platform/ops/deploy.sh` refuses it: it names the data the new description does not describe, and test keeps its build. Then start at step 1.

A hold ends without a move with `fly ssh console -a <app> -C "rm /data/hold"` on both apps, then `fly machine restart` (rela first).

### Reviewed Atlas scene grouping

`platform/ops/backfill-atlas-scenes.py` uses Control to organize the 19 reviewed scenes into seven projects, with Atlas as product, MAKE as initiating program and Explore as each project's current maturity. It does not change scene pipeline phases, accept anything, recreate deleted scenes, or alter orphaned runs or inputs.

Work only on a fresh isolated copy with a backup retained separately. The model from PR #892 must be available on the private instance. Follow step 2 above, using `env: "test"`, a loopback Control host and a free nonstandard port; unset `ATLAS_CONTROL_ENDPOINT`. Ensure no other writer, including Flow, can modify the selected scenes during the operation: the checks and individual Control writes are not an atomic transaction. A settings file cannot itself prove the instance points at a copy; the operator must establish that before running.

```sh
python3 platform/ops/backfill-atlas-scenes.py --env-file /absolute/path/to/private.json
python3 platform/ops/backfill-atlas-scenes.py --env-file /absolute/path/to/private.json --apply
python3 platform/ops/backfill-atlas-scenes.py --env-file /absolute/path/to/private.json
```

The first command is read-only and shows the mapping and current scene acceptances. Compare these with the fresh source and reviewed grouping before applying. Apply refuses missing scenes, ambiguous names, mismatched projects and conflicting assignments; it can be rerun after an interrupted write. It rereads scene values and links before writing and verifies them after, except for the intended `in_project` links. Review the backup and resulting copy, including all links, acceptance and historical records, before considering any transfer. The script does not check historical records or provide a transactional compare-and-set. Production deployment or transfer requires separate explicit authorization; neither a preview nor a successful copy run grants it.
For production, only after separate authorization, deploy the model, retain a verified backup, verify the production target and fresh scene IDs and acceptances, and ensure the affected data has no concurrent writers. The operator must independently establish these prerequisites; the confirmation flag is an attestation, not a check that they occurred. Unset both `ATLAS_ENV_FILE` and `ATLAS_CONTROL_ENDPOINT`, and use the normal production CLI credentials and grants:

```sh
python3 platform/ops/backfill-atlas-scenes.py --production
python3 platform/ops/backfill-atlas-scenes.py --production --apply --confirm-production-prerequisites
python3 platform/ops/backfill-atlas-scenes.py --production
```

Production selection refuses an overridden environment file or an unexpected repository production target. A failed or interrupted apply can leave partial changes; inspect the refusal and the fresh preview before rerunning. The reads and writes are separate Control requests, not a transaction or compare-and-set. Do not apply while another writer can change these scenes, projects, product or program.

### Instructions replace To-Dos

Release B removes `platform/ops/migrate-to-dos.py` with the To-Do kind: run every step below from a release A checkout (the merge of #900), before release B is merged.

Two releases. Release A adds the Instruction kind (IN-…) and keeps the retired To-Do kind (TD-…), its `in_inbox` and `context`, the Assignment's `to_do` field and the `to_do` flow, so its deploy passes both checks. Release B removes them. `platform/ops/migrate-to-dos.py` moves the data in between, through Control, writing as the migration:

- To-Dos Flow made (a step's "Decide: …", "Revise: …", "Answer the question on: …", a hand-over's "Pick up …") are deleted. The preview names why for each: `closed_by_flow`, an Assignment's `to_do` naming it, or its `in_inbox`/`context` set by Flow.
- A hand-over's open "Pick up …" To-Do whose subject's run is open and supervised by nobody is the holder's only sign the subject waits for them. The preview lists each under `pending_hand_overs` (To-Do, subject, holder, run), and apply refuses while there is one. Once the subject is picked up (or its run ended), its To-Do is deleted like the others.
- Every other To-Do becomes an Instruction: its title; its instructions' lead (without "Why:") as `why`, the rest as `steps`; its status (Won't do becomes Done, the note starting "Won't do: "), note and evidence; `for_project` from `in_inbox` (none: give `--project PJ-…`, else it refuses and names them); its Assignment's `assigned_to` and deadline, with a cause naming where they came from. Control picks the IN- key; the preview shows the expected one.
- Then the To-Do is deleted (its Assignment and links with it), every Assignment's `to_do` is cleared, and Flow ends the deleted To-Dos' runs (`subject_removed`). Apply checks all of that after; rerun it after an interruption.

1. **Deploy release A** (merge to develop). Both checks pass.
2. **Rehearse on a private copy**, on the release A checkout: `atlas-ops fetch-from-fly --env test --to <folder>`, a private settings file as in step 2 of "A migration" (no `"fly"`, free ports, data in `<folder>`), `ATLAS_ENV_FILE=<file> atlas-ops restart --env test`, then:
   ```sh
   python3 platform/ops/migrate-to-dos.py --env-file <file>            # preview: writes nothing
   python3 platform/ops/migrate-to-dos.py --env-file <file> --apply
   python3 platform/ops/migrate-to-dos.py --env-file <file>            # nothing left to do
   ```
   Stop it (`atlas-ops stop --rela --env test`, same `ATLAS_ENV_FILE`). On the release B checkout, `atlas-ops move-to-fly --env test --from <folder> --dry-run` checks that B's description describes the migrated copy; it sends nothing.
3. **Run it on test** (unset `ATLAS_ENV_FILE`; `atlas` opens the tunnel). First the preview; for each of its `pending_hand_overs`, have the holder pick the subject up (or its supervisor pick it up again), until the preview lists none. Then:
   ```sh
   python3 platform/ops/migrate-to-dos.py --test
   python3 platform/ops/migrate-to-dos.py --test --apply
   python3 platform/ops/migrate-to-dos.py --test
   ```
   The last preview must list nothing to convert, delete or clear, and no open `to_do` run. Check the Instructions in the Inbox (`atlas list instruction --env test`).
4. **Deploy release B** (merge to develop). Skipped step 3, the deploy refuses and test keeps release A: the description check names `to_dos (a kind this build has no more)`, the relations `in_inbox` and `context`, and `assignment.to_do`; runs-fit names every open run of flow `to_do`. Run step 3, then re-run `deploy-test`.

Prod: `docs/guides/prod.md`, "Instructions replace To-Dos".


## When something is wrong

- `atlas-ops status --env test`: a machine not `started`, or a check not passing.
- `atlas-ops logs --env test`, `fly logs -a eyra-atlas-test-rela`.
- A deploy refused before it starts: this build's description does not describe data rela holds on Fly. The job names it; test keeps its build. Migrate it (above).
- Held: the machines log `held: /data/hold is there`. A `fetch-from-fly --hold` is waiting for its `move-to-fly`.
- `fly ssh console -a eyra-atlas-test-rela` opens a shell on rela's machine; its data is in `/data/rela`.

<sub>Written by an AI agent (Codex · GPT-6, herdr-projects atlas · t-0027).</sub>
