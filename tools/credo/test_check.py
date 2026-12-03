import contextlib
import importlib.util
import io
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest import mock

CHECK = Path(__file__).with_name("check.py")
CLEAN = 'defmodule Example do\n  @moduledoc "Example."\n\n  def value, do: :ok\nend\n'
BAD = CLEAN.replace(':ok', 'dbg(:ok)')


class CredoGateTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.git("init", "-q")
        self.git("config", "user.email", "test@example.invalid")
        self.git("config", "user.name", "Test")
        self.source = self.root / "platform" / "app" / "lib" / "example.ex"
        self.source.parent.mkdir(parents=True)
        self.source.write_text(CLEAN)
        self.git("add", ".")
        self.git("commit", "-qm", "baseline")

    def git(self, *args):
        return subprocess.run(["git", *args], cwd=self.root, check=True, capture_output=True)

    def gate(self, mode):
        return subprocess.run(["python3", str(CHECK), mode], cwd=self.root,
                              capture_output=True, text=True, env=os.environ.copy())

    def test_real_findings_use_index_not_worktree_and_keep_baseline(self):
        self.source.write_text(BAD)
        self.git("add", ".")
        self.source.write_text(CLEAN)
        result = self.gate("staged")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("Credo.Check.Warning.Dbg", result.stdout)
        self.git("commit", "-qm", "existing finding")
        self.source.write_text(BAD.replace("Example.", "An example."))
        self.git("add", ".")
        result = self.gate("staged")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        result = self.gate("all")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("Credo.Check.Warning.Dbg", result.stdout)

    def test_moved_finding_is_baselined_but_new_finding_is_reported(self):
        self.source.write_text(BAD)
        self.git("add", ".")
        self.git("commit", "-qm", "existing finding")
        moved = BAD.replace("  def value", "  # Context.\n  def value")
        self.source.write_text(moved)
        self.git("add", ".")
        result = self.gate("staged")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        with_new = moved.replace("end\n", "\n  def other, do: dbg(:new)\nend\n")
        self.source.write_text(with_new)
        self.git("add", ".")
        result = self.gate("staged")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(result.stdout.count("Credo.Check.Warning.Dbg"), 1, result.stdout)
        self.source.write_text(moved.replace("dbg(:ok)", "dbg(:changed)"))
        self.git("add", ".")
        result = self.gate("staged")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("Credo.Check.Warning.Dbg", result.stdout)

    def test_merge_baselines_both_parents_without_hiding_new_findings(self):
        self.git("branch", "ours")
        self.git("checkout", "-qb", "incoming")
        self.source.write_text(BAD)
        self.git("add", ".")
        self.git("commit", "-qm", "incoming finding")

        self.git("checkout", "-q", "ours")
        head_source = self.source.with_name("head.ex")
        head_bad = BAD.replace("Example", "HeadExample")
        head_source.write_text(head_bad)
        self.git("add", ".")
        self.git("commit", "-qm", "head finding")
        self.git("merge", "--no-commit", "--no-ff", "incoming")

        head_moved = head_bad.replace("  def value", "  # Context.\n  def value")
        head_source.write_text(head_moved)
        self.git("add", ".")
        result = self.gate("staged")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

        self.source.write_text(BAD.replace("end\n", "\n  def other, do: dbg(:new)\nend\n"))
        self.git("add", ".")
        result = self.gate("staged")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(result.stdout.count("Credo.Check.Warning.Dbg"), 1, result.stdout)

        self.source.write_text(BAD)
        added = self.source.with_name("added.ex")
        added.write_text(BAD.replace("Example", "AddedExample"))
        self.git("add", ".")
        result = self.gate("staged")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("added.ex", result.stdout)
        self.assertEqual(result.stdout.count("Credo.Check.Warning.Dbg"), 1, result.stdout)

        added.unlink()
        self.git("add", ".")
        renamed = head_source.with_name("renamed.ex")
        self.git("mv", str(head_source), str(renamed))
        result = self.gate("staged")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        renamed.write_text(head_moved.replace("end\n", "\n  def other, do: dbg(:new)\nend\n"))
        self.git("add", ".")
        result = self.gate("staged")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(result.stdout.count("Credo.Check.Warning.Dbg"), 1, result.stdout)

    def test_renamed_baseline_does_not_hide_new_findings(self):
        self.source.write_text(BAD)
        self.git("add", ".")
        self.git("commit", "-qm", "existing finding")
        renamed = self.source.with_name("renamed.ex")
        self.git("mv", str(self.source), str(renamed))
        result = self.gate("staged")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

        renamed.write_text(BAD.replace("end\n", "\n  def other, do: dbg(:new)\nend\n"))
        self.git("add", ".")
        result = self.gate("staged")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(result.stdout.count("Credo.Check.Warning.Dbg"), 1, result.stdout)

        renamed.write_text(BAD)
        renamed.with_name("added.ex").write_text(BAD.replace("Example", "Another"))
        self.git("add", ".")
        result = self.gate("staged")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("added.ex", result.stdout)
        self.assertEqual(result.stdout.count("Credo.Check.Warning.Dbg"), 1, result.stdout)

    def test_renamed_module_keeps_existing_findings_and_reports_new_ones(self):
        baseline = BAD.replace("Example.", "A sufficiently long unchanged module documentation for rename detection.")
        baseline = baseline.replace("defmodule Example", "defmodule AtlasBFF.Example")
        self.source.write_text(baseline)
        self.git("add", ".")
        self.git("commit", "-qm", "existing finding")
        renamed = self.source.with_name("renamed.ex")
        self.git("mv", str(self.source), str(renamed))
        moved = baseline.replace("AtlasBFF.Example", "AtlasControl.Backend.Example")
        renamed.write_text(moved)
        self.git("add", ".")
        self.assertIn(b"R", self.git("diff", "--cached", "--name-status", "--find-renames").stdout)
        result = self.gate("staged")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

        renamed.write_text(moved.replace("end\n", "\n  def other, do: dbg(:new)\nend\n"))
        self.git("add", ".")
        self.assertIn(b"R", self.git("diff", "--cached", "--name-status", "--find-renames").stdout)
        result = self.gate("staged")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(result.stdout.count("Credo.Check.Warning.Dbg"), 1, result.stdout)

    def test_renamed_scope_requires_matching_declaration_and_full_fingerprint(self):
        spec = importlib.util.spec_from_file_location("credo_check", CHECK)
        checker = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(checker)
        old_path = b"platform/app/lib/example.ex"
        new_path = b"platform/app/lib/renamed.ex"
        old_source = ("defmodule AtlasBFF.Example do\n"
                      "  def value, do: :ok\nend\n"
                      "defmodule AtlasBFF.Second do\n"
                      "  def value, do: :ok\nend\n")
        new_source = old_source.replace("AtlasBFF.", "AtlasControl.Backend.")
        old_issue = {"filename": os.fsdecode(old_path), "line_no": 2, "column": 3,
                     "scope": "AtlasBFF.Example.value", "check": "Old.Check",
                     "message": "finding", "trigger": "value"}

        def run(old_issues, new_issues):
            def analyze(_files, directory):
                old = directory.name == "head"
                path = directory / os.fsdecode(old_path if old else new_path)
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(old_source if old else new_source)
                return old_issues if old else new_issues

            output = io.StringIO()
            with (mock.patch.object(checker.sys, "argv", ["check.py", "staged"]),
                  mock.patch.object(checker, "git", return_value=b"."),
                  mock.patch.object(checker.os, "chdir"),
                  mock.patch.object(checker, "entries", side_effect=[{new_path: b"new"},
                                                                    {old_path: b"old"}]),
                  mock.patch.object(checker, "renames", return_value={new_path: old_path}),
                  mock.patch.object(checker, "analyze", side_effect=analyze),
                  contextlib.redirect_stdout(output)):
                return checker.main(), output.getvalue()

        moved = {**old_issue, "filename": os.fsdecode(new_path),
                 "scope": "AtlasControl.Backend.Example.value"}
        self.assertEqual(run([old_issue], [moved])[0], 0)
        self.assertEqual(run([old_issue], [moved, moved])[0], 1)
        self.assertEqual(run([old_issue], [{**moved, "check": "New.Check"}])[0], 1)
        self.assertEqual(run([old_issue], [{**moved, "trigger": "other"}])[0], 1)
        unrelated_old = {**old_issue, "scope": "AtlasBFF.Example.Other.value"}
        unrelated_new = {**moved, "scope": "AtlasControl.Backend.Example.Other.value"}
        self.assertEqual(run([unrelated_old], [unrelated_new])[0], 1)
        declaration_old = {**old_issue, "line_no": 1, "scope": "AtlasBFF.Example"}
        declaration_new = {**moved, "line_no": 1, "scope": "AtlasControl.Backend.Example"}
        self.assertEqual(run([declaration_old], [declaration_new])[0], 0)
        second_old = {**old_issue, "line_no": 5, "scope": "AtlasBFF.Second.value"}
        second_new = {**moved, "line_no": 5, "scope": "AtlasControl.Backend.Second.value"}
        self.assertEqual(run([old_issue, second_old], [moved, second_new])[0], 0)
        changed_function = {**moved, "scope": "AtlasControl.Backend.Example.other"}
        self.assertEqual(run([old_issue], [changed_function])[0], 1)
        metric_old = {**old_issue, "check": "Credo.Check.Warning.StructFieldAmount",
                      "message": "Struct has more than 31 fields (35 found)."}
        metric_new = {**metric_old, "filename": os.fsdecode(new_path), "scope": moved["scope"]}
        self.assertEqual(run([metric_old], [metric_new])[0], 0)
        improved = {**metric_new, "message": metric_new["message"].replace("35", "34")}
        regressed = {**metric_new, "message": metric_new["message"].replace("35", "36")}
        self.assertEqual(run([metric_old], [improved])[0], 0)
        self.assertEqual(run([metric_old], [regressed])[0], 1)

    def assert_metric_change(self, source, check):
        baseline = source(13)
        self.source.write_text(baseline)
        self.git("add", ".")
        self.git("commit", "-qm", "existing metric finding")
        self.source.write_text(source(12).replace("  def", "  # Context.\n  def", 1))
        self.git("add", ".")
        result = self.gate("staged")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.source.write_text(source(14))
        self.git("add", ".")
        result = self.gate("staged")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(check, result.stdout)
        self.source.write_text(baseline)
        self.source.with_name("other.ex").write_text(source(13).replace("Example", "Other"))
        self.git("add", ".")
        result = self.gate("staged")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(check, result.stdout)

    def test_cyclomatic_complexity_is_reported_but_never_blocks(self):
        def source(amount):
            expression = " and\n      ".join(f"value.a{i}" for i in range(amount + 1))
            return ('defmodule Example do\n  @moduledoc "Example."\n\n'
                    f'  def value(value) do\n    {expression}\n  end\nend\n')

        self.source.write_text(source(13))
        self.git("add", ".")
        result = self.gate("all")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Credo.Check.Refactor.CyclomaticComplexity", result.stdout)
        self.assertIn("(not blocking)", result.stdout)
        self.assertIn("0 blocking and 1 non-blocking findings", result.stdout)
        result = self.gate("staged")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Credo.Check.Refactor.CyclomaticComplexity", result.stdout)
        self.source.write_text(BAD)
        self.git("add", ".")
        result = self.gate("all")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("1 blocking and 0 non-blocking findings", result.stdout)

    def test_nesting_blocks_never_and_aliases_are_not_suggested(self):
        self.source.write_text(
            'defmodule Example do\n  @moduledoc "Example."\n\n'
            '  def value(a) do\n    if a do\n      if a do\n        if a do\n'
            '          if a, do: Some.Deep.Module.call(a), else: Some.Deep.Module.call(a)\n'
            '        end\n      end\n    end\n  end\nend\n')
        self.git("add", ".")
        result = self.gate("all")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Credo.Check.Refactor.Nesting", result.stdout)
        self.assertNotIn("Credo.Check.Design.AliasUsage", result.stdout)

    def test_struct_field_amount_improvement_and_regression(self):
        def source(amount):
            fields = "".join(f"    field_{i}: nil,\n" for i in range(amount + 22))
            return ('defmodule Example do\n  @moduledoc "Example."\n\n'
                    f'  defstruct [\n{fields}  ]\nend\n')

        self.assert_metric_change(source, "Credo.Check.Warning.StructFieldAmount")

    def test_invalid_source_is_an_error(self):
        self.source.write_text("defmodule Broken do\n")
        self.git("add", ".")
        result = self.gate("staged")
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)

    def test_generated_and_untracked_sources_are_not_analyzed(self):
        generated = self.root / "platform" / "app" / "tmp" / "generated.ex"
        generated.parent.mkdir(parents=True)
        generated.write_text("not valid (\n")
        self.git("add", ".")
        self.source.with_name("untracked.ex").write_text("not valid (\n")
        result = self.gate("all")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("1 tracked index files", result.stdout)


if __name__ == "__main__":
    unittest.main()
