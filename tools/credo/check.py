#!/usr/bin/env python3
"""Run Credo on tracked Elixir snapshots, or compare the index with HEAD."""
import collections
import difflib
import fcntl
import json
import os
import re
from pathlib import Path
import subprocess
import sys
import tempfile

TOOL_DIR = Path(__file__).resolve().parent
EXCLUDED = {"tmp", "deps", "_build", "generated"}
NO_BASELINE = object()


def git(*args, input=None):
    return subprocess.run(["git", *args], input=input, stdout=subprocess.PIPE, check=True).stdout


def included(path):
    parts = path.split(b"/")
    return (parts[0] in (b"platform", b"products") and
            not EXCLUDED.intersection(os.fsdecode(p) for p in parts[1:-1]) and
            not any(p.startswith(b".") for p in parts[1:-1]) and
            path.endswith((b".ex", b".exs")))

def entries(index, parent="HEAD"):
    data = git("ls-files", "--stage", "-z", "--", "platform", "products") if index else git(
        "ls-tree", "-r", "-z", parent, "--", "platform", "products")
    result = {}
    for entry in data.split(b"\0"):
        if not entry:
            continue
        meta, path = entry.split(b"\t", 1)
        if not included(path):
            continue
        fields = meta.split()
        mode, oid = fields[0], fields[1 if index else 2]
        if mode not in (b"100644", b"100755") or (index and fields[2] != b"0"):
            raise ValueError(f"unsupported or unmerged Elixir source: {os.fsdecode(path)}")
        result[path] = oid
    return result

def renames(parent="HEAD"):
    data = git("diff", "--cached", parent, "--diff-filter=R", "--name-status", "--find-renames", "-z")
    fields = iter(data.split(b"\0")[:-1])
    return {new: old for _status, old, new in zip(fields, fields, fields)
            if included(old) and included(new)}



def materialize(files, directory):
    if not files:
        return
    process = subprocess.Popen(["git", "cat-file", "--batch"], stdin=subprocess.PIPE,
                               stdout=subprocess.PIPE)
    # Communicate avoids deadlock when snapshots exceed the pipe buffer.
    output, _ = process.communicate(b"".join(oid + b"\n" for oid in files.values()))
    if process.returncode:
        raise ValueError("git cat-file failed")
    offset = 0
    for path, oid in files.items():
        end = output.index(b"\n", offset)
        header = output[offset:end].split()
        if len(header) != 3 or header[0] != oid or header[1] != b"blob":
            raise ValueError(f"could not read blob for {os.fsdecode(path)}")
        size = int(header[2])
        offset = end + 1
        content = output[offset:offset + size]
        if len(content) != size or output[offset + size:offset + size + 1] != b"\n":
            raise ValueError("incomplete git cat-file output")
        offset += size + 1
        target = directory / os.fsdecode(path)
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(content)


def credo(directory, *args, files=0):
    command = ["mix", "credo", *args, "--working-dir", str(directory),
               "--config-file", str(TOOL_DIR / "hook.exs")]
    # hook.exs reads the analyzed tree's Logger config from ATLAS_CREDO_TREE.
    env = dict(os.environ, MAX_FILES=str(files + 1), ATLAS_CREDO_TREE=str(directory))
    env["ERL_FLAGS"] = f'{env.get("ERL_FLAGS", "")} +S 4:4'
    lock_path = Path(tempfile.gettempdir()) / f"atlas-credo-{os.getuid()}.lock"
    with lock_path.open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        return subprocess.run(command, cwd=TOOL_DIR, env=env,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE)


def non_blocking(directory):
    """The checks hook.exs gives exit_status 0: their findings are reported, never blocking."""
    directory.mkdir(parents=True, exist_ok=True)
    result = credo(directory, "info", "--format", "json", "--verbose")
    try:
        checks = json.loads(result.stdout)["config"]["checks"]
        if result.returncode or result.stderr:
            raise ValueError(result.stderr.decode(errors="replace"))
    except (ValueError, KeyError, TypeError) as error:
        raise ValueError(f"Credo info failed ({result.returncode}): {error}\n"
                         f"{result.stdout.decode(errors='replace')}") from error
    return {check["name"].removeprefix("Elixir.") for check in checks
            if isinstance(check.get("params"), dict) and check["params"].get("exit_status") == 0}


def analyze(files, directory):
    if not files:
        return []
    materialize(files, directory)
    result = credo(directory, "suggest",
                   "--format", "json", "--all", "--strict", "--crash-on-error",
                   "**/*.{ex,exs}", "**/.*.{ex,exs}", files=len(files))
    # Credo encodes finding categories as status bits; a valid JSON result is needed even then.
    try:
        payload = json.loads(result.stdout)
        issues = payload["issues"]
        if not isinstance(issues, list) or result.returncode < 0 or result.returncode & ~31:
            raise ValueError("invalid Credo result")
        if result.stderr:
            raise ValueError(result.stderr.decode(errors="replace"))
    except (ValueError, KeyError, TypeError) as error:
        raise ValueError(f"Credo failed ({result.returncode}): {error}\n"
                         f"{result.stdout.decode(errors='replace')}\n"
                         f"{result.stderr.decode(errors='replace')}") from error
    for issue in issues:
        path = Path(issue["filename"])
        if path.is_absolute():
            issue["filename"] = str(path.relative_to(directory))
    return issues


def key(issue):
    return json.dumps(issue, sort_keys=True, ensure_ascii=True)


def baseline_line(issue, previous, current, root, mappings, renamed, scopes, head_dir=None):
    path = os.fsencode(issue["filename"])
    old_path = renamed.get(path, path)
    if old_path not in previous or path not in current:
        return NO_BASELINE
    line = issue["line_no"]
    if previous[old_path] == current[path]:
        return line
    if not isinstance(line, int) or line < 1:
        return NO_BASELINE
    if path not in mappings:
        old_lines = ((head_dir or root / "head") / os.fsdecode(old_path)).read_bytes().splitlines(keepends=True)
        new_lines = (root / "index" / os.fsdecode(path)).read_bytes().splitlines(keepends=True)
        declarations = re.compile(
            rb"^(\s*defmodule\s+)(AtlasBFF|AtlasControl\.Backend)"
            rb"((?:\.[A-Z][A-Za-z0-9_]*)*)(\s+do\s*(?:#.*)?(?:\r?\n)?)$")

        def normalize(lines):
            return [declarations.sub(rb"\1AtlasBFF\3\4", line) for line in lines]

        # shortcut: repeated identical lines can map ambiguously; use syntax-aware matching if needed.
        old_normalized = normalize(old_lines) if path in renamed else old_lines
        new_normalized = normalize(new_lines) if path in renamed else new_lines
        blocks = difflib.SequenceMatcher(
            None, old_normalized, new_normalized, autojunk=False).get_matching_blocks()
        mappings[path] = {
            new_start + offset + 1: old_start + offset + 1
            for old_start, new_start, length in blocks
            for offset in range(length)
        }
        scopes[path] = {}
        for new_line, old_line in list(mappings[path].items()):
            old_decl = declarations.fullmatch(old_lines[old_line - 1])
            new_decl = declarations.fullmatch(new_lines[new_line - 1])
            if old_lines[old_line - 1] == new_lines[new_line - 1]:
                continue
            if (old_decl and new_decl and old_decl.group(2) == b"AtlasBFF" and
                    new_decl.group(2) == b"AtlasControl.Backend" and
                    old_decl.group(3) == new_decl.group(3)):
                scopes[path][(new_decl.group(2) + new_decl.group(3)).decode()] = (
                    old_decl.group(2) + old_decl.group(3)).decode()
            else:
                del mappings[path][new_line]
    return mappings[path].get(line, NO_BASELINE)


def metric_key(issue):
    patterns = {
        "Credo.Check.Refactor.CyclomaticComplexity":
            r"(Function is too complex \(cyclomatic complexity is )([0-9]+)(, max is [0-9]+\)\.)",
        "Credo.Check.Warning.StructFieldAmount":
            r"(Struct has more than [0-9]+ fields \()([0-9]+)( found\)\.)",
    }
    pattern = patterns.get(issue["check"])
    match = re.fullmatch(pattern, issue["message"]) if pattern else None
    if not match:
        return None
    normalized = {**issue, "message": match.group(1) + "{}" + match.group(3)}
    return key(normalized), int(match.group(2))


def introduced_against(new, previous, current, root, head_dir, renamed):
    old = collections.Counter(key(issue) for issue in analyze(previous, head_dir))
    mappings, scopes = {}, {}
    pending = []
    for index, issue in enumerate(new):
        old_line = baseline_line(issue, previous, current, root, mappings, renamed, scopes, head_dir)
        old_path = renamed.get(os.fsencode(issue["filename"]), os.fsencode(issue["filename"]))
        mapped = ({**issue, "filename": os.fsdecode(old_path), "line_no": old_line}
                  if old_line is not NO_BASELINE else None)
        if mapped is not None and isinstance(mapped.get("scope"), str):
            for new_scope, old_scope in scopes.get(os.fsencode(issue["filename"]), {}).items():
                suffix = mapped["scope"][len(new_scope):]
                if (mapped["scope"] == new_scope or
                        (mapped["scope"].startswith(new_scope + ".") and
                         re.match(r"\.[a-z_]", suffix))):
                    mapped["scope"] = old_scope + mapped["scope"][len(new_scope):]
                    break
        fingerprint = key(mapped) if mapped is not None else None
        if fingerprint is not None and old[fingerprint]:
            old[fingerprint] -= 1
        else:
            pending.append((index, mapped))
    metrics = collections.defaultdict(list)
    for fingerprint, count in old.items():
        if count and (metric := metric_key(json.loads(fingerprint))):
            metrics[metric[0]].extend([metric[1]] * count)
    for values in metrics.values():
        values.sort()
    introduced = set()
    for index, mapped in pending:
        metric = metric_key(mapped) if mapped is not None else None
        values = metrics[metric[0]] if metric else []
        match = next((i for i, value in enumerate(values) if value >= metric[1]), None)
        if match is None:
            introduced.add(index)
        else:
            values.pop(match)
    return introduced


def main():
    if sys.argv[1:] not in (["all"], ["staged"]):
        raise ValueError("usage: python3 tools/credo/check.py {all|staged}")
    os.chdir(os.fsdecode(git("rev-parse", "--show-toplevel").strip()))
    current = entries(True)
    if not current:
        raise ValueError("no tracked product Elixir files in the index")
    previous = entries(False) if sys.argv[1] == "staged" else None
    if previous == current:
        print("Credo: no staged product Elixir changes")
        return 0
    with tempfile.TemporaryDirectory(prefix="atlas-credo-") as temp:
        root = Path(temp)
        new = analyze(current, root / "index")
        if previous is not None:
            introduced = introduced_against(new, previous, current, root, root / "head", renames())
            merge_head = Path(os.fsdecode(git("rev-parse", "--git-path", "MERGE_HEAD").strip()))
            if introduced and merge_head.is_file():
                for number, parent in enumerate(merge_head.read_text().splitlines()):
                    parent = git("rev-parse", "--verify", f"{parent}^{{commit}}").decode().strip()
                    incoming = entries(False, parent)
                    introduced &= introduced_against(
                        new, incoming, current, root, root / f"merge-{number}", renames(parent))
                    if not introduced:
                        break
            new = [issue for index, issue in enumerate(new) if index in introduced]
        reported = non_blocking(root / "info") if new else set()
    blocking = [issue for issue in new if issue["check"] not in reported]
    for issue in sorted(new, key=lambda issue: issue["check"] not in reported):
        print(f"{issue['filename']}:{issue['line_no']}:{issue['column']}: "
              f"{issue['check']}: {issue['message']}"
              f"{' (not blocking)' if issue['check'] in reported else ''}")
    print(f"Credo: {len(current)} tracked index files, {len(blocking)} blocking and "
          f"{len(new) - len(blocking)} non-blocking "
          f"{'introduced ' if previous is not None else ''}findings")
    return int(bool(blocking))


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"Credo gate error: {error}", file=sys.stderr)
        sys.exit(2)
