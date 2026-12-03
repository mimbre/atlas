#!/usr/bin/env bash
# rela of an Atlas environment on Fly: its data on the volume (/data/rela, or, once moved
# by platform/ops/rela-to-postgres.sh, the Postgres in /data/postgres beside it), this
# image's description. The app has no public address; on the environment's private network
# only the core may use it (IS-Atlas-80): rela listens on loopback, and rela-gate.py, on the
# private network, passes on only what carries the core's credential ($ATLAS_RELA_TOKEN,
# a Fly secret of both apps). The same start-test.sh as on a Mac, with other folders.
#
# With /data/postgres this machine runs Postgres too (ADR-0008): first, on a unix socket
# only (scripts/postgres.sh), then rela on it, and a nightly pg_dump into /data/backups.
set -euo pipefail
postgres=/data/postgres
scripts=/app/platform/atlas_facts/rela/scripts

/app/platform/ops/apply-move.sh rela

# Held (atlas-ops fetch-from-fly --hold, for a migration on a copy): the machine stays up, so
# its data can be read and a move can arrive, but nothing serves or writes it. A move ends
# the hold (apply-move.sh); so does: fly ssh console -C "rm /data/hold", then a restart.
# Postgres serves while held, so its data can be dumped and restored; rela does not. A
# Postgres that does not start (another major version: a release step, docs/guides/prod.md)
# leaves the machine up, so the folder can be fixed over ssh.
if [ -e /data/hold ]; then
  echo "held: /data/hold is there; not starting rela until a move ends the hold"
  if [ -d "$postgres" ]; then
    "$scripts/postgres.sh" serve "$postgres" &
    db=$!
    trap 'kill -INT "$db" 2>/dev/null || true; wait "$db" 2>/dev/null || true; exit 143' TERM INT
    wait "$db" || echo "held: Postgres in $postgres stopped or did not start (above)"
  fi
  exec sleep infinity
fi

port="${ATLAS_RELA_PORT:-7690}"
inner=$((port + 1))

# rela's own GitHub sync (scripts/github.lua, run by rela's scheduler) reads GitHub's API
# and, when the app has the Fly secret GITHUB_TOKEN, that token as rela secrets: written
# to the project's .rela/secrets.yaml (only the owner may read it), never printed, and
# kept from rela's environment. Only the app with the Fly secret GITHUB_WRITE=true (prod's
# rela, never test's: both read the same repositories) writes to GitHub: closing the pull
# of an issue closed in Atlas and each pull request recorded to close (its close_reason:
# superseded by a Retry, its issue removed; never one found by its branch name), which
# also needs the token's Pull requests write permission; a refused close is logged and
# written to the issue's pr_close_failure or the pull request's close_failure. Without a
# token it reads GitHub anonymously.
mkdir -p /data/rela/.rela
(
  umask 077
  {
    echo 'github_api: "https://api.github.com"'
    if [ -n "${GITHUB_TOKEN:-}" ]; then printf 'github_token: "%s"\n' "$GITHUB_TOKEN"; fi
    if [ "${GITHUB_WRITE:-}" = "true" ]; then echo 'github_write: "true"'; fi
  } > /data/rela/.rela/secrets.yaml
)

pids=()
if [ -d "$postgres" ]; then
  "$scripts/postgres.sh" serve "$postgres" &
  db=$!
  "$scripts/postgres.sh" wait "$postgres"
  "$scripts/postgres.sh" nightly "$postgres" /data/backups &
  nightly=$!
  pids+=("$nightly")
fi

# start-test checks existing SQLite, Postgres or legacy data before changing its
# description, including boot after a move. It refuses when that data needs a migration first.
env -u ATLAS_RELA_TOKEN -u GITHUB_TOKEN -u GITHUB_WRITE ATLAS_RELA_DATA=/data/rela ATLAS_RELA_BIN=/app/bin ATLAS_RELA_PORT="$inner" \
  "$scripts/start-test.sh" &
rela=$!
python3 /app/platform/ops/rela-gate.py "$port" "$inner" &
gate=$!
pids+=("$rela" "$gate")

# Any one ending ends the machine (Fly restarts it); a stop stops rela cleanly, then Postgres.
stop() {
  kill -TERM "${pids[@]}" 2>/dev/null || true
  wait "$rela" 2>/dev/null || true
  if [ -n "${db:-}" ]; then kill -INT "$db" 2>/dev/null || true; wait "$db" 2>/dev/null || true; fi
}
trap 'stop; exit 143' TERM INT
status=1
wait -n "${pids[@]}" ${db:+"$db"} || status=$?
stop
exit "$status"
