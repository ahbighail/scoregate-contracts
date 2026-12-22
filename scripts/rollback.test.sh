#!/usr/bin/env bash
# Deterministic tests for rollback.sh's admin threshold check.
#
# Stubs the `soroban` CLI on PATH so these run without a live network, a deployed contract, or the
# soroban toolchain installed. The stub answers get_admin_threshold and get_admin_set from the
# THRESHOLD and ADMIN_SET variables, and records every call it receives.
#
# Usage: ./scripts/rollback.test.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROLLBACK="$SCRIPT_DIR/rollback.sh"
STUB_DIR=$(mktemp -d)
CALL_LOG=$(mktemp)
WASM_DIR=$(mktemp -d)
WASM="$WASM_DIR/previous.wasm"
trap 'rm -rf "$STUB_DIR" "$CALL_LOG" "$WASM_DIR"' EXIT
printf 'wasm' > "$WASM"

# 56 character StrKey addresses, one per admin identity.
ADMIN1="G$(printf 'A%.0s' $(seq 55))"
ADMIN2="G$(printf 'B%.0s' $(seq 55))"
ADMIN3="G$(printf 'C%.0s' $(seq 55))"

cat > "$STUB_DIR/soroban" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CALL_LOG"

if [ "${1:-}" = "keys" ] && [ "${2:-}" = "address" ]; then
  case "${3:-}" in
    admin1) echo "$ADMIN1" ;;
    admin2) echo "$ADMIN2" ;;
    admin3) echo "$ADMIN3" ;;
    *) echo "unknown identity ${3:-}" >&2; exit 1 ;;
  esac
  exit 0
fi

if [ "${1:-}" = "contract" ] && [ "${2:-}" = "install" ]; then
  echo "installed-wasm-hash"
  exit 0
fi

fn=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "--" ]; then
    fn="$arg"
    break
  fi
  prev="$arg"
done

case "$fn" in
  get_admin_threshold) echo "$THRESHOLD" ;;
  get_admin_set) echo "$ADMIN_SET" ;;
  propose_upgrade) echo "proposal-ok" ;;
  execute_upgrade) echo "execute-ok" ;;
  get_version) echo "4" ;;
  get_admin) echo "$ADMIN1" ;;
  *) echo "ok" ;;
esac
STUB
chmod +x "$STUB_DIR/soroban"

export STUB_DIR CALL_LOG ADMIN1 ADMIN2 ADMIN3
export PATH="$STUB_DIR:$PATH"

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok - $*"; }

# ── Single-admin contract: the one-element array is unchanged ──
: > "$CALL_LOG"
THRESHOLD=1 ADMIN_SET="[\"$ADMIN1\"]" \
  "$ROLLBACK" testnet admin1 CDUMMY "$WASM" --dry-run > /tmp/rollback-single.out 2>&1 \
  || fail "a single-admin dry run should succeed"
grep -qF -- "--admin-signers '[\"$ADMIN1\"]'" /tmp/rollback-single.out \
  || fail "the single-admin dry run should submit a one-element array: $(cat /tmp/rollback-single.out)"
pass "a one-of-one contract submits the same single-element admin array"

# ── Two-of-three contract, one signer: refused before anything is submitted ──
: > "$CALL_LOG"
set +e
THRESHOLD=2 ADMIN_SET="[\"$ADMIN1\",\"$ADMIN2\",\"$ADMIN3\"]" \
  "$ROLLBACK" testnet admin1 CDUMMY "$WASM" > /tmp/rollback-short.out 2>&1
status=$?
set -e
[ "$status" -ne 0 ] || fail "a two-of-three rollback with one signer must be refused"
grep -q "2 of 3 admin signatures" /tmp/rollback-short.out \
  || fail "the refusal should name the configured threshold: $(cat /tmp/rollback-short.out)"
grep -q "missing: $ADMIN2" /tmp/rollback-short.out \
  || fail "the refusal should name a configured admin that did not sign"
grep -q "contract install" "$CALL_LOG" \
  && fail "nothing should be installed when the threshold is not met"
pass "a two-of-three contract refuses a one-signer rollback before installing anything"

# ── Two-of-three contract, two signers: both go into the call ──
: > "$CALL_LOG"
THRESHOLD=2 ADMIN_SET="[\"$ADMIN1\",\"$ADMIN2\",\"$ADMIN3\"]" \
  "$ROLLBACK" testnet admin1 CDUMMY "$WASM" --signer admin2 --dry-run > /tmp/rollback-two.out 2>&1 \
  || fail "a two-of-three dry run with two signers should succeed"
grep -qF -- "--admin-signers '[\"$ADMIN1\",\"$ADMIN2\"]'" /tmp/rollback-two.out \
  || fail "both signers should be submitted: $(cat /tmp/rollback-two.out)"
pass "a two-of-three contract submits both co-signers"

# ── A signer outside the configured set is refused ──
: > "$CALL_LOG"
set +e
THRESHOLD=2 ADMIN_SET="[\"$ADMIN1\",\"$ADMIN2\"]" \
  "$ROLLBACK" testnet admin1 CDUMMY "$WASM" --signer admin3 > /tmp/rollback-outsider.out 2>&1
status=$?
set -e
[ "$status" -ne 0 ] || fail "a signer outside the admin set must be refused"
grep -q "not in the contract's admin set" /tmp/rollback-outsider.out \
  || fail "the refusal should say the address is not a configured admin"
pass "a signer outside the admin set is refused"

echo "all rollback tests passed"
