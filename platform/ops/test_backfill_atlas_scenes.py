import contextlib
import copy
import importlib.util
import io
from pathlib import Path
import json
import tempfile
from unittest.mock import patch
import unittest

spec = importlib.util.spec_from_file_location("backfill", Path(__file__).with_name("backfill-atlas-scenes.py"))
backfill = importlib.util.module_from_spec(spec)
spec.loader.exec_module(backfill)


class FakeAtlas:
    def __init__(self):
        self.data = {kind: [] for kind in ("product", "program", "project", "scene")}
        self.writes = []
        for numbers in backfill.GROUPS.values():
            for n in numbers:
                self.data["scene"].append({"key": f"SC-Atlas-{n:02d}",
                    "values": {"title": str(n), "phase": "accepted", "description": "original"},
                    "links": {"accepted_by": ["melle"] if n == 15 else [], "based_on": ["D-1"]}})

    def facts(self, kind):
        return copy.deepcopy(self.data[kind])

    def call(self, *args):
        self.writes.append(args)
        if args[0] == "put":
            kind = args[1]
            fields = dict(zip(args[2::2], args[3::2]))
            key = {"product": "PD-", "program": "PG-", "project": "PJ-"}[kind] + str(len(self.data[kind]) + 1)
            values = {k[2:]: v for k, v in fields.items() if k not in ("--project_of", "--initiated_by")}
            links = {k[2:]: [v] for k, v in fields.items() if k in ("--project_of", "--initiated_by")}
            self.data[kind].append({"key": key, "values": values, "links": links})
        else:
            scene = next(f for f in self.data["scene"] if f["key"] == args[1])
            scene["links"]["in_project"] = [args[2].split("=", 1)[1]]
        return {}


class BackfillTest(unittest.TestCase):
    def run_backfill(self, atlas, apply=False):
        with contextlib.redirect_stdout(io.StringIO()):
            backfill.run(atlas, apply)

    def test_preview_apply_and_rerun_preserve_scenes(self):
        atlas = FakeAtlas()
        original = atlas.facts("scene")
        self.run_backfill(atlas)
        self.assertEqual(atlas.writes, [])
        self.run_backfill(atlas, True)
        self.assertEqual([len(atlas.data[k]) for k in ("product", "program", "project", "scene")], [1, 1, 7, 19])
        for before, after in zip(original, atlas.facts("scene")):
            self.assertEqual(before["values"], after["values"])
            after["links"].pop("in_project")
            self.assertEqual(before["links"], after["links"])
        writes = len(atlas.writes)
        self.run_backfill(atlas, True)
        self.assertEqual(len(atlas.writes), writes)

    def test_conflicting_assignment_refuses_without_writes(self):
        atlas = FakeAtlas()
        atlas.data["scene"][0]["links"]["in_project"] = ["PJ-other"]
        with self.assertRaisesRegex(ValueError, "conflicting assignment"):
            self.run_backfill(atlas, True)
        self.assertEqual(atlas.writes, [])

    def test_conflicting_existing_project_refuses_without_writes(self):
        atlas = FakeAtlas()
        atlas.data["project"].append({"key": "PJ-1",
            "values": {"name": next(iter(backfill.GROUPS)), "goal": "different", "maturity": "expand"},
            "links": {}})
        with self.assertRaisesRegex(ValueError, "conflicting existing project"):
            self.run_backfill(atlas, True)
        self.assertEqual(atlas.writes, [])

    def test_refuses_live_or_redirected_environment(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "env.json"
            for settings in (
                {"env": "prod", "control": {"host": "127.0.0.1", "port": 8000}},
                {"env": "test", "fly": {}, "control": {"host": "127.0.0.1", "port": 8000}},
                {"env": "test", "control": {"host": "127.0.0.1", "port": 7593}},
            ):
                path.write_text(json.dumps(settings))
                with self.assertRaises(ValueError):
                    backfill.Atlas(path)
            path.write_text(json.dumps({"env": "test", "control": {"host": "127.0.0.1", "port": 8000}}))
            with patch.dict("os.environ", {"ATLAS_CONTROL_ENDPOINT": "tls://example"}):
                with self.assertRaises(ValueError):
                    backfill.Atlas(path)

    def test_production_requires_confirmation_before_connecting(self):
        with patch("sys.argv", ["backfill", "--production", "--apply"]), \
             patch.object(backfill, "Atlas") as atlas, \
             contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(backfill.main(), 1)
            atlas.assert_not_called()

    def test_production_rejects_environment_override(self):
        with patch.dict("os.environ", {"ATLAS_ENV_FILE": "/tmp/other.json"}, clear=True):
            with self.assertRaisesRegex(ValueError, "without ATLAS_ENV_FILE"):
                backfill.Atlas(production=True)

    def test_production_uses_explicit_repository_target(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            settings = root / "products/software_factory/environments/prod.json"
            settings.parent.mkdir(parents=True)
            settings.write_text(json.dumps({
                "env": "prod", "control": {"host": "127.0.0.1", "port": 7593},
                "fly": {"app": "eyra-atlas", "rela_app": "eyra-atlas-rela", "in_use": True}
            }))
            with patch.object(backfill, "ROOT", root), patch.dict("os.environ", {}, clear=True), \
                 patch("subprocess.run") as command:
                command.return_value.returncode = 0
                command.return_value.stdout = "{}"
                atlas = backfill.Atlas(production=True)
                atlas.call("facts", "scene")
                self.assertEqual(command.call_args.args[0][-3:], ["--env", "prod", "--json"])
                self.assertEqual(command.call_args.kwargs["env"]["ATLAS_ENV_FILE"], str(settings.resolve()))


    def test_missing_scene_refuses_without_writes(self):
        atlas = FakeAtlas()
        atlas.data["scene"].pop()
        with self.assertRaisesRegex(ValueError, "missing scene"):
            self.run_backfill(atlas, True)
        self.assertEqual(atlas.writes, [])


if __name__ == "__main__":
    unittest.main()
