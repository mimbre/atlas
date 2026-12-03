#!/usr/bin/env bash
# Start an Atlas rela (test, or prod with bin/atlas --env prod) on this Mac: loopback
# only, its own dataset. bin/atlas sets the port, data and binaries per environment.
#
#   start-test.sh            # runs in the foreground; Ctrl-C stops it
#   start-test.sh install    # only install the pinned rela into $ATLAS_RELA_BIN (the Fly image)
#   start-test.sh install postgres   # also rela's Postgres pair (the Fly image)
#
# The description (schema.yaml, plus the data-entry.yaml rela-server needs)
# in $project is copied into the data
# directory on every start, so changing the description is: edit, restart.
# Data stays in $ATLAS_RELA_DATA and is never shared with another store, unless a
# postgres/ folder lies beside it (on Fly /data/postgres beside /data/rela, after
# platform/ops/rela-to-postgres.sh): then the data is in that Postgres (scripts/postgres.sh),
# $ATLAS_RELA_DATA holds only the description, and rela-server-headless-postgres serves it.
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
# The Rela project the scripts serve: the product's generated description (bin/generate model
# writes it; it is not kept in git).
project="$here/../../../products/software_factory/model/targets/rela"
root="${ATLAS_TEST_ROOT:-$HOME/.local/share/atlas/test}"
data="${ATLAS_RELA_DATA:-$root/rela}"
bin="${ATLAS_RELA_BIN:-$root/bin}"
port="${ATLAS_RELA_PORT:-7690}"

version=26.11.9
# The archive for this machine: the MacBook and the Mac mini (darwin_arm64), CI (linux_amd64).
case "$(uname -s)_$(uname -m)" in
  Darwin_arm64)
    platform=darwin_arm64
    cli_archive_sha=9154163deaeba99ed2a4ee44a6ee7d8489c9a43412358aad7ac7074d54dd31aa
    server_archive_sha=0c800303d43e00835c60cb97064a93cb02976edf3ed88f4e33a38770735aa31b
    cli_sha=f5d5a24af08a88a6ea0a6fe2bd97677957ba16d3374813ec04743707e4972896
    server_sha=46eb1b09b8240f2793b3313fc189db28fc6b821857f62ea920fae9b6bfa8e38b
    sqlite_archive_sha=9ba610947262adf47913317631ba7b0ef531c2ed7acea4c44c510ff16bf5d9d2
    sqlite_sha=7566e66382de2bc1e16ecef0ddc11250ae8603145d6da0226a6361b296012a64
    pg_cli_archive_sha=9dc5afcc9b987f394fe82e436c9acdbfb80ffed926a99a0b274e3dc539022e81
    pg_server_archive_sha=c091ac0a2f4d36aa2e2b5db83060342baea54f6ac447901151936ecc523635cf
    pg_cli_sha=15dc087891ae2e16c74fb0847c063a4ddb79940a37b600cf879cb491d30a317d
    pg_server_sha=65f71191142f59dc008b920142ef84bae9da9e878b565a7118c3cd36a6e9e129
    ;;
  Linux_x86_64)
    platform=linux_amd64
    cli_archive_sha=dc7e005265eb3f155f4fe2c1c498228f85ca9509cf23195ea3c7b9f9d8c20a1b
    server_archive_sha=1eb170a955665cec5a3caadb3c32954f31eca0b9215590e74691dc42c6ea29c6
    cli_sha=08bc2e47432ab45ce7e1e93aef93b4c8d1ae00438fbc03f3972b872c1cfc29f1
    server_sha=7e579600d86a3b1a5a4bf0948ae8233a925c68d30b89ebab6b974879059eacd1
    sqlite_archive_sha=2510bfcd2d3fde2e098ba6372e915709673c1aca7a13bca2b3d4e236e98cd51c
    sqlite_sha=e2b1c0b20720c576c349ef24c442269b0c767d054c53ee2789ac91e72a52cf5d
    pg_cli_archive_sha=8433222e16268d5a653c659fc7aa6be7723f6d4fc25b1bc56c05fd2b0e8f246d
    pg_server_archive_sha=488c129531c02168b245e4b7788f5cf01af88fe222a415f03492b3502014b78b
    pg_cli_sha=224cea961ecdcbea1030d7ab135da7e499e86dcc0b8e5596b453135625822f53
    pg_server_sha=4d4e69bcc7860c3e0ea5f35fad34f2622c23563c04e40e0132842c140730bf76
    ;;
  *) echo "start-test: no rela $version archive known for $(uname -s) $(uname -m)" >&2; exit 1 ;;
esac
cli_archive="rela_${version}_${platform}.tar.gz"
server_archive="rela-headless-sqlite_${version}_${platform}.tar.gz"
sqlite_archive="rela-sqlite_${version}_${platform}.tar.gz"
server=rela-server-headless-sqlite
if command -v shasum >/dev/null; then sum=(shasum -a 256); else sum=(sha256sum); fi
matches() { [ -x "$2" ] && echo "$1  $2" | "${sum[@]}" -c - >/dev/null 2>&1; }

# The live agent store listens on 7612; never start on it.
if [ "$port" = 7612 ]; then echo "start-test: port 7612 is the live store" >&2; exit 1; fi

if ! matches "$cli_sha" "$bin/rela" || ! matches "$server_sha" "$bin/$server" || ! matches "$sqlite_sha" "$bin/rela-sqlite"; then
  echo "start-test: installing rela $version validation/SQLite CLIs and headless server into $bin"
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/atlas-rela-install.XXXXXX")"
  trap 'rm -rf "$tmp"' EXIT
  for archive in "$cli_archive" "$server_archive" "$sqlite_archive"; do
    curl -fsSL -o "$tmp/$archive" \
      "https://github.com/sourcehaven-bv/rela/releases/download/v$version/$archive"
  done
  echo "$cli_archive_sha  $tmp/$cli_archive" | "${sum[@]}" -c -
  echo "$server_archive_sha  $tmp/$server_archive" | "${sum[@]}" -c -
  echo "$sqlite_archive_sha  $tmp/$sqlite_archive" | "${sum[@]}" -c -
  # The generic archive supplies ONLY the CLI; never extract its UI-capable server.
  tar -xzf "$tmp/$cli_archive" -C "$tmp" rela
  tar -xzf "$tmp/$server_archive" -C "$tmp" "$server"
  tar -xzf "$tmp/$sqlite_archive" -C "$tmp" rela-sqlite
  matches "$cli_sha" "$tmp/rela"
  matches "$server_sha" "$tmp/$server"
  matches "$sqlite_sha" "$tmp/rela-sqlite"
  mkdir -p "$bin"
  cp -p "$tmp/rela" "$tmp/$server" "$tmp/rela-sqlite" "$bin/"
  rm -rf "$tmp"
  trap - EXIT
fi

# rela's Postgres pair: for the Fly image (`install postgres`) and wherever the data is in
# Postgres. Elsewhere (a Mac's own instance, e2e, CI) nothing needs it, so nothing fetches it.
database="$(bash "$here/scripts/postgres.sh" for "$data")"
postgres=""
if [ "${2:-}" = postgres ] || [ -n "$database" ]; then postgres=1; fi
if [ -n "$postgres" ] && { ! matches "$pg_cli_sha" "$bin/rela-postgres" || ! matches "$pg_server_sha" "$bin/rela-server-headless-postgres"; }; then
  echo "start-test: installing rela $version Postgres CLI and headless server into $bin"
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/atlas-rela-install.XXXXXX")"
  trap 'rm -rf "$tmp"' EXIT
  pg_cli_archive="rela-postgres_${version}_${platform}.tar.gz"
  pg_server_archive="rela-headless-postgres_${version}_${platform}.tar.gz"
  for archive in "$pg_cli_archive" "$pg_server_archive"; do
    curl -fsSL -o "$tmp/$archive" \
      "https://github.com/sourcehaven-bv/rela/releases/download/v$version/$archive"
  done
  echo "$pg_cli_archive_sha  $tmp/$pg_cli_archive" | "${sum[@]}" -c -
  echo "$pg_server_archive_sha  $tmp/$pg_server_archive" | "${sum[@]}" -c -
  # The CLI archive also holds a UI-capable server; extract only the CLI.
  tar -xzf "$tmp/$pg_cli_archive" -C "$tmp" rela-postgres
  tar -xzf "$tmp/$pg_server_archive" -C "$tmp" rela-server-headless-postgres
  matches "$pg_cli_sha" "$tmp/rela-postgres"
  matches "$pg_server_sha" "$tmp/rela-server-headless-postgres"
  mkdir -p "$bin"
  cp -p "$tmp/rela-postgres" "$tmp/rela-server-headless-postgres" "$bin/"
  rm -rf "$tmp"
  trap - EXIT
fi
[ "${1:-}" != install ] || exit 0

"${ATLAS_CONFIG_PYTHON:-python3}" "$here/scripts/verify.py" "$project"
if [ -n "$database" ]; then
  # Started here on a Mac; on Fly platform/ops/rela-run.sh runs it already, and this only
  # checks that it answers.
  if [ -d "$(dirname "$data")/postgres" ]; then bash "$here/scripts/postgres.sh" start "$(dirname "$data")/postgres"; fi
  export RELA_DATABASE_URL="$database"
fi
# Check existing state before replacing any of its description, including offline boot.
# On Postgres the check reads the whole database through rela's export (a minute and more),
# so it runs only when the description is about to change; the same one replaces nothing.
if ATLAS_RELA_BIN="$bin" bash "$here/scripts/data.sh" present "$data"; then
  if [ -z "$database" ] || ! bash "$here/scripts/description.sh" same; then
    ATLAS_RELA_BIN="$bin" bash "$here/scripts/description.sh" fits
  fi
else
  status=$?
  [ "$status" = 1 ] || exit "$status"
fi
if [ -n "$database" ]; then mkdir -p "$data"; else mkdir -p "$data/entities" "$data/relations"; fi
"${ATLAS_CONFIG_PYTHON:-python3}" "$here/scripts/config.py" copy --root "$project" --data "$data"
"$bin/rela" --project "$data" --quiet validate
if [ -n "$database" ]; then
  server=rela-server-headless-postgres
  # Its schema, before serving: a first start, or a newer rela (rela applies it at start
  # too; here a failure stops the start with rela's own message).
  (cd "$data" && "$bin/rela-postgres" --project "$data" --quiet db migrate)
fi

# Loopback only, here and on Fly (where platform/ops/rela-run.sh puts rela-gate.py, which
# lets only the core in, on the private network): no acl.yaml, every caller may read and
# write. RELA_DATAENTRY_USER names the writer in rela's audit log.
export RELA_DATAENTRY_USER="${RELA_DATAENTRY_USER:-atlas-${ATLAS_ENV:-test}}"
exec "$bin/$server" -project "$data" -bind 127.0.0.1 -port "$port" -quiet
