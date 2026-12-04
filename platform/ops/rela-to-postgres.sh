#!/usr/bin/env bash
# One time per environment, on its rela machine while it is held: move rela's file store
# (/data/rela) into the Postgres beside it (/data/postgres, ADR-0008). Until this runs, the
# image keeps serving the file store; once /data/postgres is there, it serves Postgres.
#
#   fly ssh console -a <rela app> -C "/app/platform/ops/rela-to-postgres.sh --dry-run"
#   fly ssh console -a <rela app> -C "/app/platform/ops/rela-to-postgres.sh [--allow-skips]"
#
#  1. Refuses unless the machine is held (atlas-ops fetch-from-fly --hold: nothing serves or
#     writes) and has no /data/postgres yet.
#  2. Counts the items per kind and links per relation of the file store (counts.sh), and
#     exports it with rela's own CLI from a copy: /data/rela is only read, so it stays the
#     rollback (the image before this one serves it as it is).
#  3. Into a new cluster (the dry run's in a temporary folder, the real one's in
#     /data/postgres.new): rela-postgres db migrate, import (rela validates every row; a row
#     today's description refuses is listed and skipped) and audit import (the JSONL
#     history; the database's hash chain starts here).
#  4. Counts the database the same way. Any difference stops it, the hold kept, unless
#     --allow-skips accepts the skipped rows it listed.
#  5. The real run renames /data/postgres.new to /data/postgres and ends rela's hold; then
#     restart rela's machine, end the core's hold (rm /data/hold on the core's machine) and
#     restart the core (fly machine restart), as fetch-from-fly's release does.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd -P)"
scripts="$root/platform/atlas_facts/rela/scripts"
data="${ATLAS_RELA_DATA:-/data/rela}"
bin="${ATLAS_RELA_BIN:-/app/bin}"
hold="${ATLAS_HOLD_FILE:-/data/hold}"
postgres="$(dirname "$data")/postgres"
dry=""
allow=""
for arg in "$@"; do
  case "$arg" in
    --dry-run) dry=1 ;;
    --allow-skips) allow=1 ;;
    *) echo "rela-to-postgres: unknown option $arg (--dry-run, --allow-skips)" >&2; exit 2 ;;
  esac
done
fail() { echo "rela-to-postgres: $*" >&2; exit 1; }

# 1.
[ -e "$hold" ] || fail "not held; hold first (atlas-ops fetch-from-fly --env <env> --to <backup> --hold), so nothing writes during the move"
[ ! -e "$postgres" ] || fail "$postgres exists: this environment is on Postgres already"
[ -d "$data" ] || fail "no rela data at $data"
for tool in rela rela-postgres rela-sqlite; do [ -x "$bin/$tool" ] || fail "missing pinned $tool in $bin"; done
unset RELA_DATABASE_URL RELA_PROJECT

work="$(mktemp -d "${TMPDIR:-/tmp}/rela-to-postgres.XXXXXX")"
# Postgres runs as its own user on Fly; it must reach a temporary cluster here.
chmod 755 "$work"
if [ -n "$dry" ]; then target="$work/postgres"; else target="$postgres.new"; rm -rf "$target"; fi
cleanup() {
  bash "$scripts/postgres.sh" stop "$target" >/dev/null 2>&1 || true
  if [ -n "$dry" ] || [ ! -e "$postgres" ]; then rm -rf "$target"; fi
  rm -rf "$work"
}
trap cleanup EXIT

# 2. The file store, counted and exported from a copy.
before="$(ATLAS_RELA_BIN="$bin" bash "$root/platform/ops/counts.sh" "$data")"
ATLAS_RELA_BIN="$bin" bash "$scripts/data.sh" snapshot "$data" "$work/snapshot" >/dev/null
config() { # a folder with the description only
  mkdir -p "$1"
  tar -C "$data" --exclude='./.rela' --exclude='./entities' --exclude='./relations' --exclude='./attachments' -cf - . | tar -C "$1" -xf -
}
config "$work/source"
for part in entities relations attachments; do
  if [ -d "$work/snapshot/markdown/$part" ]; then cp -R "$work/snapshot/markdown/$part" "$work/source/"; fi
done
(cd "$work/source" && "$bin/rela" --project "$work/source" --quiet export --all --with-relations -f json) >"$work/export.json"
python3 -c 'import json, sys; d = json.load(open(sys.argv[1])); print("Exported the file store: %d entities, %d relations" % (len(d.get("entities") or []), len(d.get("relations") or [])))' "$work/export.json"

# 3. Into a new cluster.
bash "$scripts/postgres.sh" init "$target"
bash "$scripts/postgres.sh" start "$target"
export RELA_DATABASE_URL
RELA_DATABASE_URL="$(bash "$scripts/postgres.sh" url "$target")"
config "$work/project"
pg() { (cd "$work/project" && "$bin/rela-postgres" --project "$work/project" --quiet "$@") 2> >(grep -v 'level=INFO' >&2); }
pg db migrate
echo "Import (rela validates every row):"
pg import "$work/export.json" --skip-errors | sed 's/^/  /'
if compgen -G "$data/.rela/audit/*.jsonl" >/dev/null; then
  echo "Audit history:"
  pg audit import "$data/.rela/audit/" | sed 's/^/  /'
  pg audit verify | sed 's/^/  /'
fi

# 4. The same counts, from the database.
after="$(ATLAS_RELA_BIN="$bin" bash "$root/platform/ops/counts.sh" "$work/project")"
bash "$scripts/postgres.sh" stop "$target"
echo "Counts per kind and per relation, file store -> Postgres:"
if [ "$before" = "$after" ]; then
  echo "$after" | sed 's/^/  /'
  echo "Check: the same"
else
  diff <(echo "$before") <(echo "$after") | sed 's/^/  /' || true
  if [ -z "$allow" ]; then
    fail "the counts differ (above; the rows the import skipped are listed above it). Nothing changed; still held. Accept those skips with --allow-skips"
  fi
  echo "Accepted with --allow-skips: the rows listed as skipped above are not in Postgres"
fi

if [ -n "$dry" ]; then
  echo "Dry run: nothing changed; still held. The real run does the same into $postgres."
  exit 0
fi

# 5.
mv "$target" "$postgres"
rm -f "$hold"
echo "Moved: rela's data is in $postgres; $data stays as it was (the rollback)."
echo "The core's machine is still held (fetch-from-fly --hold holds both apps). Now:"
echo "  1. restart this machine: fly machine restart <id> -a <rela app> (fly status -a <rela app>)"
echo "  2. end the core's hold:  fly ssh console -a <core app> -C \"rm /data/hold\""
echo "  3. restart the core:     fly machine restart <id> -a <core app>"
