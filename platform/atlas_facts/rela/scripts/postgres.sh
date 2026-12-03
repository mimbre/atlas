#!/usr/bin/env bash
# rela's Postgres, beside its data: <folder>/postgres next to <folder>/rela (on Fly,
# /data/postgres next to /data/rela on the rela app's volume). It serves only on a unix
# socket in that folder: no TCP address and no password, so there is no secret. A folder
# without postgres/ keeps rela's file store (a Mac's own instance, e2e, CI, and every
# environment until its move to Postgres, platform/ops/rela-to-postgres.sh).
#
#   postgres.sh for DATA          the RELA_DATABASE_URL for rela's data folder DATA: the
#                                 environment's RELA_DATABASE_URL, else <DATA>/../postgres's
#                                 when that folder exists, else nothing (the file store)
#   postgres.sh url DIR           the RELA_DATABASE_URL of the Postgres in DIR
#   postgres.sh init DIR          a new cluster in DIR (it must not exist) with the database rela
#   postgres.sh serve DIR         run it in the foreground (on Fly, platform/ops/rela-run.sh)
#   postgres.sh start|stop DIR    in the background (a Mac, or a one-time step); start waits
#                                 until it answers, and only waits when it is starting already
#   postgres.sh wait DIR          wait until it answers (up to a minute)
#   postgres.sh answers DIR       exit 0 when it answers now
#   postgres.sh holds URL         exit 0 when the database holds an entity, 1 when not
#   postgres.sh dump DIR FILE     pg_dump (custom format) of the database rela into FILE
#   postgres.sh restore DIR FILE  the database rela becomes FILE's; the one before is kept
#                                 as <DIR>/../before-move/<time>-rela.dump. Nothing may be
#                                 connected (a held machine, or rela stopped)
#   postgres.sh nightly DIR BACKUPS   a dump each night at 02:30 UTC into BACKUPS, the
#                                 newest 7 kept (with Fly's own volume snapshots)
#
# The binaries are the pinned image's (platform/ops/rela.Dockerfile); on a Mac, those on
# PATH, else Postgres.app's. The cluster's major version must be theirs: a major upgrade is
# a release step, dump and restore (docs/guides/prod.md, "Postgres beside rela").
set -euo pipefail

op="${1:-}"
fail() { echo "postgres: $*" >&2; exit 1; }
if ! command -v pg_ctl >/dev/null && [ -x /Applications/Postgres.app/Contents/Versions/latest/bin/pg_ctl ]; then
  PATH="/Applications/Postgres.app/Contents/Versions/latest/bin:$PATH"
fi

if [ "$op" = for ]; then
  data="${2:?usage: postgres.sh for DATA}"
  if [ -n "${RELA_DATABASE_URL:-}" ]; then echo "$RELA_DATABASE_URL"; exit 0; fi
  dir="$(dirname "$data")/postgres"
  [ -d "$dir" ] || exit 0
  op=url
  set -- url "$(cd "$dir" && pwd)"
fi
if [ "$op" = holds ]; then
  # 0: it holds data, 1: it holds none, 2: it could not be asked (as data.sh present).
  url="${2:?usage: postgres.sh holds URL}"
  unasked() { echo "postgres: could not ask the database whether it holds data" >&2; exit 2; }
  answer="$(psql "$url" -X -Atq -v ON_ERROR_STOP=1 -c "select to_regclass('entities') is not null")" || unasked
  [ "$answer" = t ] || exit 1
  answer="$(psql "$url" -X -Atq -v ON_ERROR_STOP=1 -c "select exists (select 1 from entities)")" || unasked
  [ "$answer" = t ] && exit 0 || exit 1
fi

dir="${2:?usage: postgres.sh $op DIR}"
case "$dir" in /*) ;; *) dir="$(pwd)/$dir" ;; esac
db=rela
# The Postgres major version this release runs: platform/ops/rela.Dockerfile's base image.
# A new cluster is made only with it; change both together (a major upgrade, docs/guides/prod.md).
pinned=18
url() { printf 'postgres://postgres@/%s?host=%s&sslmode=disable\n' "$db" "$dir"; }
# Postgres never runs as root: on Fly (root) its processes run as the image's postgres user.
as_pg() { if [ "$(id -u)" = 0 ]; then gosu postgres "$@"; else "$@"; fi; }
ready() { pg_isready -q -h "$dir" -U postgres -d postgres; }
major() { postgres -V | sed -E 's/^[^0-9]*([0-9]+).*/\1/'; }
# Settings live here, not on the volume: a deploy changes them. Rewritten before each start.
settings() {
  cat >"$dir/atlas.conf" <<EOF
# Written by platform/atlas_facts/rela/scripts/postgres.sh before each start; edit there.
listen_addresses = ''
unix_socket_directories = '$dir'
unix_socket_permissions = 0700
max_connections = 30
shared_buffers = 32MB
max_wal_size = 256MB
min_wal_size = 64MB
EOF
  [ "$(id -u)" != 0 ] || chown postgres:postgres "$dir/atlas.conf"
}
same_major() {
  [ -f "$dir/PG_VERSION" ] || fail "$dir holds no Postgres cluster"
  local have want
  have="$(cat "$dir/PG_VERSION")" want="$(major)"
  [ "$have" = "$want" ] ||
    fail "$dir is a Postgres $have cluster and these binaries are Postgres $want: a major upgrade is a dump and restore (docs/guides/prod.md, \"Postgres beside rela\")"
}
wait_ready() {
  for _ in $(seq 1 60); do ready && return 0; sleep 1; done
  fail "Postgres in $dir did not answer within a minute"
}

case "$op" in
  url) url ;;
  init)
    [ ! -e "$dir" ] || fail "$dir exists already"
    [ "$(major)" = "$pinned" ] ||
      fail "these binaries are Postgres $(major) and this release's are Postgres $pinned (platform/ops/rela.Dockerfile); install Postgres $pinned (on a Mac: Postgres.app). Nothing was made"
    mkdir -p "$dir"
    chmod 700 "$dir"
    [ "$(id -u)" != 0 ] || chown postgres:postgres "$dir"
    as_pg initdb -D "$dir" -U postgres --auth=trust -E UTF8 --no-locale >/dev/null
    echo "include_if_exists = 'atlas.conf'" >>"$dir/postgresql.conf"
    settings
    as_pg pg_ctl -D "$dir" -l "$dir/postgres.log" -w start >/dev/null
    psql -X -q -h "$dir" -U postgres -d postgres -v ON_ERROR_STOP=1 -c "create database $db" ||
      { as_pg pg_ctl -D "$dir" -m fast -w stop >/dev/null; fail "could not create the database $db"; }
    as_pg pg_ctl -D "$dir" -m fast -w stop >/dev/null
    echo "postgres: a new Postgres $(major) cluster in $dir, database $db"
    ;;
  serve)
    same_major
    settings
    if [ "$(id -u)" = 0 ]; then exec gosu postgres postgres -D "$dir"; else exec postgres -D "$dir"; fi
    ;;
  start)
    same_major
    ready && exit 0
    # Not running per pg_ctl (no postmaster.pid, or a stale one after a crash): start it.
    # Running but not answering yet (the supervised one starting): wait for it.
    if ! as_pg pg_ctl -D "$dir" status >/dev/null 2>&1; then
      settings
      as_pg pg_ctl -D "$dir" -l "$dir/postgres.log" -w start >/dev/null
    fi
    wait_ready
    ;;
  wait) wait_ready ;;
  answers) ready ;;
  stop)
    as_pg pg_ctl -D "$dir" status >/dev/null 2>&1 || exit 0
    as_pg pg_ctl -D "$dir" -m fast -w stop >/dev/null
    ;;
  dump)
    file="${3:?usage: postgres.sh dump DIR FILE}"
    pg_dump -h "$dir" -U postgres -d "$db" -Fc --no-owner --no-acl -f "$file.part" ||
      { rm -f "$file.part"; fail "pg_dump of $dir failed; nothing written to $file"; }
    mv "$file.part" "$file"
    ;;
  restore)
    file="${3:?usage: postgres.sh restore DIR FILE}"
    [ -f "$file" ] || fail "no dump at $file"
    pg_restore --list "$file" >/dev/null || fail "$file is not a pg_dump archive"
    export PGOPTIONS="-c client_min_messages=warning"
    if [ "$(psql -X -Atq -h "$dir" -U postgres -d "$db" -c "select to_regclass('entities') is not null" 2>/dev/null)" = t ]; then
      kept="$(dirname "$dir")/before-move/$(date -u +%Y%m%dT%H%M%SZ)-rela.dump"
      mkdir -p "$(dirname "$kept")"
      "$0" dump "$dir" "$kept"
      echo "postgres: kept the database before as $kept"
    fi
    # Into a new database first: a failed restore leaves the one before in place.
    psql -X -q -h "$dir" -U postgres -d postgres -v ON_ERROR_STOP=1 -c "drop database if exists ${db}_restore" -c "create database ${db}_restore"
    pg_restore -h "$dir" -U postgres -d "${db}_restore" --no-owner --no-acl --exit-on-error --single-transaction "$file"
    psql -X -q -h "$dir" -U postgres -d postgres -v ON_ERROR_STOP=1 -c "drop database if exists $db" -c "alter database ${db}_restore rename to $db"
    echo "postgres: the database $db is now $file's"
    ;;
  nightly)
    backups="${3:?usage: postgres.sh nightly DIR BACKUPS}"
    mkdir -p "$backups"
    while true; do
      now="$(date -u +%s)"
      wait_s=$(( (9000 - now % 86400 + 86400) % 86400 ))
      sleep "$(( wait_s > 0 ? wait_s : 86400 ))"
      # A dump cut off (a stop, a crash) leaves its .part; it is never a backup.
      rm -f "$backups"/rela-*.dump.part
      file="$backups/rela-$(date -u +%Y%m%dT%H%M%SZ).dump"
      if "$0" dump "$dir" "$file"; then
        echo "postgres: nightly dump $file ($(du -h "$file" | cut -f1))"
        ls -1t "$backups"/rela-*.dump | tail -n +8 | while IFS= read -r old; do rm -f "$old"; done
      else
        echo "postgres: the nightly dump failed; the volume snapshots still hold the data" >&2
      fi
    done
    ;;
  *) echo 'usage: postgres.sh for|url|init|serve|start|stop|wait|holds|dump|restore|nightly ...' >&2; exit 2 ;;
esac
