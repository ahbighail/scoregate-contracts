#!/usr/bin/env python3
"""Static workflow check ensuring release workflow actions are pinned to
immutable 40-character commit SHAs.

Usage:
    python3 tools/check_release_action_pins.py [.github/workflows/release.yml]
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

USES_LINE_RE = re.compile(r"^\s*(?:-\s*)?uses:\s*(.+?)\s*$")
COMMIT_SHA_RE = re.compile(r"^[0-9a-fA-F]{40}$")


def _strip_yaml_comment_and_quotes(raw: str) -> str:
    """Extract the scalar `uses:` value before any inline `#` comment."""
    in_single = False
    in_double = False
    chars: list[str] = []
    for ch in raw:
        if ch == "'" and not in_double:
            in_single = not in_single
        elif ch == '"' and not in_single:
            in_double = not in_double
        elif ch == "#" and not in_single and not in_double:
            break
        chars.append(ch)
    return "".join(chars).strip().strip("'\"")


def extract_uses_references(workflow_yaml: str) -> list[tuple[int, str]]:
    """Return `(line_number, action_ref)` pairs for every `uses:` declaration."""
    refs: list[tuple[int, str]] = []
    for lineno, line in enumerate(workflow_yaml.splitlines(), start=1):
        match = USES_LINE_RE.match(line)
        if not match:
            continue
        ref = _strip_yaml_comment_and_quotes(match.group(1))
        if ref:
            refs.append((lineno, ref))
    return refs


def find_movable_action_refs(workflow_yaml: str) -> list[str]:
    """Return human-readable errors for any `uses:` not pinned to a 40-hex SHA."""
    violations: list[str] = []
    refs = extract_uses_references(workflow_yaml)
    if not refs:
        violations.append("no `uses:` declarations found in workflow")
        return violations

    for lineno, ref in refs:
        if ref.startswith("./"):
            continue
        if "@" not in ref:
            violations.append(f"line {lineno}: `{ref}` is missing an `@<commit-sha>` pin")
            continue
        _, rev = ref.rsplit("@", 1)
        if not COMMIT_SHA_RE.fullmatch(rev):
            violations.append(
                f"line {lineno}: `{ref}` uses movable or non-immutable ref `{rev}` "
                "(expected 40-char commit SHA)"
            )
    return violations


def main(argv: list[str] | None = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    workflow_path = Path(args[0]) if args else Path(".github/workflows/release.yml")
    content = workflow_path.read_text(encoding="utf-8")
    violations = find_movable_action_refs(content)

    if violations:
        print(f"ERROR: {workflow_path} contains unpinned or movable action references:")
        for v in violations:
            print(f"  {v}")
        return 1

    print(f"OK: all action references in {workflow_path} are pinned to immutable commit SHAs.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
