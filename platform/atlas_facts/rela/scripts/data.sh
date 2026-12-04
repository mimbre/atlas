#!/usr/bin/env bash
# A private markdown view for compatibility/counting; never a replacement store.
# The data is rela's file store, its SQLite database, or its Postgres (scripts/postgres.sh
# for: the environment's RELA_DATABASE_URL, or a postgres/ folder beside DATA).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
operation="${1:?usage: data.sh present|snapshot DATA [DEST]}"
data="${2:?data folder required}"
database="$(bash "$here/postgres.sh" for "$data")"
case "$operation" in
  present)
    if [ -n "$database" ]; then exec bash "$here/postgres.sh" holds "$database"; fi
    # Matches upstream KeepsMarkdownData: an existing database wins, even beside markdown.
    if [ -e "$data/.rela/rela.db" ] || [ -L "$data/.rela/rela.db" ]; then exit 0; fi
    for part in entities relations; do
      if [ -d "$data/$part" ]; then
        found="$(find "$data/$part" ! -type d -print -quit)" || exit 2
        [ -z "$found" ] || exit 0
      fi
    done
    exit 1
    ;;
  snapshot) ;;
  *) echo "data: unknown command $operation" >&2; exit 2 ;;
esac
dest="${3:?new snapshot folder required}"
[ -d "$data" ] || { echo "data: missing source $data" >&2; exit 1; }
[ ! -e "$dest" ] || { echo "data: snapshot destination already exists: $dest" >&2; exit 1; }
mkdir "$dest"
dest="$(cd "$dest" && pwd)"
if [ -n "$database" ]; then
  # A Postgres beside the data may be starting still (a held or restarted machine).
  if [ -d "$(dirname "$data")/postgres" ]; then bash "$here/postgres.sh" wait "$(dirname "$data")/postgres"; fi
  # Postgres has no markdown dump: rela's export (with the description DATA serves), into a
  # private SQLite project, whose native dump gives the same markdown view as below.
  bin="${ATLAS_RELA_BIN:?data: ATLAS_RELA_BIN must name the pinned tools}"
  bin="$(cd "$bin" && pwd)"
  [ -x "$bin/rela-postgres" ] || { echo "data: missing pinned rela-postgres in $bin" >&2; exit 1; }
  [ -x "$bin/rela-sqlite" ] || { echo "data: missing pinned rela-sqlite in $bin" >&2; exit 1; }
  for part in original sqlite; do
    mkdir -p "$dest/$part/.rela"
    tar -C "$data" --exclude='./.rela' --exclude='./entities' --exclude='./relations' --exclude='./attachments' -cf - . |
      tar -C "$dest/$part" -xf -
  done
  (cd "$dest/original" && unset RELA_PROJECT && RELA_DATABASE_URL="$database" "$bin/rela-postgres" --project "$dest/original" --quiet export --all --with-relations -f json) >"$dest/export.json" 2>"$dest/export.log" ||
    { cat "$dest/export.log" >&2; echo "data: rela-postgres export failed" >&2; exit 1; }
  (cd "$dest/sqlite" && unset RELA_PROJECT RELA_DATABASE_URL &&
    "$bin/rela-sqlite" --quiet db load && "$bin/rela-sqlite" --quiet import "$dest/export.json" &&
    "$bin/rela-sqlite" db dump "$dest/markdown" --data) >"$dest/sqlite.log" 2>&1 ||
    { cat "$dest/sqlite.log" >&2; echo "data: the private SQLite copy of the export failed" >&2; exit 1; }
  [ -d "$dest/markdown" ] || { echo "data: native export produced no directory" >&2; exit 1; }
elif [ -e "$data/.rela/rela.db" ] || [ -L "$data/.rela/rela.db" ]; then
  [ -f "$data/.rela/rela.db" ] && [ -r "$data/.rela/rela.db" ] || { echo "data: unreadable SQLite source" >&2; exit 1; }
  command -v sqlite3 >/dev/null || { echo "data: sqlite3 is required (macOS system tool; Linux package sqlite3)" >&2; exit 1; }
  bin="${ATLAS_RELA_BIN:?data: ATLAS_RELA_BIN must name the pinned tools}"
  bin="$(cd "$bin" && pwd)"
  [ -x "$bin/rela-sqlite" ] || { echo "data: missing pinned rela-sqlite in $bin" >&2; exit 1; }
  private="$dest/original"
  mkdir "$private" "$private/.rela"
  # Only original project configuration. In particular, never copy live DB/WAL/SHM.
  tar -C "$data" --exclude='./.rela' --exclude='./entities' --exclude='./relations' --exclude='./attachments' -cf - . |
    tar -C "$private" -xf -
  backup="$private/.rela/rela.db"
  quoted="${backup//\\/\\\\}"
  quoted="${quoted//\"/\\\"}"
  printf '.timeout 5000\n.backup "%s"\n' "$quoted" | sqlite3 -bail -readonly "$data/.rela/rela.db"
  [ -s "$backup" ] || { echo "data: SQLite backup produced no database" >&2; exit 1; }
  # db dump discovers cwd; --project alone is not honored by the published CLI.
  # Export only the coherent private backup, with its ORIGINAL layered description.
  (cd "$private" && unset RELA_PROJECT && "$bin/rela-sqlite" db dump "$dest/markdown" --data) >&2
  [ -d "$dest/markdown" ] || { echo "data: native export produced no directory" >&2; exit 1; }
else
  mkdir "$dest/markdown"
  for part in entities relations attachments; do
    if [ -d "$data/$part" ]; then cp -R "$data/$part" "$dest/markdown/"; fi
  done
fi
# Empty successful exports need not contain either directory.
for part in entities relations; do
  [ -d "$dest/markdown/$part" ] || mkdir "$dest/markdown/$part"
done
