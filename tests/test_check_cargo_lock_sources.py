#!/usr/bin/env python3
"""Unit tests for tools/check_cargo_lock_sources.py."""

import unittest

from tools.check_cargo_lock_sources import find_source_violations, is_pinned_git_source

FULL_SHA = "0123456789abcdef0123456789abcdef01234567"
OTHER_SHA = "fedcba9876543210fedcba9876543210fedcba98"


class TestCheckCargoLockSources(unittest.TestCase):
    def test_full_revision_accepted(self) -> None:
        self.assertTrue(
            is_pinned_git_source(f"git+https://github.com/org/repo?rev={FULL_SHA}")
        )
        self.assertTrue(
            is_pinned_git_source(
                f"git+https://github.com/org/repo?rev={FULL_SHA}#{FULL_SHA}"
            )
        )

    def test_symbolic_and_short_revisions_rejected(self) -> None:
        for bad in (
            "git+https://github.com/org/repo?rev=main",
            "git+https://github.com/org/repo?rev=v1.2.3",
            "git+https://github.com/org/repo?rev=deadbeef",
            f"git+https://github.com/org/repo?branch=main#{FULL_SHA}",
            f"git+https://github.com/org/repo?rev={FULL_SHA}#{OTHER_SHA}",
            f"git+https://github.com/org/repo?rev={FULL_SHA}#main",
        ):
            with self.subTest(bad=bad):
                self.assertFalse(is_pinned_git_source(bad))

    def test_unrelated_query_text_rejected(self) -> None:
        for bad in (
            f"git+https://github.com/org/repo?note=rev={FULL_SHA}",
            "git+https://github.com/org/repo?foo=bar&baz=rev=1234",
            f"git+https://github.com/org/repo#{FULL_SHA}?rev={FULL_SHA}",
        ):
            with self.subTest(bad=bad):
                self.assertFalse(is_pinned_git_source(bad))

    def test_lockfile_crates_io_and_workspace_packages(self) -> None:
        lockfile = f"""
version = 3

[[package]]
name = "scoregate-score"
version = "0.1.0"

[[package]]
name = "serde"
version = "1.0.0"
source = "registry+https://github.com/rust-lang/crates.io-index"

[[package]]
name = "pinned-git"
version = "0.1.0"
source = "git+https://github.com/org/repo?rev={FULL_SHA}#{FULL_SHA}"
"""
        self.assertEqual(find_source_violations(lockfile), [])

    def test_lockfile_rejects_unpinned_or_unknown_registry(self) -> None:
        lockfile = """
version = 3

[[package]]
name = "bad-git"
version = "0.1.0"
source = "git+https://github.com/org/repo?note=rev=1234"

[[package]]
name = "bad-reg"
version = "0.1.0"
source = "registry+https://evil.example.com/index"
"""
        violations = find_source_violations(lockfile)
        self.assertEqual(len(violations), 2)
        self.assertIn("bad-git", violations[0])
        self.assertIn("bad-reg", violations[1])


if __name__ == "__main__":
    unittest.main()
