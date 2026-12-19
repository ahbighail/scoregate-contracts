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
STATUS=0

# Paths (relative to CRATE_DIR) of the Criterion benchmarks, from the sources.
mapfile -t SOURCES < <(
  find "${CRATE_DIR}/benches" -maxdepth 1 -name '*.rs' -type f -exec grep -l 'criterion_main!' {} + 2>/dev/null \
    | sed "s|^${CRATE_DIR}/||" \
    | sort
)

# Declared [[bench]] entries that disable the default harness, formatted as "name<TAB>path".
mapfile -t DECLARED < <(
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
)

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
