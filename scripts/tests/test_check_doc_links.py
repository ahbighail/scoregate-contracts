"""Regression tests for scripts/check-doc-links.py (#586)."""

import importlib.util
import io
import os
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path


MODULE_PATH = os.path.join(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
    "check-doc-links.py",
)


def _load_module():
    spec = importlib.util.spec_from_file_location("check_doc_links", MODULE_PATH)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class CheckDocLinksTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module = _load_module()

    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory(dir=self.module.ROOT)
        self.tmppath = Path(self._tmpdir.name)
        (self.tmppath / "existing.md").write_text("# Existing\n", encoding="utf-8")

    def tearDown(self):
        self._tmpdir.cleanup()

    def _run_main(self, doc_path: Path):
        stdout = io.StringIO()
        stderr = io.StringIO()
        with redirect_stdout(stdout), redirect_stderr(stderr):
            rc = self.module.main([str(doc_path)])
        return rc, stdout.getvalue(), stderr.getvalue()

    def test_missing_file_with_parentheses_in_double_quoted_title_reports_line(self):
        doc = self.tmppath / "guide.md"
        doc.write_text(
            '# Guide\n\nSee [instructions](missing.md "Build (Linux)") for details.\n',
            encoding="utf-8",
        )
        rc, _, stderr = self._run_main(doc)
        self.assertEqual(rc, 1)
        rel = doc.relative_to(self.module.ROOT)
        self.assertIn(f"{rel}:3: link 'missing.md' does not exist", stderr)

    def test_missing_file_with_parentheses_in_single_quoted_title_reports_line(self):
        doc = self.tmppath / "guide.md"
        doc.write_text(
            "# Guide\nSee [instructions](missing.md 'Build (Linux)').\n",
            encoding="utf-8",
        )
        rc, _, stderr = self._run_main(doc)
        self.assertEqual(rc, 1)
        rel = doc.relative_to(self.module.ROOT)
        self.assertIn(f"{rel}:2: link 'missing.md' does not exist", stderr)

    def test_missing_file_with_escaped_quotes_and_parens_in_title(self):
        doc = self.tmppath / "guide.md"
        doc.write_text(
            'See [instructions](missing.md "Build \\"Linux\\" (x64)").\n',
            encoding="utf-8",
        )
        rc, _, stderr = self._run_main(doc)
        self.assertEqual(rc, 1)
        rel = doc.relative_to(self.module.ROOT)
        self.assertIn(f"{rel}:1: link 'missing.md' does not exist", stderr)

    def test_existing_file_with_parentheses_in_title_passes(self):
        doc = self.tmppath / "guide.md"
        doc.write_text(
            'See [existing](existing.md "Build (Linux)") and '
            "[also existing](existing.md 'Run (macOS)').\n",
            encoding="utf-8",
        )
        rc, stdout, stderr = self._run_main(doc)
        self.assertEqual(rc, 0)
        self.assertEqual(stderr, "")
        self.assertIn("No broken local links", stdout)


if __name__ == "__main__":
    unittest.main()
