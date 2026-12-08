import contextlib
import copy
import importlib.util
import io
from pathlib import Path
import json
import tempfile
from unittest.mock import patch
import unittest

spec = importlib.util.spec_from_file_location("migrate", Path(__file__).resolve().parents[1] / "migrate-to-dos.py")
migrate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(migrate)

HANDMADE = "Why: the key expires.\n\n1. Open the portal\n> Settings > Keys\n2. Rotate it\n$ rotate --now"


class FakeAtlas:
    """Control as the migration sees it: facts with links and their origins."""

    def __init__(self):
        self.writes = []
        self.data = {kind: {} for kind in ("to_do", "assignment", "instruction", "project", "flow_run")}
        self.fact("project", "PJ-01", {"name": "Atlas"})
        self.fact("project", "PJ-02", {"name": "Other"})
        self.to_do("TD-07", {"title": "Rotate the key", "instructions": HANDMADE, "status": "open"},
                   owner="melle", by="melle")
        self.to_do("TD-08", {"title": "Drop the old bucket", "instructions": "Delete it in the console.",
                             "status": "wont_do", "note": "Still in use", "evidence": "PR 12"},
                   owner="melle", by="agent")
        self.to_do("TD-09", {"title": "Decide: which database", "instructions": "Choose one.",
                             "status": "open", "action": "decide"},
                   owner="melle", by="flow", context=["D-0123"])
        self.to_do("TD-10", {"title": "Revise: the plan", "instructions": "Rewrite.", "status": "done",
                             "note": "closed", "closed_by_flow": True}, owner="melle", by="melle")
        self.to_do("TD-11", {"title": "Answer the question on: X", "instructions": "Answer.",
                             "status": "open"}, owner="melle", by="melle")
        self.fact("assignment", "AS-D-0123", {"of": "D-0123", "to_do": json.dumps({"key": "TD-11", "entry": 2})},
                  {"assigned_to": ["melle"]})
        self.fact("assignment", "AS-D-0124", {"of": "D-0124", "to_do": json.dumps({"key": "TD-09"})})
        for key in ("TD-07", "TD-09", "TD-11"):
            self.fact("flow_run", f"RUN-{key}", {"flow": "to_do", "state": "open", "status": "active",
                                                 "subject_key": key})

    def hand_over(self, supervised_by=(), status="active"):
        """IS-5 handed over to ada before release A: Flow's "Pick up" To-Do, and IS-5's run."""
        self.to_do("TD-12", {"title": "Pick up IS-5", "instructions": "Pick it up.", "status": "open"},
                   owner="ada", by="flow", context=["IS-5"])
        self.fact("flow_run", "RUN-IS-5", {"flow": "build", "state": "building", "status": status,
                                           "subject_key": "IS-5"},
                  {"supervised_by": list(supervised_by)})

    def fact(self, kind, key, values, links=None, origins=None):
        self.data[kind][key] = {"key": key, "values": values, "links": links or {}, "origins": origins or {}}

    def to_do(self, key, values, owner, by, context=None):
        origin = {"by": by, "since": "2026-12-01T10:00:00Z", "cause": None}
        self.fact("to_do", key, values, {"in_inbox": ["PJ-01"], "context": context or ["SC-1"],
                                         "assignment": [f"AS-{key}"]},
                  {"in_inbox": origin, "context": origin})
        self.fact("assignment", f"AS-{key}", {"of": key, "deadline": "2026-12-20T17:00:00Z"},
                  {"assigned_to": [owner]},
                  {"assigned_to": {"by": "melle", "since": "2026-12-02T09:00:00Z", "cause": "handed"}})

    def facts(self, kind):
        return copy.deepcopy(list(self.data[kind].values()))

    def put(self, kind, values, cause):
        self.writes.append(("put", kind, dict(values), cause))
        assert kind == "instruction"
        number = max([int(k[3:]) for k in self.data[kind]], default=0) + 1
        key = f"IN-{number:02d}"
        fields = {k: v for k, v in values.items() if k != "for_project"}
        fields.setdefault("status", "open")
        self.fact(kind, key, fields, {"for_project": [values["for_project"]], "assignment": [f"AS-{key}"]},
                  {"for_project": {"by": "migration", "cause": cause}})
        # Flow gives a new open one its default owner, the decider, at once.
        owner = {"assigned_to": ["melle"]} if fields["status"] == "open" else {}
        self.fact("assignment", f"AS-{key}", {"of": key}, owner,
                  {"assigned_to": {"by": "flow", "cause": "default owner"}} if owner else {})
        return key

    def set(self, key, values, cause):
        self.writes.append(("set", key, dict(values), cause))
        kind = "assignment" if key.startswith("AS-") else "instruction"
        fact = self.data[kind][key]
        for name, value in values.items():
            if name == "assigned_to":
                fact["links"][name] = value.split(",") if value else []
                fact["origins"][name] = {"by": "migration", "cause": cause}
            else:
                fact["values"][name] = value

    def delete(self, key):
        self.writes.append(("delete", key))
        del self.data["to_do"][key]
        del self.data["assignment"][f"AS-{key}"]
        for run in self.data["flow_run"].values():
            if run["values"]["subject_key"] == key:
                run["values"]["status"] = "ended"


class InterruptedAtlas(FakeAtlas):
    def __init__(self):
        super().__init__()
        self.fail_on = None

    def delete(self, key):
        if key == self.fail_on:
            raise ValueError("connection lost")
        super().delete(key)


class MigrateTest(unittest.TestCase):
    def run_migration(self, atlas, apply=False, project=None):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            migrate.run(atlas, apply, project, wait=0)
        return json.loads(out.getvalue())

    def test_preview_writes_nothing_and_says_what_happens_to_each_to_do(self):
        atlas = FakeAtlas()
        preview = self.run_migration(atlas)
        self.assertEqual(atlas.writes, [])
        self.assertEqual({i["to_do"]: i["instruction"] for i in preview["convert"]},
                         {"TD-07": "IN-01", "TD-08": "IN-02"})
        self.assertEqual({i["to_do"] for i in preview["delete"]}, {"TD-09", "TD-10", "TD-11"})
        self.assertTrue(all(i["reasons"] for i in preview["delete"]))
        self.assertEqual({i["assignment"] for i in preview["clear"]}, {"AS-D-0123", "AS-D-0124"})
        self.assertEqual(len(preview["open_to_do_runs"]), 3)

    def test_apply_turns_hand_made_to_dos_into_instructions_and_removes_the_rest(self):
        atlas = FakeAtlas()
        applied = self.run_migration(atlas, True)
        self.assertEqual(applied["problems"], [])
        self.assertEqual(atlas.data["to_do"], {})
        self.assertFalse([k for k in atlas.data["assignment"] if k.startswith("AS-TD-")])
        self.assertFalse([a for a in atlas.data["assignment"].values() if a["values"].get("to_do")])
        self.assertFalse([r for r in atlas.data["flow_run"].values() if r["values"]["status"] != "ended"])

        rotate = atlas.data["instruction"][applied["instructions"]["TD-07"]]
        self.assertEqual(rotate["values"]["title"], "Rotate the key")
        self.assertEqual(rotate["values"]["why"], "the key expires.")
        self.assertTrue(rotate["values"]["steps"].startswith("1. Open the portal"))
        self.assertIn("$ rotate --now", rotate["values"]["steps"])
        self.assertEqual(rotate["values"]["status"], "open")
        self.assertEqual(rotate["links"]["for_project"], ["PJ-01"])
        part = atlas.data["assignment"][f"AS-{rotate['key']}"]
        self.assertEqual(part["links"]["assigned_to"], ["melle"])
        self.assertEqual(part["values"]["deadline"], "2026-12-20T17:00:00Z")
        self.assertIn("AS-TD-07", part["origins"]["assigned_to"]["cause"])

        dropped = atlas.data["instruction"][applied["instructions"]["TD-08"]]
        self.assertEqual(dropped["values"]["status"], "done")
        self.assertIn("Still in use", dropped["values"]["note"])
        self.assertNotEqual(dropped["values"]["note"], "Still in use")
        self.assertEqual(dropped["values"]["evidence"], "PR 12")
        self.assertNotIn("why", dropped["values"])
        self.assertEqual(dropped["values"]["steps"], "Delete it in the console.")
        # Made done in its create, never closed afterwards: only its assignee may choose.
        self.assertFalse([w for w in atlas.writes if w[0] == "set" and w[1].startswith("IN-")])

    def test_a_second_apply_writes_nothing(self):
        atlas = FakeAtlas()
        self.run_migration(atlas, True)
        writes = len(atlas.writes)
        self.run_migration(atlas, True)
        self.assertEqual(len(atlas.writes), writes)
        self.assertEqual(len(atlas.data["instruction"]), 2)

    def test_an_interrupted_apply_resumes_without_a_second_instruction(self):
        atlas = InterruptedAtlas()
        atlas.fail_on = "TD-08"
        with self.assertRaises(ValueError):
            self.run_migration(atlas, True)
        self.assertIn("TD-08", atlas.data["to_do"])
        preview = self.run_migration(atlas)
        self.assertEqual([i["made"] for i in preview["convert"] if i["to_do"] == "TD-08"], [True])
        atlas.fail_on = None
        applied = self.run_migration(atlas, True)
        self.assertEqual(applied["problems"], [])
        self.assertEqual(len(atlas.data["instruction"]), 2)
        self.assertEqual(atlas.data["to_do"], {})

    def test_an_apply_interrupted_among_flows_to_dos_still_deletes_them_on_resume(self):
        atlas = InterruptedAtlas()
        atlas.fail_on = "TD-10"
        with self.assertRaises(ValueError):
            self.run_migration(atlas, True)
        atlas.fail_on = None
        applied = self.run_migration(atlas, True)
        self.assertEqual(applied["problems"], [])
        self.assertEqual(sorted(applied["instructions"]), ["TD-07", "TD-08"])
        self.assertEqual(atlas.data["to_do"], {})

    def test_a_to_do_in_no_inbox_needs_a_project_and_refuses_without_writes(self):
        atlas = FakeAtlas()
        atlas.data["to_do"]["TD-07"]["links"]["in_inbox"] = []
        with self.assertRaisesRegex(ValueError, "TD-07"):
            self.run_migration(atlas, True)
        self.assertEqual(atlas.writes, [])
        applied = self.run_migration(atlas, True, project="PJ-02")
        rotate = atlas.data["instruction"][applied["instructions"]["TD-07"]]
        self.assertEqual(rotate["links"]["for_project"], ["PJ-02"])

    def test_an_unknown_project_refuses_without_writes(self):
        atlas = FakeAtlas()
        with self.assertRaises(ValueError):
            self.run_migration(atlas, True, project="PJ-99")
        self.assertEqual(atlas.writes, [])

    def test_a_hand_over_nobody_picked_up_yet_refuses_without_writes(self):
        atlas = FakeAtlas()
        atlas.hand_over()
        preview = self.run_migration(atlas)
        self.assertEqual([(h["to_do"], h["subject"], h["holder"]) for h in preview["pending_hand_overs"]],
                         [("TD-12", "IS-5", ["ada"])])
        with self.assertRaisesRegex(ValueError, "IS-5"):
            self.run_migration(atlas, True)
        self.assertEqual(atlas.writes, [])

    def test_a_hand_over_picked_up_or_ended_is_deleted_as_flows_to_do(self):
        for supervised_by, status in ((["ada"], "active"), ([], "ended")):
            atlas = FakeAtlas()
            atlas.hand_over(supervised_by, status)
            self.assertEqual(self.run_migration(atlas)["pending_hand_overs"], [])
            applied = self.run_migration(atlas, True)
            self.assertEqual(applied["problems"], [])
            self.assertIn("TD-12", applied["deleted"])
            self.assertEqual(atlas.data["to_do"], {})

    def test_a_to_do_changed_after_the_read_is_not_converted(self):
        atlas = FakeAtlas()
        original = atlas.facts

        def changing(kind):
            facts = original(kind)
            if kind == "to_do" and any(w[0] == "set" for w in atlas.writes):
                for fact in facts:
                    fact["values"]["title"] += " (edited)"
            return facts

        atlas.facts = changing
        with self.assertRaises(ValueError):
            self.run_migration(atlas, True)
        self.assertEqual(atlas.data["instruction"], {})

    def test_split_keeps_text_without_numbered_steps_whole(self):
        self.assertEqual(migrate.split("Just do it.\nCarefully."), ("", "Just do it.\nCarefully."))
        why, steps = migrate.split("WHY: because\r\n1. one\r\n2. two")
        self.assertEqual(why, "because")
        self.assertEqual(steps, "1. one\n2. two")

    def test_refuses_live_or_redirected_private_environment(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "env.json"
            for settings in (
                {"env": "prod", "control": {"host": "127.0.0.1", "port": 8000}},
                {"env": "test", "fly": {}, "control": {"host": "127.0.0.1", "port": 8000}},
                {"env": "test", "control": {"host": "127.0.0.1", "port": 7693}},
                {"env": "test", "control": {"host": "10.0.0.1", "port": 8000}},
            ):
                path.write_text(json.dumps(settings))
                with self.assertRaises(ValueError):
                    migrate.Atlas(path)
            path.write_text(json.dumps({"env": "test", "control": {"host": "127.0.0.1", "port": 8000}}))
            with patch.dict("os.environ", {"ATLAS_CONTROL_ENDPOINT": "tls://example"}):
                with self.assertRaises(ValueError):
                    migrate.Atlas(path)

    def test_production_requires_confirmation_before_connecting(self):
        with patch("sys.argv", ["migrate", "--production", "--apply"]), \
             patch.object(migrate, "Atlas") as atlas, \
             contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(migrate.main(), 1)
            atlas.assert_not_called()

    def test_live_targets_reject_an_environment_override(self):
        for live in ("test", "prod"):
            with patch.dict("os.environ", {"ATLAS_ENV_FILE": "/tmp/other.json"}, clear=True):
                with self.assertRaisesRegex(ValueError, "without ATLAS_ENV_FILE"):
                    migrate.Atlas(live=live)

    def test_live_targets_are_the_repositorys_and_write_as_the_migration(self):
        cases = {
            "test": {"env": "test", "control": {"host": "127.0.0.1", "port": 7693},
                     "fly": {"app": "eyra-atlas-test", "rela_app": "eyra-atlas-test-rela"}},
            "prod": {"env": "prod", "control": {"host": "127.0.0.1", "port": 7593},
                     "fly": {"app": "eyra-atlas", "rela_app": "eyra-atlas-rela", "in_use": True}},
        }
        for live, settings in cases.items():
            with tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                path = root / f"products/software_factory/environments/{live}.json"
                path.parent.mkdir(parents=True)
                path.write_text(json.dumps(dict(settings, fly=dict(settings["fly"], app="elsewhere"))))
                with patch.object(migrate, "ROOT", root), patch.dict("os.environ", {}, clear=True):
                    with self.assertRaises(ValueError):
                        migrate.Atlas(live=live)
                path.write_text(json.dumps(settings))
                with patch.object(migrate, "ROOT", root), patch.dict("os.environ", {}, clear=True), \
                     patch("subprocess.run") as command:
                    command.return_value.returncode = 0
                    command.return_value.stdout = '{"key": "IN-01"}'
                    atlas = migrate.Atlas(live=live)
                    self.assertEqual(atlas.put("instruction", {"title": "T", "steps": "1. a\n2. b"}, "why"),
                                     "IN-01")
                    argv, env = command.call_args.args[0], command.call_args.kwargs["env"]
                    self.assertEqual(argv[-3:], ["--env", live, "--json"])
                    self.assertEqual(env["ATLAS_ENV_FILE"], str(path.resolve()))
                    self.assertEqual(env["ATLAS_AS"], "migration")


if __name__ == "__main__":
    unittest.main()
