# Versioned description

`schema.yaml` selects native rela 26.11.9 includes. Foundation owns actors,
Assignments and turns; optional foundation audit owns requests/steps; module
`software` owns Issue/PR and compatibility fields; module `eyra` owns Scene/Use Case and
hierarchy/acceptance. The composition owns the complete `assignment` relation.
Includes are relative to the selected schema root, including nested includes.
Every definition has one owner; no overrides or property augmentation.

Operational scripts require Python 3.9+ and PyYAML. In a virtual environment:

```sh
python3 -m venv ~/.local/share/atlas/config-python
~/.local/share/atlas/config-python/bin/pip install -r platform/atlas_facts/rela/scripts/requirements.txt
export ATLAS_CONFIG_PYTHON="$HOME/.local/share/atlas/config-python/bin/python"
```

For ordinary `atlas` commands, an executable `.venv-config/bin/python` at the
repository root is discovered automatically when `ATLAS_CONFIG_PYTHON` is unset.
Create it from the repository root with `python3 -m venv .venv-config`, then run
`.venv-config/bin/pip install -r platform/atlas_facts/rela/scripts/requirements.txt`. No activation is
needed. An explicit override takes precedence; otherwise the existing `python3`
fallback remains for CI and Fly. Direct scripts can still use the override above.

CI installs the pinned requirement; the rela image uses Debian's `python3-yaml`.
Startup copies the selected closure, comparison checks every included byte, and
`description.sh fits` scans a private data view against the resolved description. Old included
files may remain on disk, but only the selected closure is loaded. Data folders
are never part of packaging. Fly preflight uses a resolved flat equivalent so it
also works against the previous deployed image, which has no Python. The new
image starts rela with native includes. No data migration is needed.

Run `python3 -m unittest discover -s platform/atlas_facts/rela/tests -v`, pinned `rela --project rela
validate`, and private e2e before delivery. `tests/fixtures/baseline-schema.yaml`
is the delivered #79 schema: tests lock definitions and property/form order.

**Generated from the model.** Every file of the Rela project
(`products/software_factory/model/targets/rela/`) but `data-entry.yaml` and
`schedules.yaml` (rela-server's settings) and `scripts/github.lua` is written by
`mix model.gen` from the model in `products/software_factory/model/contract` (Rela DSL
design, slice 2): `schema.yaml`, `modules/**/schema.yaml`,
`compositions/atlas-eyra/bindings.yaml`, `acl.yaml`, `atlas.json`, `flow-runtime.json`,
`flows.yaml` and `atlas.manifest.json`. They are build output, not kept in git: a build
writes them first, and nothing compares them. Change the concept, module or composition
that declares the definition, then generate:

```sh
bin/generate model   # write products/software_factory/model/targets/rela/ and products/software_factory/model/targets/
```

`bin/generate model` runs `mix model.gen` with the pinned rela (start-test.sh's version,
installed into `${XDG_CACHE_HOME:-~/.cache}/atlas/rela-<version>` when missing), which
validates the generated description with the generated `flows.yaml` and draws the
diagrams. `atlas-ops restart` and `up`, `bin/atlas-dev`, `platform/ops/deploy.sh` and the
CI jobs whose tests read the project run it before they start or build. A file under
`modules/` or `compositions/` that the model does not write is left over: the task
removes it. The model's checks are those the assembler had, now at compile time of the
composition: each `atlas.json` leaf has one author (even identical duplicates fail), no key
without a construct, no dangling fields, relations, types or values, no ambiguous parents
or shortcut collisions. Actor existence is reconciled by Flow.

The schema YAML keeps the one style of slice 0, which the writer now holds: two-space
block maps and block lists (`- ` at the key's indent), no anchors or aliases, a plain
scalar where that is safe and a single-quoted one otherwise, never folded across lines,
multi-line text as a `|` block, no blank lines. The order is the concept order: a
module's file holds its concepts' types, then their entities, then their relations, in
the order the module lists the concepts; properties keep their form order. `atlas.json`
is written with sorted keys, so its bytes depend only on what the model says.

`flows.yaml` holds the subflows; `acl.yaml` the roles the flows name, so rela can check
them. Rela defines and checks the flows; Atlas Flow runs them (D-0068). Neither file is
part of the selected closure, so startup never copies them into a running rela's data
(which runs without an `acl.yaml`, and would refuse flows that name roles). Neither
image holds `products/software_factory/model/targets/rela/flows.yaml`: Flow runs the compiled model (`products/software_factory/model/contract`), whose
subflows are the flows Rela checks. `flow-runtime.json` maps the durable runs.
`atlas.json` and `flow-runtime.json` are proofs only: no component reads them (D-0083).
Facts runs the compiled model and, at boot, refuses a rela whose served schema is not
the one the model was built with (`rela_schema/0`).

The internal Facts boundary (`platform/atlas_facts/boundary`) declares the existing
single-fact plain read. After the composed models compile, `bin/generate model` passes
the selected model modules to `platform/atlas_facts/boundary/generate.exs`, which calls
`AtlasFacts.Boundary.Generator.generate/3` to generate separate Elixir targets under
the Facts boundary's `targets/` from their schemas. Production selects the Atlas Eyra
composition; other Mix environments also select the Foundation and Incident profiles.
Facts compiles those targets and selects one for its configured composition; the model
generator and contract contain no boundary generation. Collection names come from the
model rather than a second schema. Facts enables the generated collection resolver only
when its collections agree with the configured model; otherwise it uses the existing
description lookup without refusing startup. The existing Facts–Rela schema check
ensures a published description matches that model. Unknown kinds and an unavailable
description keep the existing lookup and error path. The trusted Bus ingress retains
stored values, links, versions, sender identity and read-after-write ordering.
Regenerate after changing the model. This is not a direct co-located API; that needs
a separately designed trusted caller context. Other operations keep their Bus paths.

`atlas.manifest.json` records the hash of every file of the selected closure and of
`data-entry.yaml` and of `flows.yaml` (`flows`). Startup and images check the packaged
hashes against it without needing Elixir or PyYAML in the core image (`scripts/verify.py`).
Packaging copies the same closure and generated extension, never work facts. Fly delivery
checks both image labels/provenance against the manifest the deploy generated, and rela's
copied schema, before client smoke, with each app's own token. This is an internal
consistency check within the existing merge-driven promotion route.

The private foundation-only and incident compositions are profiles of the model
(`products/software_factory/model/contract/profiles`, compiled with `MIX_ENV=test` only); the e2e writes one with
`mix model.gen --contract Model.Profiles.Foundation --out DIR`. They are dependency
proofs, not installed workflows. Foundation omits audit/software/`eyra`; incident reuses
foundation/audit/software and selects independent person service resolution, with no
Scene, Use Case or accepted_by. Its e2e uses private stores, Control, a GitHub stand-in
and Runtime stub only. Existing populated `eyra` stores cannot switch to these fixtures;
fits must continue refusing stranded data.

Atlas pins Rela 26.11.9: the headless SQLite archive supplies `rela-server-headless-sqlite`, the generic archive supplies `rela` for validation/schema generation, and the SQLite archive supplies `rela-sqlite` for private exports. Only those three executables are extracted; both UI-server variants are excluded. Archive and executable SHA-256 hashes are checked on Darwin arm64 and Linux amd64. Missing or different executables are reinstalled even at the same version; download/checksum failures stop startup. PID/log names remain `rela-server.pid` and `rela-server.log`.

`scripts/data.sh` provides the shared data view for fits and transfer counts. An existing `.rela/rela.db` takes precedence over markdown. For SQLite it uses native `sqlite3 -readonly` online backup, copies original configuration without live DB/WAL/SHM, and invokes `rela-sqlite db dump --data` from that private project's **cwd**. Export must succeed completely before validation begins. The proposed flat description is applied only to a separate exported-data copy; the generic CLI validates it, scans populated orphan fields, and checks removed kinds/relations. Offline startup checks compatibility before replacing configuration too. The old Python fits implementation is removed; callers use `description.sh fits` (or the shared flat `scripts/fits.sh` for old-image preflight).

Native `sqlite3` is required only for SQLite data. macOS supplies `/usr/bin/sqlite3`; supported Linux installations need the `sqlite3` package. The Fly image and CI provision it explicitly. Missing source/tools, failed backup, partial export and scan/validation errors fail closed. Legacy files remain supported without either SQLite tool, and a private export never replaces or converts the original store.

**Postgres beside the data (ADR-0008).** When a `postgres/` folder lies beside the data folder (on Fly, `/data/postgres` beside `/data/rela`, made once by `platform/ops/rela-to-postgres.sh`), the data is in that Postgres, and `start-test.sh` serves it with `rela-server-headless-postgres`. `scripts/postgres.sh` runs that Postgres: a unix socket in its folder only, no TCP and no password; `postgres.sh for <data>` gives the `RELA_DATABASE_URL`. `start-test.sh install postgres` (the Fly image) also installs the pinned `rela-postgres` and `rela-server-headless-postgres`, checked like the others; nothing else fetches them. `data.sh` reads Postgres through `rela-postgres export`, imported into a private SQLite project, whose `db dump --data` gives the same markdown view; so fits and counts work unchanged. A start on Postgres checks fits only when the description changes, because that check reads the whole database. Without a `postgres/` folder nothing changes: Mac instances, e2e and CI keep the file store or SQLite.
