#!/usr/bin/env bash
# Test for tools/check_refinement_mapping.py (issue #928).
#
# Verifies that:
#   1. The checker passes on the real (corrected) spec/refinement-mapping.md.
#   2. The checker FAILS loudly, naming the symbol, when the mapping references
#      a function that does not exist in the contract sources (the exact drift
#      class the issue describes: `finalize_consensus` never existed).
#   3. The checker FAILS when a storage-key enum variant drifts too.
set -euo pipefail

ROOT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)"
CHECKER="$ROOT_DIR/tools/check_refinement_mapping.py"
MAPPING="$ROOT_DIR/spec/refinement-mapping.md"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "==> 1/6: checker passes on the real mapping"
python3 "$CHECKER" --mapping "$MAPPING" --quiet
echo "    OK"

echo "==> 2/6: checker flags a nonexistent function reference"
sed 's/submit_consensus_score/nonexistent_function_928/g' \
    "$MAPPING" > "$TMP_DIR/bad-fn.md"
if python3 "$CHECKER" --mapping "$TMP_DIR/bad-fn.md" > "$TMP_DIR/out1.txt" 2>&1; then
    echo "FAIL: expected the checker to reject a nonexistent function reference" >&2
    exit 1
fi
grep -q "nonexistent_function_928" "$TMP_DIR/out1.txt" || {
    echo "FAIL: error output did not name the missing symbol" >&2
    cat "$TMP_DIR/out1.txt" >&2
    exit 1
}
echo "    OK (exit 1, names 'nonexistent_function_928')"

echo "==> 3/6: checker flags a nonexistent storage-key enum variant"
sed 's/BurstCapacity/NonexistentVariant928/g' \
    "$MAPPING" > "$TMP_DIR/bad-key.md"
if python3 "$CHECKER" --mapping "$TMP_DIR/bad-key.md" > "$TMP_DIR/out2.txt" 2>&1; then
    echo "FAIL: expected the checker to reject a nonexistent storage-key variant" >&2
    exit 1
fi
grep -q "NonexistentVariant928" "$TMP_DIR/out2.txt" || {
    echo "FAIL: error output did not name the missing storage-key variant" >&2
    cat "$TMP_DIR/out2.txt" >&2
    exit 1
}
echo "    OK (exit 1, names 'NonexistentVariant928')"

echo "==> 4/6: checker reports exact line numbers inside a fenced block"
cat <<'EOF' > "$TMP_DIR/multiline-fence.md"
# Example

```rust
submit_score();
first_missing_call_600();
second_missing_call_600();
```
EOF
if python3 "$CHECKER" --mapping "$TMP_DIR/multiline-fence.md" > "$TMP_DIR/out3.txt" 2>&1; then
    echo "FAIL: expected the checker to reject unknown calls in a fenced block" >&2
    exit 1
fi
grep -q "line 5: 'first_missing_call_600'" "$TMP_DIR/out3.txt" || {
    echo "FAIL: expected first_missing_call_600 at line 5" >&2
    cat "$TMP_DIR/out3.txt" >&2
    exit 1
}
grep -q "line 6: 'second_missing_call_600'" "$TMP_DIR/out3.txt" || {
    echo "FAIL: expected second_missing_call_600 at line 6" >&2
    cat "$TMP_DIR/out3.txt" >&2
    exit 1
}
echo "    OK (lines 5 and 6 reported)"

echo "==> 5/6: checker detects unterminated code fences"
cat <<'EOF' > "$TMP_DIR/unclosed-fence.md"
Valid `submit_score()` reference.

```rust
submit_score();
EOF
if python3 "$CHECKER" --mapping "$TMP_DIR/unclosed-fence.md" > "$TMP_DIR/out4.txt" 2>&1; then
    echo "FAIL: expected the checker to reject an unterminated code fence" >&2
    exit 1
fi
grep -qi "unterminated.*fence.*line 3" "$TMP_DIR/out4.txt" || {
    echo "FAIL: error output did not report unterminated fence at line 3" >&2
    cat "$TMP_DIR/out4.txt" >&2
    exit 1
}
echo "    OK (exit 1, reports unterminated fence at line 3)"

echo "==> 6/6: --selftest honors --mapping and fails on invalid alternate mapping"
cat <<'EOF' > "$TMP_DIR/invalid-selftest.md"
Invalid `definitely_missing_selftest_602()` reference.
EOF
if python3 "$CHECKER" --mapping "$TMP_DIR/invalid-selftest.md" --selftest > "$TMP_DIR/out5.txt" 2>&1; then
    echo "FAIL: expected --selftest with invalid --mapping to fail" >&2
    exit 1
fi
grep -q "definitely_missing_selftest_602" "$TMP_DIR/out5.txt" || {
    echo "FAIL: --selftest output did not report the invalid alternate mapping symbol" >&2
    cat "$TMP_DIR/out5.txt" >&2
    exit 1
}
echo "    OK (exit 1, honored --mapping)"

echo ""
echo "Refinement-mapping consistency check test passed."
