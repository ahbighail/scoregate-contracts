#!/usr/bin/env bash
# Fails when a Criterion benchmark and its Cargo.toml entry disagree.
#
# A file in contracts/scoregate-score/benches/ that calls `criterion_main!` must have a
# `[[bench]]` entry with `harness = false`. Without it Cargo discovers the file on its own and
# runs it with the default test harness, which reports an empty libtest suite instead of the
# Criterion groups. The reverse is checked too: every entry needs its source file.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CRATE_DIR="${REPO_ROOT}/contracts/scoregate-score"
MANIFEST="${CRATE_DIR}/Cargo.toml"
PYTHON="${PYTHON:-python3}"
STATUS=0

# Names of the Criterion benchmarks, from the sources.
if ! SOURCES_RAW="$(grep -l 'criterion_main!' "${CRATE_DIR}"/benches/*.rs | xargs -n1 basename | sed 's/\.rs$//' | sort)"; then
  echo "failed to discover Criterion benchmark sources under ${CRATE_DIR}/benches" >&2
  exit 1
fi
mapfile -t SOURCES <<< "${SOURCES_RAW}"

# Names of the [[bench]] entries that disable the default harness.
if ! DECLARED_RAW="$(
  awk '
    function emit() {
      if (name != "" && harness == "false") {
        resolved = (path != "" ? path : "benches/" name ".rs")
        sub(/^\.\//, "", resolved)
        print name "\t" resolved
      }
    }
    /^\[\[bench\]\]/ { emit(); name = ""; harness = ""; path = ""; in_bench = 1; next }
    /^\[/            { emit(); name = ""; harness = ""; path = ""; in_bench = 0 }
    in_bench && /^name[[:space:]]*=/    { sub(/^name[[:space:]]*=[[:space:]]*"/, ""); sub(/".*/, ""); name = $0 }
    in_bench && /^path[[:space:]]*=/    { sub(/^path[[:space:]]*=[[:space:]]*"/, ""); sub(/".*/, ""); path = $0 }
    in_bench && /^harness[[:space:]]*=/ { sub(/^harness[[:space:]]*=[[:space:]]*/, ""); sub(/[[:space:]#].*/, ""); harness = $0 }
    END { emit() }
  ' "${MANIFEST}" | tr -d '\r' | sort
)"; then
  echo "failed to discover [[bench]] entries from ${MANIFEST}" >&2
  exit 1
fi
mapfile -t DECLARED <<< "${DECLARED_RAW}"

if [[ "${#SOURCES[@]}" -eq 0 || -z "${SOURCES[0]}" ]]; then
  echo "discovered zero Criterion benchmark sources under ${CRATE_DIR}/benches; refusing to report success" >&2
  exit 1
fi

if [[ "${#DECLARED[@]}" -eq 0 || -z "${DECLARED[0]}" ]]; then
  echo "discovered zero [[bench]] entries with harness = false in ${MANIFEST}; refusing to report success" >&2
  exit 1
fi

DECLARED_PATHS=()
for entry in ${DECLARED[@]+"${DECLARED[@]}"}; do
  DECLARED_PATHS+=("${entry#*$'\t'}")
done

for src in ${SOURCES[@]+"${SOURCES[@]}"}; do
  if [[ ${#DECLARED_PATHS[@]} -eq 0 ]] || ! printf '%s\n' "${DECLARED_PATHS[@]}" | grep -Fxq "${src}"; then
    echo "${src} uses criterion_main! but has no [[bench]] entry with harness = false in ${MANIFEST}" >&2
    STATUS=1
  fi
done

for entry in ${DECLARED[@]+"${DECLARED[@]}"}; do
  name="${entry%%$'\t'*}"
  path="${entry#*$'\t'}"
  if [[ ! -f "${CRATE_DIR}/${path}" ]]; then
    echo "[[bench]] ${name} in ${MANIFEST} has no ${path}" >&2
    STATUS=1
  fi
done

if [[ "${STATUS}" -eq 0 ]]; then
  echo "All ${#SOURCES[@]} Criterion benchmarks are declared with harness = false."
fi
exit "${STATUS}"
