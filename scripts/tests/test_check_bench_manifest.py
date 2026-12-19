"""Regression tests for scripts/check-bench-manifest.sh (#587)."""

import os
import subprocess
import tempfile
import unittest


REPO_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SCRIPT_PATH = os.path.join(REPO_ROOT, "scripts", "check-bench-manifest.sh")


class CheckBenchManifestTests(unittest.TestCase):
    def _run_check(self, crate_dir):
        env = os.environ.copy()
        env["CRATE_DIR"] = crate_dir
        return subprocess.run(
            ["bash", SCRIPT_PATH],
            cwd=REPO_ROOT,
            env=env,
            capture_output=True,
            text=True,
        )

    def test_custom_path_benchmark_passes(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            benches_dir = os.path.join(tmpdir, "benches")
            os.makedirs(benches_dir)
            with open(os.path.join(tmpdir, "Cargo.toml"), "w", encoding="utf-8") as handle:
                handle.write(
                    '[package]\nname = "demo"\nversion = "0.1.0"\n\n'
                    '[[bench]]\nname = "throughput"\nharness = false\npath = "benches/measure.rs"\n'
                )
            with open(os.path.join(benches_dir, "measure.rs"), "w", encoding="utf-8") as handle:
                handle.write("criterion_main!(benches);\n")

            result = self._run_check(tmpdir)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("All 1 Criterion benchmarks are declared", result.stdout)

    def test_default_and_dot_slash_paths_pass(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            benches_dir = os.path.join(tmpdir, "benches")
            os.makedirs(benches_dir)
            with open(os.path.join(tmpdir, "Cargo.toml"), "w", encoding="utf-8") as handle:
                handle.write(
                    '[package]\nname = "demo"\nversion = "0.1.0"\n\n'
                    '[[bench]]\nname = "default_bench"\nharness = false\n\n'
                    '[[bench]]\nname = "explicit"\nharness = false\npath = "./benches/custom.rs"\n'
                )
            with open(os.path.join(benches_dir, "default_bench.rs"), "w", encoding="utf-8") as handle:
                handle.write("criterion_main!(benches);\n")
            with open(os.path.join(benches_dir, "custom.rs"), "w", encoding="utf-8") as handle:
                handle.write("criterion_main!(benches);\n")

            result = self._run_check(tmpdir)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("All 2 Criterion benchmarks are declared", result.stdout)

    def test_missing_custom_path_source_fails(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            benches_dir = os.path.join(tmpdir, "benches")
            os.makedirs(benches_dir)
            with open(os.path.join(tmpdir, "Cargo.toml"), "w", encoding="utf-8") as handle:
                handle.write(
                    '[package]\nname = "demo"\nversion = "0.1.0"\n\n'
                    '[[bench]]\nname = "throughput"\nharness = false\npath = "benches/missing.rs"\n'
                )

            result = self._run_check(tmpdir)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("has no benches/missing.rs", result.stderr)

    def test_undeclared_criterion_source_fails(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            benches_dir = os.path.join(tmpdir, "benches")
            os.makedirs(benches_dir)
            with open(os.path.join(tmpdir, "Cargo.toml"), "w", encoding="utf-8") as handle:
                handle.write('[package]\nname = "demo"\nversion = "0.1.0"\n')
            with open(os.path.join(benches_dir, "measure.rs"), "w", encoding="utf-8") as handle:
                handle.write("criterion_main!(benches);\n")

            result = self._run_check(tmpdir)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("benches/measure.rs uses criterion_main!", result.stderr)


if __name__ == "__main__":
    unittest.main()
