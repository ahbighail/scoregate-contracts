#!/usr/bin/env bash
# Fails when a Criterion benchmark and its Cargo.toml entry disagree.
#
# A file in contracts/scoregate-score/benches/ that calls `criterion_main!` must have a
# `[[bench]]` entry with `harness = false`. Without it Cargo discovers the file on its own and
# runs it with the default test harness, which reports an empty libtest suite instead of the
# Criterion groups. The reverse is checked too: every entry needs its source file.
set -euo pipefail

CRATE_DIR="${CRATE_DIR:-contracts/scoregate-score}"
MANIFEST="${CRATE_DIR}/Cargo.toml"
PYTHON="${PYTHON:-python3}"
STATUS=0

# Names of the Criterion benchmarks, from executable `criterion_main!` invocations in the sources.
mapfile -t SOURCES < <(
  "${PYTHON}" - "${CRATE_DIR}/benches" <<'PY'
import pathlib
import re
import sys

def strip_comments_and_strings(src: str) -> str:
    out = []
    i = 0
    n = len(src)
    while i < n:
        ch = src[i]
        # Line comment
        if ch == "/" and i + 1 < n and src[i + 1] == "/":
            i += 2
            while i < n and src[i] != "\n":
                i += 1
            continue
        # Block comment (supports Rust nested block comments)
        if ch == "/" and i + 1 < n and src[i + 1] == "*":
            depth = 1
            i += 2
            while i < n and depth > 0:
                if src[i] == "/" and i + 1 < n and src[i + 1] == "*":
                    depth += 1
                    i += 2
                elif src[i] == "*" and i + 1 < n and src[i + 1] == "/":
                    depth -= 1
                    i += 2
                else:
                    i += 1
            out.append(" ")
            continue
        # Raw string literal: r"..." or r#"..."# (and br"..." / br#"..."#)
        if ch == "r" or (ch == "b" and i + 1 < n and src[i + 1] == "r"):
            j = i + (2 if ch == "b" else 1)
            hashes = 0
            while j < n and src[j] == "#":
                hashes += 1
                j += 1
            if j < n and src[j] == '"':
                j += 1
                closing = '"' + ("#" * hashes)
                end = src.find(closing, j)
                if end == -1:
                    break
                i = end + len(closing)
                out.append(" ")
                continue
        # Normal / byte string literal
        if ch == '"' or (ch == "b" and i + 1 < n and src[i + 1] == '"'):
            i += 2 if ch == "b" else 1
            while i < n:
                if src[i] == "\\":
                    i += 2
                elif src[i] == '"':
                    i += 1
                    break
                else:
                    i += 1
            out.append(" ")
            continue
        out.append(ch)
        i += 1
    return "".join(out)

benches_dir = pathlib.Path(sys.argv[1])
pattern = re.compile(r"\bcriterion_main!\s*[(\[{]")
for path in sorted(benches_dir.glob("*.rs")):
    stripped = strip_comments_and_strings(path.read_text(encoding="utf-8"))
    if pattern.search(stripped):
        print(path.stem)
PY
)

# Names of the [[bench]] entries that disable the default harness.
mapfile -t DECLARED < <(
  "${PYTHON}" - "${MANIFEST}" <<'PY'
import sys
import tomllib

with open(sys.argv[1], "rb") as f:
    data = tomllib.load(f)

names = [
    entry["name"]
    for entry in data.get("bench", [])
    if isinstance(entry, dict) and entry.get("harness") is False and isinstance(entry.get("name"), str)
]
for name in sorted(names):
    print(name)
PY
)

for name in "${SOURCES[@]}"; do
  if ! printf '%s\n' "${DECLARED[@]}" | grep -Fxq "${name}"; then
    echo "benches/${name}.rs uses criterion_main! but has no [[bench]] entry with harness = false in ${MANIFEST}" >&2
    STATUS=1
  fi
done

for name in "${DECLARED[@]}"; do
  if [[ ! -f "${CRATE_DIR}/benches/${name}.rs" ]]; then
    echo "[[bench]] ${name} in ${MANIFEST} has no benches/${name}.rs" >&2
    STATUS=1
  fi
done

if [[ "${STATUS}" -eq 0 ]]; then
  echo "All ${#SOURCES[@]} Criterion benchmarks are declared with harness = false."
fi
exit "${STATUS}"
