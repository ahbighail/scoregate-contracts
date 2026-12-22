#!/usr/bin/env bash
# Hermetic regression tests for scripts/check-replay-test-list.sh.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT_DIR/scripts/check-replay-test-list.sh"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

STUB_BIN="$TMP_DIR/bin"
mkdir -p "$STUB_BIN"

cat >"$STUB_BIN/cargo" <<'EOF'
#!/usr/bin/env bash
case "${MODE:-exact}" in
  exact)
    cat <<'OUT'
determinism::tests::test_identical_results_are_deterministic: test
determinism::tests::test_state_divergence_detected: test
wasm_analysis::tests::test_size_regression_detection: test
wasm_analysis::tests::test_static_memory_offset: test
wasm_analysis::tests::test_size_decrease_is_not_a_regression: test
5 tests, 0 benchmarks
OUT
    ;;
  archived)
    cat <<'OUT'
archived::determinism::tests::test_identical_results_are_deterministic: test
archived::determinism::tests::test_state_divergence_detected: test
archived::wasm_analysis::tests::test_size_regression_detection: test
archived::wasm_analysis::tests::test_static_memory_offset: test
archived::wasm_analysis::tests::test_size_decrease_is_not_a_regression: test
5 tests, 0 benchmarks
OUT
    ;;
esac
EOF
chmod +x "$STUB_BIN/cargo"

# Exact listing must pass
PATH="$STUB_BIN:$PATH" MODE=exact bash "$SCRIPT" >/dev/null

# Archived-module prefix must fail
if PATH="$STUB_BIN:$PATH" MODE=archived bash "$SCRIPT" >/dev/null 2>&1; then
  echo "FAIL: expected archived:: listing to fail inventory check" >&2
  exit 1
fi

echo "PASS: test_check_replay_test_list.sh"
