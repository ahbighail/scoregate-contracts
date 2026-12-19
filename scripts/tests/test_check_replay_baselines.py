"""Regression tests for scripts/check_replay_baselines.py (#604, #605, #606)."""

import importlib.util
import io
import json
import os
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr
from unittest import mock


MODULE_PATH = os.path.join(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
    "check_replay_baselines.py",
)


def _load_module():
    spec = importlib.util.spec_from_file_location("check_replay_baselines", MODULE_PATH)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class CheckReplayBaselinesTests(unittest.TestCase):
    def setUp(self):
        self.module = _load_module()

    def test_unrecognized_option_fails_before_invoking_cargo(self):
        stderr = io.StringIO()
        with mock.patch.object(self.module, "collect") as mock_collect, redirect_stderr(stderr):
            with self.assertRaises(SystemExit) as ctx:
                self.module.main(["--updat"])
        self.assertEqual(ctx.exception.code, 2)
        self.assertIn("usage:", stderr.getvalue())
        mock_collect.assert_not_called()

    def test_unexpected_positional_argument_fails_before_invoking_cargo(self):
        stderr = io.StringIO()
        with mock.patch.object(self.module, "collect") as mock_collect, redirect_stderr(stderr):
            with self.assertRaises(SystemExit) as ctx:
                self.module.main(["extra"])
        self.assertEqual(ctx.exception.code, 2)
        self.assertIn("usage:", stderr.getvalue())
        mock_collect.assert_not_called()

    def test_update_flag_is_accepted(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            baseline = os.path.join(tmpdir, "expected.json")
            sample = {"replay": {"a": {"processed": 1}}, "failure_injection": {"entries": ["x"]}}
            with mock.patch.object(self.module, "BASELINE", baseline), \
                 mock.patch.object(self.module, "collect", return_value=sample):
                rc = self.module.main(["--update"])
            self.assertEqual(rc, 0)
            with open(baseline, encoding="utf-8") as handle:
                self.assertEqual(json.load(handle), sample)

    def test_atomic_write_preserves_previous_file_on_dump_failure(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            baseline = os.path.join(tmpdir, "expected.json")
            original_bytes = b'{\n  "original": true\n}\n'
            with open(baseline, "wb") as handle:
                handle.write(original_bytes)

            def failing_dump(data, handle, **kwargs):
                handle.write('{"partial": ')
                handle.flush()
                raise OSError("simulated disk full")

            with mock.patch.object(self.module.json, "dump", side_effect=failing_dump):
                with self.assertRaises(OSError):
                    self.module.write_baseline_atomically(baseline, {"new": True})

            with open(baseline, "rb") as handle:
                self.assertEqual(handle.read(), original_bytes)
            self.assertEqual(os.listdir(tmpdir), ["expected.json"])

    def test_atomic_write_cleans_up_temp_file_on_replace_failure(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            baseline = os.path.join(tmpdir, "expected.json")
            original_bytes = b'{\n  "original": true\n}\n'
            with open(baseline, "wb") as handle:
                handle.write(original_bytes)

            with mock.patch.object(self.module.os, "replace", side_effect=OSError("replace failed")):
                with self.assertRaises(OSError):
                    self.module.write_baseline_atomically(baseline, {"new": True})

            with open(baseline, "rb") as handle:
                self.assertEqual(handle.read(), original_bytes)
            self.assertEqual(os.listdir(tmpdir), ["expected.json"])

    def test_run_replay_passes_locked_flag_to_cargo(self):
        completed = subprocess.CompletedProcess(args=[], returncode=0, stdout="ok", stderr="")
        with mock.patch.object(self.module.subprocess, "run", return_value=completed) as mock_run:
            out = self.module.run_replay("replay", "fixture.ndjson")
        self.assertEqual(out, "ok")
        cmd = mock_run.call_args[0][0]
        self.assertEqual(cmd[:3], ["cargo", "run", "--locked"])

    def test_run_replay_fails_when_locked_cargo_fails(self):
        completed = subprocess.CompletedProcess(
            args=[],
            returncode=101,
            stdout="",
            stderr="error: the lock file Cargo.lock needs to be updated but --locked was passed",
        )
        with mock.patch.object(self.module.subprocess, "run", return_value=completed):
            with self.assertRaises(SystemExit) as ctx:
                self.module.run_replay("replay", "fixture.ndjson")
        self.assertIn("failed (exit 101)", str(ctx.exception))
        self.assertIn("--locked", str(ctx.exception))


if __name__ == "__main__":
    unittest.main()
