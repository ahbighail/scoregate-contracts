#!/usr/bin/env python3
"""Verify that every package in Cargo.lock originates from an approved,
immutable source.

Each `[[package]]` entry in Cargo.lock must either:
  1. Omit `source` (workspace path member),
  2. Use the crates.io registry (`registry+https://github.com/rust-lang/crates.io-index`), or
  3. Use a `git+` URL whose query string explicitly pins `rev=<full-commit-sha>`
     (40-char SHA-1 or 64-char SHA-256 hex digest), and if a `#fragment` is
     present, it must match that same immutable commit digest.

Usage:
    python3 tools/check_cargo_lock_sources.py [Cargo.lock]
"""

from __future__ import annotations

import re
import sys
import tomllib
from pathlib import Path
from urllib.parse import parse_qs, urlparse

ALLOWED_REGISTRY = "registry+https://github.com/rust-lang/crates.io-index"
ALLOWED_GIT_SCHEMES = {"https", "http", "ssh", "git"}
FULL_COMMIT_RE = re.compile(r"^(?:[0-9a-fA-F]{40}|[0-9a-fA-F]{64})$")


def is_pinned_git_source(source: str) -> bool:
    """Return True iff `source` is a `git+` URL with an immutable `rev` pin."""
    if not source.startswith("git+"):
        return False

    parsed = urlparse(source[4:])
    if parsed.scheme not in ALLOWED_GIT_SCHEMES or not parsed.netloc:
        return False

    query = parse_qs(parsed.query, strict_parsing=False)
    revs = query.get("rev")
    if not revs or len(revs) != 1:
        return False

    rev = revs[0]
    if not FULL_COMMIT_RE.fullmatch(rev):
        return False

    if parsed.fragment:
        if not FULL_COMMIT_RE.fullmatch(parsed.fragment):
            return False
        if parsed.fragment.lower() != rev.lower():
            return False

    return True


def find_source_violations(lockfile_toml: str) -> list[str]:
    """Parse Cargo.lock TOML and return human-readable source violations."""
    data = tomllib.loads(lockfile_toml)
    violations: list[str] = []

    for pkg in data.get("package", []):
        if not isinstance(pkg, dict):
            continue
        name = pkg.get("name", "<unknown>")
        source = pkg.get("source")
        if source is None:
            continue
        if not isinstance(source, str):
            violations.append(f"  {name}: non-string source {source!r}")
            continue
        if source == ALLOWED_REGISTRY:
            continue
        if is_pinned_git_source(source):
            continue
        violations.append(f"  {name}: {source}")

    return violations


def main(argv: list[str] | None = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    lock_path = Path(args[0]) if args else Path("Cargo.lock")
    content = lock_path.read_text(encoding="utf-8")
    violations = find_source_violations(content)

    if violations:
        print("ERROR: Cargo.lock contains unexpected or unpinned registry sources:")
        for violation in violations:
            print(violation)
        print("")
        print("Only crates.io and git sources with an immutable full-hash rev are permitted.")
        return 1

    print("OK: all Cargo.lock registry sources verified.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
