# 0008: rela on Postgres, inside rela's own machine

Status: accepted, 2026-12-03 (Melle: "Rela runs on Postgres"; the setup chosen: Postgres inside the existing rela machine, on its volume, listening only locally). Supersedes the file store on Fly from [ADR-0003](0003-test-on-fly.md) once an environment has moved.

## Context

On Fly, `eyra-atlas-test-rela` and `eyra-atlas-rela` serve rela's file store (markdown under `/data/rela`) with `rela-server-headless-sqlite`. rela 26.11.9, the pinned version, also ships a Postgres build: `rela-postgres` (CLI) and `rela-server-headless-postgres`. It reads its database from `RELA_DATABASE_URL`, creates and migrates its schema itself (`rela db migrate`), keeps the audit log as a hash chain in the database, and keeps version history. It has no command that moves a file store into Postgres; `export` → `import` → `audit import` does.

Fly Managed Postgres was considered first. Its clusters live on the organisation's default network, and our apps sit on their own networks (`eyra-atlas-test`, `eyra-atlas-prod`, ADR-0003). From inside `eyra-atlas-test-rela` an MPG host does not resolve, and its address does not answer (report `2026-12-03-rela-postgres-plan.md`). Reaching it would mean new apps, a network bridge, or other orgs.

## Decision

1. **Postgres runs inside each rela machine, beside rela.** It runs from the same image, pinned by digest (`platform/ops/rela.Dockerfile`, `postgres:18.7-bookworm@sha256:…`), as rela is pinned by checksum.
   - Its cluster is `/data/postgres` on the existing volume, beside `/data/rela`.
   - It listens on a unix socket in that folder only: no TCP address and no password, so there is no secret.
   - `RELA_DATABASE_URL` is derived from the folder by `platform/atlas_facts/rela/scripts/postgres.sh`.
   - There are no new apps, no Managed Postgres and no network change.
2. **The folder decides.** With `/data/postgres` the image starts Postgres first (`platform/ops/rela-run.sh`), then `rela-server-headless-postgres` on it. Without it, the image serves the file store as before.
   - Deploying this image changes nothing until an environment is moved.
   - The same rule holds on a Mac: a `postgres/` folder beside a private instance's `rela/` makes it serve Postgres (Postgres.app). Without one, Mac instances, e2e and CI keep the file store or SQLite.
3. **One move per environment, while held:** `platform/ops/rela-to-postgres.sh`, with `--dry-run` first.
   - It exports the file store from a copy and imports it into a new cluster (rela validates every row and lists what it skips), together with the JSONL audit history.
   - It compares the counts per kind and per relation, renames the cluster into place, and ends the hold.
   - `/data/rela` is only read, so it stays the rollback: redeploy the image before, which serves it as it was.
4. **Backups.**
   - A `pg_dump` each night at 02:30 UTC into `/data/backups` (the newest 7), plus Fly's volume snapshots.
   - `atlas-ops fetch-from-fly` and `move-to-fly` carry rela's data as a `pg_dump` and restore it with `pg_restore`. The folder layout matches the volume: `<folder>/rela` holds the description, `<folder>/postgres` the data.
   - A held machine runs Postgres only, so a dump is whole and a restore meets no client.
5. **A Postgres major upgrade is a release step**, because a cluster only opens with its own major version (`postgres.sh` refuses the others): fetch with `--hold` (a dump), deploy the image with the new major, then `move-to-fly` (a new cluster, restored). Minor versions come with the pinned image and need nothing.
6. **Sizes.** Test's rela machine goes from 256 MB to 512 MB: Postgres (32 MB shared buffers, at most 30 connections) beside rela-server does not fit in 256 MB with headroom. Prod's 2 GB stays.

## Consequences

- rela's data on Fly is a database: real transactions, indexed queries, rela's own version history (`rela history`) and an audit log you can verify (`rela audit verify`).
- The machine runs two supervised processes. Either one ending ends the machine, and Fly restarts it, as with rela and its gate before.
- After the move, timestamps (`_updated`) restart at the import, version history and the audit hash chain start there, and rows today's description refuses are skipped and listed. ETags are unchanged, so Facts' versions stay valid.
- Backups stay on the same volume as the data. Fly's volume snapshots, and a fetch to a Mac, keep a copy elsewhere.
