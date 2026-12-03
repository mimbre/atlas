#!/usr/bin/env bash
# atlas-ops move-to-fly: copy an environment's data from this Mac to its apps on Fly
# (IS-Atlas-26, IS-Atlas-79). bin/atlas-ops runs it for an environment whose settings have a
# "fly" section.
#
#   atlas-ops move-to-fly --env test|prod [--from <folder>] [--dry-run] [--replace-live]
#
# <folder> holds rela/ (rela's data folder) and beam/ (Facts' own data), as
# ~/.local/share/atlas/<env> does; by default the folder in the settings' fly.move_from.
# Point --from at a backup of it to move from the backup.
#
#  1. Checks, and sends nothing when one fails: rela/ and beam/ are there; no rela serves
#     rela/ right now (a copy of a store in use can catch a half-written file); this build's
#     description describes all of its data (what `atlas-ops restart` checks too); and counts
#     the items per kind and the links per relation (every Assignment, every accepted_by).
#  2. Sends rela/ to the rela app and beam/ to the core app, as /data/incoming/<name>.tar.gz.
#  3. Restarts both machines, rela first. At boot platform/ops/apply-move.sh moves what was there
#     to /data/before-move/<time>-<name> (kept), puts the copy in its place, writes the
#     manifest of what arrived (platform/ops/manifest.sh: every file and its SHA-256), and ends a
#     hold (atlas-ops fetch-from-fly --hold).
#  4. Compares, item by item: the manifests on Fly with those of what was sent, for rela/
#     and beam/, and the counts on Fly with step 1.
#
# Data in Postgres (ADR-0008): a folder with postgres/ beside rela/ (as fetch-from-fly
# makes it, and a private instance migrates it) goes as a pg_dump instead of rela/. Its
# environment must be on Postgres too and held (fetch-from-fly --hold): the held machine runs
# Postgres only, which restores the dump (the database before is kept in
# /data/before-move/<time>-rela.dump), then the hold ends; beam/ moves as above.
#
# --dry-run does step 1, shows what Fly holds now, and sends nothing. When the
# environment's clients already use Fly ("in_use" is not false), Fly's data is the live
# one, and a real run needs --replace-live.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd -P)"
app="${ATLAS_FLY_APP:?run through bin/atlas-ops move-to-fly}"
rela_app="${ATLAS_FLY_RELA_APP:?run through bin/atlas-ops move-to-fly}"
env="${ATLAS_ENV:?run through bin/atlas-ops move-to-fly}"
from="${ATLAS_MOVE_FROM:-}"
dry=""
replace_live=""
while [ $# -gt 0 ]; do
  case "$1" in
    --from) [ -n "${2:-}" ] || { echo "move-to-fly: --from needs a folder" >&2; exit 2; }; from="$2"; shift 2 ;;
    --from=?*) from="${1#--from=}"; shift ;;
    --dry-run) dry=1; shift ;;
    --replace-live) replace_live=1; shift ;;
    *) echo "move-to-fly: unknown option $1; see atlas-ops --help" >&2; exit 2 ;;
  esac
done
fail() { echo "move-to-fly: $*" >&2; exit 1; }
if [ -z "$dry" ] && [ "${ATLAS_FLY_IN_USE:-true}" != false ] && [ -z "$replace_live" ]; then
  fail "$env's clients use Fly, so its data there is the live one; to replace it (it is kept in /data/before-move), add --replace-live"
fi
from="${from/#\~/$HOME}"
[ -n "$from" ] && [ -d "$from" ] || fail "no folder to move from ($from)"
from="$(cd "$from" && pwd -P)"

echo "From:  $from (this Mac)"
echo "To:    $rela_app (rela/) and $app (beam/), on Fly"
echo

# 1. Checks.
scripts="$root/platform/atlas_facts/rela/scripts"
scripts_remote=/app/platform/atlas_facts/rela/scripts
postgres=""
[ ! -d "$from/postgres" ] || postgres=1
[ -d "$from/rela/entities" ] || [ -e "$from/rela/.rela/rela.db" ] || [ -n "$postgres" ] || fail "$from/rela has no rela data (no entities/, SQLite database or postgres/ beside it)"
[ -d "$from/beam" ] || fail "$from/beam is missing: Facts' own data (who set each link, which facts were answered) moves too"

# Also recognize a pre-upgrade server: copying its live dataset is still unsafe.
serving="$(pgrep -fl "rela-server(-headless-(sqlite|postgres))? -project $from/rela( |$)" 2>/dev/null || true)"
if [ -n "$serving" ]; then
  pid="${serving%% *}"
  if [ -z "$dry" ]; then
    fail "a rela still serves $from/rela (pid $pid); stop it first, or move from a backup with --from"
  fi
  echo "Note:  a rela still serves $from/rela (pid $pid); a real run refuses until it is stopped, or use --from <backup>"
fi

# Stage stopped stores before any SQLite-aware check can rebuild their SHM.
# The receipt describes the raw archive, not the subsequently opened check tree.
tmp="$(mktemp -d "${TMPDIR:-/tmp}/atlas-move.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
check_data="$from/rela"
names=(rela beam)
# Postgres data goes as a dump of the stopped database (below), not as rela/.
[ -z "$postgres" ] || names=(beam)
if [ -z "$serving" ]; then
  for name in "${names[@]}"; do
    COPYFILE_DISABLE=1 tar -czf "$tmp/$name.tar.gz" --exclude '*.log' --exclude '*.pid' -C "$from/$name" .
    mkdir -p "$tmp/sent/$name"
    tar -xzf "$tmp/$name.tar.gz" -C "$tmp/sent/$name"
    "$root/platform/ops/manifest.sh" "$tmp/sent/$name" >"$tmp/$name.manifest"
  done
  [ -n "$postgres" ] || check_data="$tmp/sent/rela"
else
  # Only a dry run reaches here. Existing checks use coherent online backup;
  # never raw-copy a live DB/WAL. Logical reads may reconstruct live SHM.
  echo "Note: live checks use online snapshots; SQLite may rebuild SHM without changing persisted data"
fi

# The pinned rela, for the description check; installed beside the tunnel's files.
bin="${ATLAS_FLY_LOCAL:?}/bin"
ATLAS_RELA_BIN="$bin" "$scripts/start-test.sh" install ${postgres:+postgres} >&2
started=""
if [ -n "$postgres" ]; then
  # The folder's Postgres answers for the checks and the dump; stopped again after, when started here.
  bash "$scripts/postgres.sh" answers "$from/postgres" || started=1
  bash "$scripts/postgres.sh" start "$from/postgres"
fi
if ! orphans="$(ATLAS_RELA_DATA="$check_data" ATLAS_RELA_BIN="$bin" "$root/platform/atlas_facts/rela/scripts/description.sh" fits)"; then
  echo "move-to-fly: this build's description no longer describes data in $from/rela:" >&2
  echo "$orphans" | sed 's/^/  /' >&2
  fail "migrate that data first, on this Mac, then move it"
fi
empty="$(echo "$orphans" | sed -n 's/^\([^ ]*\) (empty, removed after deploy)$/\1/p' | tr '\n' ' ')"
[ -z "$empty" ] || echo "Check: removed fields that hold nothing, removed once moved: $empty"
echo "Check: this build's description describes all of it"

here="$(ATLAS_RELA_BIN="$bin" "$root/platform/ops/counts.sh" "$check_data")"
if [ -n "$postgres" ]; then
  [ -n "$dry" ] || bash "$scripts/postgres.sh" dump "$from/postgres" "$tmp/rela.dump"
  [ -z "$started" ] || bash "$scripts/postgres.sh" stop "$from/postgres"
fi

# The checks above are this Mac's; from here on it talks to Fly.
fly="$(command -v fly || command -v flyctl)" || fail "install flyctl first (brew install flyctl), then: fly auth login"
remote() { "$fly" ssh console -q -a "$1" -C "$2" 2>/dev/null | tr -d '\r'; }
if [ -e "$from/rela/.rela/rela.db" ]; then
  remote "$rela_app" "test -x /app/bin/rela-server-headless-sqlite && test -x /app/bin/rela-sqlite && command -v sqlite3 >/dev/null" >/dev/null ||
    fail "SQLite data needs the headless SQLite image and its native tools at the destination; deploy that image before moving this store"
fi
# Postgres data only goes to an environment on Postgres, and file data only to one that is not.
remote_postgres=""
if remote "$rela_app" "test -d /data/postgres" >/dev/null; then remote_postgres=1; fi
if [ -n "$postgres" ] && [ -z "$remote_postgres" ]; then
  fail "$from holds Postgres data, but $rela_app is not on Postgres (platform/ops/rela-to-postgres.sh moves it)"
elif [ -z "$postgres" ] && [ -n "$remote_postgres" ]; then
  fail "$rela_app is on Postgres: move a folder with postgres/ beside rela/, as atlas-ops fetch-from-fly makes it"
elif [ -n "$postgres" ] && [ -z "$dry" ]; then
  remote "$rela_app" "test -e /data/hold" >/dev/null ||
    fail "$rela_app is not held; Postgres data is restored while nothing serves: atlas-ops fetch-from-fly --env $env --to <backup> --hold first"
fi
if ! there="$(remote "$rela_app" "/app/platform/ops/counts.sh /data/rela")"; then
  fail "could not count the destination data; nothing sent (check its native tools and store first)"
fi
echo
echo "Here, to send:"
echo "$here" | sed 's/^/  /'
echo "On Fly now (a real run keeps it there in /data/before-move):"
echo "$there" | sed 's/^/  /'
echo

if [ -n "$dry" ]; then
  echo "Dry run: nothing sent. A real run sends this, restarts $rela_app and $app, and checks every file and count."
  exit 0
fi

# 2. Send the original staged archives unchanged. The check tree may have a rebuilt
# SHM; neither the archives nor their pre-validation manifests are regenerated.
# A half-sent archive is never applied: it is renamed only once complete.
send() { # app name
  echo "Sending $2/ to $1 ($(du -h "$tmp/$2.tar.gz" | cut -f1 | tr -d ' '), $(wc -l <"$tmp/$2.manifest" | tr -d ' ') files)"
  "$fly" ssh console -q -a "$1" -C "mkdir -p /data/incoming" >/dev/null
  "$fly" ssh sftp put -a "$1" "$tmp/$2.tar.gz" "/data/incoming/$2.tar.gz.part" >/dev/null
  "$fly" ssh console -q -a "$1" -C "mv /data/incoming/$2.tar.gz.part /data/incoming/$2.tar.gz" >/dev/null
}
if [ -n "$postgres" ]; then
  # Restored by the held machine's Postgres; rela, still held, does not run.
  echo "Sending rela's Postgres to $rela_app as a dump ($(du -h "$tmp/rela.dump" | cut -f1 | tr -d ' '))"
  "$fly" ssh console -q -a "$rela_app" -C "mkdir -p /data/incoming" >/dev/null
  "$fly" ssh sftp put -a "$rela_app" "$tmp/rela.dump" /data/incoming/rela.dump.part >/dev/null
  "$fly" ssh console -q -a "$rela_app" -C "mv /data/incoming/rela.dump.part /data/incoming/rela.dump" >/dev/null
  sent="$(shasum -a 256 "$tmp/rela.dump" | cut -d ' ' -f 1)"
  arrived="$(remote "$rela_app" "sha256sum /data/incoming/rela.dump" | cut -d ' ' -f 1)"
  [ "$sent" = "$arrived" ] || fail "the dump on $rela_app differs from the one sent; nothing restored, still held"
  echo "Check: the dump arrived as sent (SHA-256)"
  remote "$rela_app" "sh -c '$scripts_remote/postgres.sh wait /data/postgres && $scripts_remote/postgres.sh restore /data/postgres /data/incoming/rela.dump && rm -f /data/incoming/rela.dump /data/hold'" | sed 's/^/  /' ||
    fail "$rela_app did not restore the dump; still held, its database as before (fly logs -a $rela_app)"
else
  send "$rela_app" rela
fi
send "$app" beam

# 3. Restart, rela first, so the core starts on the moved data.
machine() { "$fly" status -a "$1" --json | jq -r '.Machines[0].id'; }
passing() { "$fly" status -a "$1" --json | jq -e '.Machines[0] | .state == "started" and all(.checks[]?; .status == "passing")' >/dev/null; }
for target in "$rela_app" "$app"; do
  echo "Restarting $target"
  "$fly" machine restart "$(machine "$target")" -a "$target" --skip-health-checks >/dev/null
  for _ in $(seq 1 60); do passing "$target" && break; sleep 2; done
  passing "$target" || fail "$target did not come back; see: fly logs -a $target"
done

# 4. Compare: every file, then the counts.
problems=""
pairs=("$rela_app:rela" "$app:beam")
[ -z "$postgres" ] || pairs=("$app:beam")
for pair in "${pairs[@]}"; do
  target="${pair%%:*}" name="${pair##*:}"
  remote "$target" "cat /data/$name.manifest" >"$tmp/$name.arrived"
  if cmp -s "$tmp/$name.manifest" "$tmp/$name.arrived"; then
    echo "Check: every file of $name/ arrived as sent ($(wc -l <"$tmp/$name.manifest" | tr -d ' ') files, SHA-256)"
  else
    echo "move-to-fly: $name/ on $target differs from what was sent:" >&2
    diff "$tmp/$name.manifest" "$tmp/$name.arrived" | head -20 >&2 || true
    problems=1
  fi
done
there="$(remote "$rela_app" "/app/platform/ops/counts.sh /data/rela")"
if [ "$here" = "$there" ]; then
  echo "Check: the counts per kind and per relation on Fly are the ones sent:"
  echo "$there" | sed 's/^/  /'
else
  echo "move-to-fly: the counts on Fly differ from the ones sent:" >&2
  diff <(echo "$here") <(echo "$there") >&2 || true
  problems=1
fi
[ -z "$problems" ] || fail "the earlier data on Fly is in /data/before-move on both apps"
if [ -n "$empty" ]; then
  removed="$("$fly" ssh console -q -a "$rela_app" -C "env ATLAS_RELA_DATA=/data/rela ATLAS_RELA_BIN=/app/bin /app/platform/atlas_facts/rela/scripts/description.sh gc $empty" 2>&1 | tr -d '\r')" ||
    fail "rela's gc did not remove the empty fields $empty: $removed"
  echo "Removed the empty fields with rela's gc:"
  echo "$removed" | sed 's/^/  /'
fi

echo "Moved. The earlier data on Fly is in /data/before-move."
if [ "${ATLAS_FLY_IN_USE:-true}" = false ]; then
  echo "$env's clients still use this Mac's core. Switch them once you have checked the move:"
  echo "  in products/software_factory/environments/$env.json set \"fly\": {\"in_use\": true} and \"control\": {\"port\": <the tunnel's port on this Mac>} (docs/guides/prod.md)"
fi
