"""Regression tests for scripts/wasm-size-report.sh (#591)."""

import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path


SCRIPT_PATH = os.path.join(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
    "wasm-size-report.sh",
)


class WasmSizeReportTests(unittest.TestCase):
    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmpdir = Path(self._tmpdir.name)
        self.stub_dir = self.tmpdir / "bin"
        self.stub_dir.mkdir()
        twiggy = self.stub_dir / "twiggy"
        twiggy.write_text(
            "#!/usr/bin/env bash\n"
            'echo "stub twiggy $*"\n',
            encoding="utf-8",
        )
        twiggy.chmod(twiggy.stat().st_mode | stat.S_IXUSR)

        self.mock_wasm = self.tmpdir / "mock_amm.wasm"
        self.mock_wasm.write_bytes(b"\x00asm\x01\x00\x00\x00")

    def tearDown(self):
        self._tmpdir.cleanup()

    def test_report_heading_and_binary_path_use_selected_artifact(self):
        out_report = self.tmpdir / "report.md"
        env = os.environ.copy()
        env["PATH"] = f"{self.stub_dir}:{env.get('PATH', '')}"

        res = subprocess.run(
            [
                "bash",
                SCRIPT_PATH,
                "--wasm",
                str(self.mock_wasm),
                "--output",
                str(out_report),
            ],
            env=env,
            capture_output=True,
            text=True,
        )
        self.assertEqual(res.returncode, 0, msg=res.stderr)

        report = out_report.read_text(encoding="utf-8")
        self.assertIn("# WASM Binary Size Report: mock_amm.wasm", report)
        self.assertIn(f"Binary: {self.mock_wasm}", report)
        self.assertNotIn("scoregate-score.wasm", report)


if __name__ == "__main__":
    unittest.main()
