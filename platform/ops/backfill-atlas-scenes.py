#!/usr/bin/env python3
"""Backfill the reviewed Atlas grouping through Control."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
GROUPS = {
    "Organize product work": [12, 20],
    "Deliver work from idea to change": [2, 3, 5, 15, 19],
    "Keep a person in control": [9, 16, 22],
    "Keep Atlas available and safe": [6, 17, 18],
    "Keep knowledge with the work": [1, 4, 21],
    "Improve decisions from evidence": [7, 8],
    "Respond to outside risks": [13],
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


class Atlas:
    def __init__(self, env_file=None, production=False):
        require("ATLAS_CONTROL_ENDPOINT" not in os.environ,
                "unset ATLAS_CONTROL_ENDPOINT")
        if production:
            require(env_file is None and not os.environ.get("ATLAS_ENV_FILE"),
                    "production must use the repository's prod environment, without ATLAS_ENV_FILE")
            env_file = ROOT / "products/software_factory/environments/prod.json"
            settings = json.loads(env_file.read_text())
            require(settings.get("env") == "prod" and
                    settings.get("fly", {}).get("app") == "eyra-atlas" and
                    settings.get("fly", {}).get("rela_app") == "eyra-atlas-rela" and
                    settings.get("fly", {}).get("in_use") is True and
                    settings.get("control", {}).get("host") == "127.0.0.1" and
                    settings.get("control", {}).get("port") == 7593,
                    "unexpected production target configuration")
            self.target = "prod"
        else:
            require(env_file is not None, "select a private environment file or production")
            settings = json.loads(Path(env_file).read_text())
            require(settings.get("env") == "test" and "fly" not in settings,
                    "use a private test environment file without a fly section")
            control = settings.get("control", {})
            require(control.get("host") in ("127.0.0.1", "localhost") and
                    isinstance(control.get("port"), int) and
                    control["port"] not in (7591, 7593, 7691, 7693),
                    "use a private loopback Control port, not a standard Atlas port")
            self.target = "test"
        self.env = dict(os.environ, ATLAS_ENV_FILE=str(Path(env_file).resolve()),
                        ATLAS_NO_UPDATE="1")

    def call(self, *args):
        result = subprocess.run([str(ROOT / "bin/atlas"), *args, "--env", self.target, "--json"],
                                env=self.env, text=True, capture_output=True)
        if result.returncode:
            raise ValueError(f"atlas {' '.join(args)} failed: {result.stderr.strip()} {result.stdout.strip()}")
        return json.loads(result.stdout)

    def facts(self, kind):
        data = self.call("facts", kind)
        require(isinstance(data.get("facts"), list) and not data.get("more"),
                f"incomplete {kind} facts response")
        return data["facts"]


def named(facts, name):
    matches = [f for f in facts if f.get("values", {}).get("name") == name]
    require(len(matches) <= 1, f"ambiguous name: {name}")
    return matches[0] if matches else None


def links(fact, relation):
    return fact.get("links", {}).get(relation, [])


def preflight(atlas):
    product = named(atlas.facts("product"), "Atlas")
    program = named(atlas.facts("program"), "MAKE")
    all_projects = atlas.facts("project")
    projects = {}
    for name in GROUPS:
        project = named(all_projects, name)
        if project:
            require(product is not None and program is not None and
                    project.get("values", {}).get("goal") == name and
                    project.get("values", {}).get("maturity") == "explore" and
                    links(project, "project_of") == [product["key"]] and
                    links(project, "initiated_by") == [program["key"]],
                    f"conflicting existing project: {name}")
        projects[name] = project
    scenes = {f["key"]: f for f in atlas.facts("scene")}
    for name, numbers in GROUPS.items():
        for number in numbers:
            key = f"SC-Atlas-{number:02d}"
            require(key in scenes, f"missing scene: {key}")
            assigned = links(scenes[key], "in_project")
            wanted = [projects[name]["key"]] if projects[name] else []
            require(not assigned or assigned == wanted,
                    f"conflicting assignment: {key}: {assigned}")
    return product, program, projects, scenes


def run(atlas, apply=False):
    product, program, projects, scenes = preflight(atlas)
    plan = {name: [f"SC-Atlas-{n:02d}" for n in numbers] for name, numbers in GROUPS.items()}
    if not apply:
        print(json.dumps({"mode": "preview", "product": product and product["key"],
                          "program": program and program["key"], "projects": plan,
                          "accepted_by": {key: links(scenes[key], "accepted_by")
                                          for keys in plan.values() for key in keys}}, indent=2))
        return
    _, _, _, fresh = preflight(atlas)
    for keys in plan.values():
        for key in keys:
            require(scenes[key].get("values") == fresh[key].get("values") and
                    scenes[key].get("links", {}) == fresh[key].get("links", {}),
                    f"scene changed during preflight: {key}")
    if not product:
        atlas.call("put", "product", "--name", "Atlas")
    if not program:
        atlas.call("put", "program", "--name", "MAKE")
    product, program, projects, _ = preflight(atlas)
    for name in GROUPS:
        if not projects[name]:
            atlas.call("put", "project", "--name", name, "--goal", name,
                       "--maturity", "explore", "--initiated_by", program["key"],
                       "--project_of", product["key"])
    product, program, projects, _ = preflight(atlas)
    for name, keys in plan.items():
        project_key = projects[name]["key"]
        for key in keys:
            # Refuse a newly conflicting assignment before each individual change.
            current = {f["key"]: f for f in atlas.facts("scene")}[key]
            require(current.get("values") == scenes[key].get("values") and
                    {k: v for k, v in current.get("links", {}).items() if k != "in_project"} ==
                    {k: v for k, v in scenes[key].get("links", {}).items() if k != "in_project"},
                    f"scene changed since preflight: {key}")
            assigned = links(current, "in_project")
            require(not assigned or assigned == [project_key], f"conflicting assignment: {key}: {assigned}")
            if not assigned:
                atlas.call("set", key, f"in_project={project_key}", "--cause",
                           "Organize existing Atlas scenes by project goal")
    _, _, verified, after = preflight(atlas)
    for name, keys in plan.items():
        for key in keys:
            require(links(after[key], "in_project") == [verified[name]["key"]], f"missing assignment: {key}")
            before_links = dict(scenes[key].get("links", {}))
            after_links = dict(after[key].get("links", {}))
            before_links.pop("in_project", None)
            after_links.pop("in_project", None)
            require(scenes[key].get("values") == after[key].get("values") and before_links == after_links,
                    f"scene fields or other links changed: {key}")
    print(json.dumps({"mode": "applied", "product": product["key"], "program": program["key"],
                      "projects": {name: {"key": verified[name]["key"], "scenes": keys}
                                   for name, keys in plan.items()}}, indent=2))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    target = parser.add_mutually_exclusive_group(required=True)
    target.add_argument("--env-file", help="private test instance settings")
    target.add_argument("--production", action="store_true", help="select the repository's production target")
    parser.add_argument("--apply", action="store_true", help="write the backfill; default is preview")
    parser.add_argument("--confirm-production-prerequisites", action="store_true",
                        help="confirm authorization, deployed model, backup, target and quiescence")
    args = parser.parse_args()
    try:
        require(not args.production or not args.apply or args.confirm_production_prerequisites,
                "production apply requires --confirm-production-prerequisites")
        require(not args.confirm_production_prerequisites or (args.production and args.apply),
                "production confirmation applies only to production writes")
        run(Atlas(args.env_file, args.production), args.apply)
    except (ValueError, KeyError, OSError, json.JSONDecodeError) as error:
        print(f"backfill refused: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
