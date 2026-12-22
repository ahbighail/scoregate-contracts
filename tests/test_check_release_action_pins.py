#!/usr/bin/env python3
"""Unit tests for tools/check_release_action_pins.py."""

import unittest
from pathlib import Path

from tools.check_release_action_pins import (
    extract_uses_references,
    find_movable_action_refs,
)

RELEASE_WORKFLOW = Path(".github/workflows/release.yml")
SHA_A = "11bd71901bbe5b1630ceea73d27597364c9af683"
SHA_B = "6c977a6ca4077a0ceb28ffbe03f59d46e9ac8772"


class TestCheckReleaseActionPins(unittest.TestCase):
    def test_release_workflow_has_only_immutable_pins(self) -> None:
        content = RELEASE_WORKFLOW.read_text(encoding="utf-8")
        self.assertEqual(find_movable_action_refs(content), [])

    def test_flags_movable_action_references(self) -> None:
        fixture = """
jobs:
  build-and-sign:
    steps:
      - uses: actions/checkout@v4
      - uses: dtolnay/rust-toolchain@master
      - name: Upload
        uses: actions/upload-artifact@v4.6.1
  publish-release:
    steps:
      - uses: actions/checkout@11bd71901bbe5b1630ceea73d27597364c9af683  # v4.2.2
"""
        violations = find_movable_action_refs(fixture)
        self.assertEqual(len(violations), 3)
        self.assertIn("actions/checkout@v4", violations[0])
        self.assertIn("dtolnay/rust-toolchain@master", violations[1])
        self.assertIn("actions/upload-artifact@v4.6.1", violations[2])

    def test_fixture_update_changes_reviewed_commit_explicitly(self) -> None:
        fixture_v1 = f"""
jobs:
  build-and-sign:
    steps:
      - uses: actions/checkout@{SHA_A}  # v4.2.2
"""
        fixture_v2 = f"""
jobs:
  build-and-sign:
    steps:
      - uses: actions/checkout@{SHA_B}  # v4.2.3
"""
        self.assertEqual(find_movable_action_refs(fixture_v1), [])
        self.assertEqual(find_movable_action_refs(fixture_v2), [])
        refs_v1 = extract_uses_references(fixture_v1)
        refs_v2 = extract_uses_references(fixture_v2)
        self.assertEqual(refs_v1, [(5, f"actions/checkout@{SHA_A}")])
        self.assertEqual(refs_v2, [(5, f"actions/checkout@{SHA_B}")])
        self.assertNotEqual(refs_v1[0][1], refs_v2[0][1])


if __name__ == "__main__":
    unittest.main()
