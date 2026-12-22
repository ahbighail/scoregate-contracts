"""Regression tests for scripts/check-bench-manifest.sh (#588, #589)."""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path


SCRIPT_PATH = os.path.join(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
    "check-bench-manifest.sh",
)


class CheckBenchManifestTests(unittest.TestCase):
    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.crate_dir = Path(self._tmpdir.name)
        (self.crate_dir / "benches").mkdir()

    def tearDown(self):
        self._tmpdir.cleanup()

    def _run_checker(self):
        env = os.environ.copy()
        env["CRATE_DIR"] = str(self.crate_dir)
        return subprocess.run(
            ["bash", SCRIPT_PATH],
            env=env,
            capture_output=True,
            text=True,
        )

    def test_commented_and_string_criterion_main_are_ignored(self):
        (self.crate_dir / "Cargo.toml").write_text(
            '[package]\nname = "demo"\nversion = "0.1.0"\n\n'
            '[[bench]]\nname = "real_bench"\nharness = false\n',
            encoding="utf-8",
        )
        (self.crate_dir / "benches" / "helper.rs").write_text(
            "// Example: criterion_main!(benches);\n"
            "/// Doc comment: criterion_main!(benches);\n"
            "/* Block comment: criterion_main!(benches); */\n"
            "/* Outer /* nested */ criterion_main!(benches); */\n"
            'pub const EXAMPLE: &str = "criterion_main!(benches);";\n'
            'pub const RAW: &str = r#"criterion_main!(benches);"#;\n',
            encoding="utf-8",
        )
        (self.crate_dir / "benches" / "real_bench.rs").write_text(
            "use criterion::criterion_main;\n"
            "criterion_main!(benches);\n",
            encoding="utf-8",
        )

        res = self._run_checker()
        self.assertEqual(res.returncode, 0, msg=res.stderr)
        self.assertIn("All 1 Criterion benchmarks are declared with harness = false.", res.stdout)

    def test_actual_criterion_main_without_manifest_entry_fails(self):
        (self.crate_dir / "Cargo.toml").write_text(
            '[package]\nname = "demo"\nversion = "0.1.0"\n',
            encoding="utf-8",
        )
        (self.crate_dir / "benches" / "undeclared.rs").write_text(
            "criterion_main!(benches);\n",
            encoding="utf-8",
        )

        res = self._run_checker()
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("benches/undeclared.rs uses criterion_main!", res.stderr)

    def test_indented_toml_with_inline_comments_passes(self):
        (self.crate_dir / "Cargo.toml").write_text(
            '[package]\nname = "demo"\nversion = "0.1.0"\n\n'
            "  [[bench]] # benchmark table\n"
            '    name = "indented_bench" # bench name\n'
            "    harness = false # use criterion\n",
            encoding="utf-8",
        )
        (self.crate_dir / "benches" / "indented_bench.rs").write_text(
            "criterion_main!(benches);\n",
            encoding="utf-8",
        )

        res = self._run_checker()
        self.assertEqual(res.returncode, 0, msg=res.stderr)
        self.assertIn("All 1 Criterion benchmarks are declared with harness = false.", res.stdout)

    def test_harness_true_still_fails_for_criterion_entry_point(self):
        (self.crate_dir / "Cargo.toml").write_text(
            '[package]\nname = "demo"\nversion = "0.1.0"\n\n'
            "[[bench]]\n"
            'name = "enabled_harness"\n'
            "harness = true # default harness\n",
            encoding="utf-8",
        )
        (self.crate_dir / "benches" / "enabled_harness.rs").write_text(
            "criterion_main!(benches);\n",
            encoding="utf-8",
        )

        res = self._run_checker()
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("benches/enabled_harness.rs uses criterion_main!", res.stderr)


if __name__ == "__main__":
    unittest.main()
