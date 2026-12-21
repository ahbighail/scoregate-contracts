#!/usr/bin/env bash
# check_error_discriminants.sh
#
# Enforces append-only stability for error discriminants across pull requests.
# For every contract error enum in the workspace, verifies that no variant is
# removed, renumbered, or renamed between two git refs.
#
# Usage: check_error_discriminants.sh [base_ref] [head_ref]
#   base_ref defaults to origin/main
#   head_ref defaults to HEAD

set -euo pipefail

BASE_REF="${1:-origin/main}"
HEAD_REF="${2:-HEAD}"

for ref in "$BASE_REF" "$HEAD_REF"; do
  if ! git rev-parse --verify "${ref}^{commit}" >/dev/null 2>&1; then
    echo "ERROR: invalid git ref: ${ref}" >&2
    exit 1
  fi
done

# All workspace files that define #[contracterror] enums with numeric
# discriminants. Add new contract error files here as they are introduced.
ERRORS_PATHS=(
  "contracts/scoregate-score/src/errors.rs"
  "contracts/scoregate-aggregator/src/lib.rs"
  "contracts/mock-amm/src/lib.rs"
  "contracts/mock-lending/src/lib.rs"
)

# Extract "EnumName::VariantName=discriminant" triples from a file's contents
# on stdin, scoped to enums actually annotated `#[contracterror]`. A naive
# whole-file grep for `identifier = decimal` also matches explicit
# discriminants on unrelated enums in the same file (e.g. a #[contracttype]
# status/config enum) and, worse, can mask a real removed/renumbered error
# variant if some other enum happens to reuse the same name=value pair. By
# tracking which `pub enum <Name> {` block followed a `#[contracterror]`
# attribute and prefixing each extracted pair with that enum's name, the
# comparison is scoped to each error enum's own identity.
extract_discriminants() {
  awk '
    /^[[:space:]]*#\[contracterror\][[:space:]]*$/ { pending = 1; next }
    pending && /^[[:space:]]*pub enum[[:space:]]+[A-Za-z_][A-Za-z0-9_]*[[:space:]]*\{/ {
      line = $0
      sub(/^[[:space:]]*pub enum[[:space:]]+/, "", line)
      sub(/[[:space:]]*\{.*$/, "", line)
      enum_name = line
      in_enum = 1
      pending = 0
      depth = 1
      next
    }
    pending {
      # Allow derive/repr attributes and doc comments between the
      # #[contracterror] marker and the enum declaration; anything else
      # means this was not actually followed by an enum, so give up.
      if ($0 ~ /^[[:space:]]*#\[/ || $0 ~ /^[[:space:]]*\/\// || $0 ~ /^[[:space:]]*$/) { next }
      pending = 0
      next
    }
    in_enum {
      opens = gsub(/\{/, "{")
      closes = gsub(/\}/, "}")
      depth += opens - closes
      if (depth <= 0) { in_enum = 0; next }
      if (match($0, /^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*[[:space:]]*=[[:space:]]*[0-9]+/)) {
        m = substr($0, RSTART, RLENGTH)
        gsub(/^[[:space:]]*/, "", m)
        gsub(/[[:space:]]*=[[:space:]]*/, "=", m)
        print enum_name "::" m
      }
      next
    }
  ' | sort
}

status=0

for path in "${ERRORS_PATHS[@]}"; do
  if ! git cat-file -e "${BASE_REF}:${path}" 2>/dev/null; then
    # File did not exist at base ref; nothing to compare against.
    continue
  fi

  if ! git cat-file -e "${HEAD_REF}:${path}" 2>/dev/null; then
    echo "ERROR: ${path} was removed between ${BASE_REF} and ${HEAD_REF}" >&2
    status=1
    continue
  fi

  base_discriminants="$(git show "${BASE_REF}:${path}" | extract_discriminants)"
  head_discriminants="$(git show "${HEAD_REF}:${path}" | extract_discriminants)"

  if [ "${base_discriminants}" = "${head_discriminants}" ]; then
    continue
  fi

  # Report removed or renumbered variants (present at base, missing/changed at head).
  while IFS= read -r line; do
    [ -z "${line}" ] && continue
    if ! grep -qxF "${line}" <<< "${head_discriminants}"; then
      echo "ERROR: ${path}: discriminant '${line}' was removed or renumbered" >&2
      status=1
    fi
  done <<< "${base_discriminants}"

done

if [ "${status}" -ne 0 ]; then
  echo "Error discriminant stability check failed." >&2
  exit 1
fi

echo "Error discriminant stability check passed."
