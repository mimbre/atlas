#!/usr/bin/env python3
"""Turn the retired To-Dos into Instructions through Control, as the migration.

Every To-Do Flow made (a step's "Decide: …", "Revise: …", "Answer the question on: …",
or a hand-over's "Pick up …", once its subject is picked up: apply refuses before) is
deleted. Every other To-Do becomes an Instruction:
the same title, why and steps from its instructions, its status, note and evidence,
for the project it was in, assigned to whom its Assignment named. Then the To-Do is
deleted, its Assignment with it, and every Assignment's `to_do` value is cleared, so
the release that removes the To-Do kind describes all the data. Preview by default.
"""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
FIELDS = ("title", "why", "steps", "status", "note", "evidence")
MIGRATED = "migrated from {key} (Instructions replace To-Dos)"
STEP = re.compile(r"^\d+\.\s+.*$")
WHY = re.compile(r"^why:\s*", re.IGNORECASE)
STANDARD_PORTS = (7591, 7593, 7691, 7693)
TARGETS = {
    "test": {"app": "eyra-atlas-test", "rela_app": "eyra-atlas-test-rela", "port": 7693},
    "prod": {"app": "eyra-atlas", "rela_app": "eyra-atlas-rela", "port": 7593},
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


class Atlas:
    """Control through bin/atlas, as the migration (writes are by "migration")."""

    def __init__(self, env_file=None, live=None):
        require("ATLAS_CONTROL_ENDPOINT" not in os.environ, "unset ATLAS_CONTROL_ENDPOINT")
        if live:
            require(env_file is None and not os.environ.get("ATLAS_ENV_FILE"),
                    f"{live} must use the repository's {live} environment, without ATLAS_ENV_FILE")
            env_file = ROOT / f"products/software_factory/environments/{live}.json"
            settings = json.loads(env_file.read_text())
            want = TARGETS[live]
            fly = settings.get("fly", {})
            require(settings.get("env") == live and fly.get("app") == want["app"] and
                    fly.get("rela_app") == want["rela_app"] and fly.get("in_use", True) is True and
                    settings.get("control", {}).get("host") == "127.0.0.1" and
                    settings.get("control", {}).get("port") == want["port"],
                    f"unexpected {live} target configuration")
            self.target = live
        else:
            require(env_file is not None, "select a private environment file, --test or --production")
            settings = json.loads(Path(env_file).read_text())
            require(settings.get("env") == "test" and "fly" not in settings,
                    "use a private test environment file without a fly section")
            control = settings.get("control", {})
            require(control.get("host") in ("127.0.0.1", "localhost") and
                    isinstance(control.get("port"), int) and control["port"] not in STANDARD_PORTS,
                    "use a private loopback Control port, not a standard Atlas port")
            self.target = "test"
        self.env = dict(os.environ, ATLAS_ENV_FILE=str(Path(env_file).resolve()),
                        ATLAS_NO_UPDATE="1", ATLAS_AS="migration")

    def call(self, *args):
        result = subprocess.run([str(ROOT / "bin/atlas"), *args, "--env", self.target, "--json"],
                                env=self.env, text=True, capture_output=True)
        if result.returncode:
            raise ValueError(f"atlas {' '.join(args[:2])} failed: {result.stderr.strip()} {result.stdout.strip()}")
        return json.loads(result.stdout)

    def facts(self, kind):
        data = self.call("facts", kind)
        require(isinstance(data.get("facts"), list) and not data.get("more"),
                f"incomplete {kind} facts response")
        return data["facts"]

    def put(self, kind, values, cause):
        """Create; text values go through files (several lines, any leading characters)."""
        with tempfile.TemporaryDirectory() as folder:
            args = ["put", kind]
            for name, value in values.items():
                path = Path(folder) / name
                path.write_text(value)
                args += [f"--{name}-file", str(path)]
            return self.call(*args, "--cause", cause)["key"]

    def set(self, key, values, cause):
        """Change fields and links; an empty value clears it."""
        with tempfile.TemporaryDirectory() as folder:
            args = ["set", key]
            for name, value in values.items():
                if value == "":
                    args.append(f"{name}=")
                else:
                    path = Path(folder) / name
                    path.write_text(value)
                    args.append(f"{name}=@{path}")
            self.call(*args, "--cause", cause)

    def delete(self, key):
        self.call("delete", key)


def values(fact):
    return fact.get("values") or {}


def links(fact, relation):
    return (fact.get("links") or {}).get(relation) or []


def origin(fact, relation):
    return (fact.get("origins") or {}).get(relation) or {}


def text(value):
    return "" if value is None else str(value)


def split(instructions):
    """`(why, steps)` of a To-Do's instructions, as Control shows them as steps: the lead
    before the first numbered step, its "Why:" taken off, and the rest; text without
    numbered steps is all steps, with no why."""
    lines = text(instructions).replace("\r\n", "\n").split("\n")
    first = next((n for n, line in enumerate(lines) if STEP.match(line)), None)
    if first is None:
        return "", "\n".join(lines).strip()
    why = WHY.sub("", "\n".join(lines[:first]).strip(), count=1).strip()
    return why, "\n".join(lines[first:]).strip()


def held_key(value):
    """The To-Do an Assignment's `to_do` value names: Flow kept it as JSON with its key."""
    value = text(value).strip()
    if not value:
        return None
    try:
        held = json.loads(value)
    except ValueError:
        return value
    return held.get("key") if isinstance(held, dict) else value


def flow_made(to_do, held):
    """Why Flow made this To-Do, or [] when a person or an agent did."""
    reasons = []
    if values(to_do).get("closed_by_flow") is True:
        reasons.append("closed_by_flow")
    reasons += [f"named by {assignment}.to_do" for assignment in held.get(to_do["key"], [])]
    reasons += [f"{relation} set by flow" for relation in ("in_inbox", "context")
                if origin(to_do, relation).get("by") == "flow"]
    return reasons


def number(key, prefix):
    match = re.fullmatch(re.escape(prefix) + r"(\d+)", key)
    return int(match.group(1)) if match else 0


def assignment_cause(to_do, assignment):
    moved = f"moved from {assignment['key']}"
    source = origin(assignment, "assigned_to")
    if source.get("since") and source.get("by"):
        moved += f", set {source['since']} by {source['by']}"
    if source.get("cause"):
        moved += f": {source['cause']}"
    return moved


def plan(atlas, project=None):
    to_dos = sorted(atlas.facts("to_do"), key=lambda f: f["key"])
    assignments = {f["key"]: f for f in atlas.facts("assignment")}
    instructions = atlas.facts("instruction")
    projects = {f["key"] for f in atlas.facts("project")}
    require(project is None or project in projects, f"no such project: {project}")
    held = {}
    clear = []
    for key, assignment in sorted(assignments.items()):
        named = held_key(values(assignment).get("to_do"))
        if named:
            clear.append({"assignment": key, "to_do": named})
            held.setdefault(named, []).append(key)
    made = {}
    for instruction in instructions:
        source = origin(instruction, "for_project")
        if source.get("by") == "migration":
            for to_do in to_dos:
                if source.get("cause") == MIGRATED.format(key=to_do["key"]):
                    made[to_do["key"]] = instruction
    following = max([number(f["key"], "IN-") for f in instructions], default=0)
    # A hand-over's To-Do (Flow made it, it names no step: no Assignment holds it, Flow
    # never closes it) is how its holder learns the subject waits for them. While the
    # subject's run is open and nobody supervises it, deleting it would lose that.
    unsupervised = {}
    for run in atlas.facts("flow_run"):
        if values(run).get("status") not in ("completed", "ended") and not links(run, "supervised_by"):
            unsupervised.setdefault(values(run).get("subject_key"), []).append(run["key"])
    convert, delete, homeless, hand_overs = [], [], [], []
    for to_do in to_dos:
        reasons = flow_made(to_do, held)
        if reasons:
            delete.append({"to_do": to_do["key"], "title": text(values(to_do).get("title")),
                           "reasons": reasons})
            hand_over = to_do["key"] not in held and values(to_do).get("closed_by_flow") is not True
            for subject in links(to_do, "context") if hand_over and values(to_do).get("status") == "open" else []:
                for run in unsupervised.get(subject, []):
                    part = assignments.get(f"AS-{to_do['key']}") or {}
                    hand_overs.append({"to_do": to_do["key"], "subject": subject, "run": run,
                                       "holder": links(part, "assigned_to")})
            continue
        inbox = links(to_do, "in_inbox") or ([project] if project else [])
        if not inbox:
            homeless.append(to_do["key"])
            continue
        why, steps = split(values(to_do).get("instructions"))
        status, note = text(values(to_do).get("status")) or "open", text(values(to_do).get("note"))
        if status == "wont_do":
            status, note = "done", "Won't do: " + note if note else "Won't do"
        part = assignments.get(f"AS-{to_do['key']}") or {"key": f"AS-{to_do['key']}"}
        if to_do["key"] in made:
            instruction, existing = made[to_do["key"]]["key"], True
        else:
            following += 1
            instruction, existing = f"IN-{following:02d}", False
        convert.append({
            "to_do": to_do["key"], "instruction": instruction, "made": existing,
            "title": text(values(to_do).get("title")), "why": why, "steps": steps,
            "status": "done" if status == "done" else "open", "note": note,
            "evidence": text(values(to_do).get("evidence")), "for_project": inbox[0],
            "assigned_to": links(part, "assigned_to"),
            "deadline": text(values(part).get("deadline")),
            "assignment_cause": assignment_cause(to_do, part),
            "context": links(to_do, "context"), "fact": to_do,
        })
    require(not homeless, "To-Dos in no project's inbox (give --project PJ-…): " + ", ".join(homeless))
    return {"convert": convert, "delete": delete, "clear": clear, "made": made,
            "hand_overs": hand_overs}


def open_runs(atlas):
    return sorted(f["key"] for f in atlas.facts("flow_run")
                  if values(f).get("flow") == "to_do" and
                  values(f).get("status") not in ("completed", "ended"))


def shown(item):
    return {k: v for k, v in item.items() if k not in ("fact", "assignment_cause")}


def convert(atlas, item, made):
    key = item["to_do"]
    current = {f["key"]: f for f in atlas.facts("to_do")}.get(key)
    if current is None:
        return made.get(key, {}).get("key")
    require(values(current) == values(item["fact"]) and
            (current.get("links") or {}) == (item["fact"].get("links") or {}),
            f"{key} changed since the preview was read; run again")
    cause = MIGRATED.format(key=key)
    instruction = made.get(key)
    if instruction is None:
        # A closed one is made done: its flow imports it as done, so nobody is asked to
        # choose again (Facts lets only its assignee make that choice on a waiting run).
        fields = {name: item[name] for name in FIELDS if item[name] and not
                  (name == "status" and item[name] == "open")}
        made_key = atlas.put("instruction", dict(fields, for_project=item["for_project"]), cause)
        instruction = {f["key"]: f for f in atlas.facts("instruction")}[made_key]
    differs = [name for name in FIELDS if text(values(instruction).get(name)) != item[name]]
    require(not differs, f"{instruction['key']} (from {key}) differs in {', '.join(differs)}; inspect it")
    part_key = f"AS-{instruction['key']}"
    part = {f["key"]: f for f in atlas.facts("assignment")}[part_key]
    # Flow may have given a new one its default owner already: the link is set again
    # anyway, so its origin says where it came from.
    if item["assigned_to"] and (links(part, "assigned_to") != item["assigned_to"] or
                                origin(part, "assigned_to").get("cause") != item["assignment_cause"]):
        atlas.set(part_key, {"assigned_to": ",".join(item["assigned_to"])}, item["assignment_cause"])
    if item["deadline"] and text(values(part).get("deadline")) != item["deadline"]:
        atlas.set(part_key, {"deadline": item["deadline"]}, item["assignment_cause"])
    atlas.delete(key)
    return instruction["key"]


def verify(atlas, converted, wait):
    deadline = time.monotonic() + wait
    while True:
        runs = open_runs(atlas)
        if not runs or time.monotonic() >= deadline:
            break
        time.sleep(2)
    instructions = {f["key"]: f for f in atlas.facts("instruction")}
    assignments = {f["key"]: f for f in atlas.facts("assignment")}
    problems = [f"{key} is still there" for key in (f["key"] for f in atlas.facts("to_do"))]
    problems += [f"{key}.to_do still holds {values(f)['to_do']}" for key, f in assignments.items()
                 if text(values(f).get("to_do")).strip()]
    problems += [f"open to_do run {key}" for key in runs]
    for item in converted:
        fact = instructions.get(item["instruction"])
        part = assignments.get(f"AS-{item['instruction']}")
        if fact is None or part is None:
            problems.append(f"{item['instruction']} (from {item['to_do']}) or its Assignment is missing")
            continue
        # A done one has no owner once Flow has seen it done (as any done fact).
        owner = links(part, "assigned_to") == item["assigned_to"] or item["status"] == "done"
        if any(text(values(fact).get(k)) != item[k] for k in FIELDS) or not owner or \
                links(fact, "for_project") != [item["for_project"]]:
            problems.append(f"{item['instruction']} differs from {item['to_do']}")
    return problems


def run(atlas, apply=False, project=None, wait=60):
    planned = plan(atlas, project)
    summary = {
        "convert": [shown(item) for item in planned["convert"]],
        "delete": planned["delete"],
        "clear": planned["clear"],
        "pending_hand_overs": planned["hand_overs"],
        "open_to_do_runs": open_runs(atlas),
    }
    if not apply:
        print(json.dumps(dict(mode="preview", **summary), indent=2, ensure_ascii=False))
        return
    require(not planned["hand_overs"],
            "subjects handed over and not picked up yet: " +
            ", ".join(f"{h['subject']} (handed to {', '.join(h['holder']) or 'nobody'}, {h['to_do']})"
                      for h in planned["hand_overs"]) +
            "; have the holder pick each up (or its supervisor pick it up again) first, then run again")
    # Flow's To-Dos go first: while one is left, the Assignment value naming it may be all
    # that says Flow made it, so the values are cleared after; a rerun still knows it.
    for item in planned["delete"]:
        if item["to_do"] in {f["key"] for f in atlas.facts("to_do")}:
            atlas.delete(item["to_do"])
    for item in planned["clear"]:
        atlas.set(item["assignment"], {"to_do": ""}, "Instructions replace To-Dos: Flow keeps no step To-Do")
    converted = []
    for item in planned["convert"]:
        item = dict(item, instruction=convert(atlas, item, planned["made"]))
        converted.append(item)
    problems = verify(atlas, converted, wait)
    print(json.dumps({"mode": "applied", "instructions": {i["to_do"]: i["instruction"] for i in converted},
                      "deleted": [i["to_do"] for i in planned["delete"]],
                      "cleared": [i["assignment"] for i in planned["clear"]],
                      "problems": problems}, indent=2, ensure_ascii=False))
    require(not problems, "not done yet; see problems, then run again")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    target = parser.add_mutually_exclusive_group(required=True)
    target.add_argument("--env-file", help="private test instance settings")
    target.add_argument("--test", action="store_true", help="select the repository's test target (on Fly)")
    target.add_argument("--production", action="store_true", help="select the repository's production target")
    parser.add_argument("--apply", action="store_true", help="write the migration; default is preview")
    parser.add_argument("--project", help="the project (PJ-…) for To-Dos in no project's inbox")
    parser.add_argument("--wait", type=int, default=60,
                        help="seconds to wait for Flow to end the deleted To-Dos' runs")
    parser.add_argument("--confirm-production-prerequisites", action="store_true",
                        help="confirm authorization, deployed release, backup, target and quiescence")
    args = parser.parse_args()
    try:
        require(not args.production or not args.apply or args.confirm_production_prerequisites,
                "production apply requires --confirm-production-prerequisites")
        require(not args.confirm_production_prerequisites or (args.production and args.apply),
                "production confirmation applies only to production writes")
        live = "prod" if args.production else "test" if args.test else None
        run(Atlas(args.env_file, live), args.apply, args.project, args.wait)
    except (ValueError, KeyError, OSError, json.JSONDecodeError) as error:
        print(f"migration refused: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
