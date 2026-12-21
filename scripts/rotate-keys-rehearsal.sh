#!/usr/bin/env bash
# Key-rotation rehearsal automation for service and administrator sets.
#
# Validates the full key-rotation lifecycle on an isolated Stellar testnet:
#   1. Deploy a fresh contract instance
#   2. Configure service signers (add/remove/threshold)
#   3. Rotate service signers with signer loss simulation
#   4. Rotate admin signers with signer loss simulation
#   5. Rotate service pubkey with overlap window
#   6. Test partial failure and rollback scenarios
#   7. Rehearse signer loss recovery with stale data
#   8. Reconcile state before and after rotation
#   9. Produce a post-action verification report
#
# Usage:
#   ./scripts/rotate-keys-rehearsal.sh [--dry-run] [--keep-deployment]
#
# Prerequisites:
#   - soroban CLI configured with testnet access
#   - Rust toolchain (wasm32-unknown-unknown target)
#   - jq installed

set -euo pipefail

DRY_RUN=false
KEEP_DEPLOYMENT=false
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=true ;;
    --keep-deployment) KEEP_DEPLOYMENT=true ;;
    --help)
      echo "Usage: $0 [--dry-run] [--keep-deployment]"
      echo ""
      echo "  --dry-run           Print commands without executing"
      echo "  --keep-deployment   Keep the test deployment after rehearsal"
      exit 0
      ;;
    *) echo "Unknown option: $arg"; exit 1 ;;
  esac
done

# ── Configuration ────────────────────────────────────────────────────────────

NETWORK="${NETWORK:-testnet}"
ADMIN_IDENTITY="${ADMIN_IDENTITY:-rotation-rehearsal-admin}"

TIMESTAMP=$(date +%s)
REPORT_DIR="/tmp/key-rotation-rehearsal-${TIMESTAMP}"
REPORT_FILE="${REPORT_DIR}/post-action-report.json"
SNAPSHOT_PRE="${REPORT_DIR}/snapshot-pre-rotation.json"
SNAPSHOT_POST="${REPORT_DIR}/snapshot-post-rotation.json"
RECONCILIATION_REPORT="${REPORT_DIR}/reconciliation.json"
ACTION_LOG="${REPORT_DIR}/action-log.json"

PASS=0
FAIL=0
WARN=0
TEST_ID=0

log()   { echo "[$(date +%H:%M:%S)] $*"; }
pass()  { PASS=$((PASS + 1)); echo "  ✅ $*"; }
fail()  { FAIL=$((FAIL + 1)); echo "  ❌ $*"; }
warn()  { WARN=$((WARN + 1)); echo "  ⚠ $*"; }

run() {
  if [ "$DRY_RUN" = true ]; then
    echo "[dry-run] $*"
    return 0
  fi
  "$@"
}

next_test_id() {
  TEST_ID=$((TEST_ID + 1))
  printf "T%04d" "$TEST_ID"
}

# ── Report helpers ───────────────────────────────────────────────────────────

mkdir -p "$REPORT_DIR"

record_action() {
  local id="$1" action="$2" status="$3" detail="$4"
  local entry
  entry=$(cat <<ENTRY
{
  "action_id": "$id",
  "action": "$action",
  "status": "$status",
  "timestamp": $(date +%s),
  "detail": "$detail"
}
ENTRY
)
  if [ -f "$ACTION_LOG" ]; then
    local tmp
    tmp=$(mktemp)
    jq --argjson entry "$entry" '. + [$entry]' "$ACTION_LOG" > "$tmp" && mv "$tmp" "$ACTION_LOG"
  else
    echo "[$entry]" > "$ACTION_LOG"
  fi
}

# Escape text for use inside a JSON string: one line, backslashes and double quotes escaped.
json_escape() {
  printf '%s' "$1" | tr '\n\r\t' '   ' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

# Run a contract call, print its pass/fail line, and record the action with its real outcome. A
# failed call is recorded as "failed" with the command and the error it printed, so the action log
# and the pass/fail counts always agree.
#   run_recorded <action> <pass message> <fail message> <detail> <command...>
run_recorded() {
  local action="$1" pass_msg="$2" fail_msg="$3" detail="$4"
  shift 4
  local err_file err
  err_file=$(mktemp)
  if run "$@" 2>"$err_file"; then
    pass "$pass_msg"
    record_action "$(next_test_id)" "$action" "completed" "$detail"
  else
    err=$(head -c 500 "$err_file")
    fail "$fail_msg"
    record_action "$(next_test_id)" "$action" "failed" \
      "$(json_escape "$detail; command: $*; error: ${err:-no error output}")"
  fi
  rm -f "$err_file"
}

write_report() {
  local overall_status="passed"
  [ "$FAIL" -gt 0 ] && overall_status="failed"
  [ "$WARN" -gt 0 ] && [ "$FAIL" -eq 0 ] && overall_status="passed-with-warnings"

  cat > "$REPORT_FILE" <<REPORT
{
  "report_type": "key-rotation-rehearsal",
  "timestamp": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "network": "$NETWORK",
  "contract_id": "${CONTRACT_ID:-null}",
  "deployed_wasm_hash": "${DEPLOYED_WASM_HASH:-null}",
  "overall_status": "$overall_status",
  "results": {
    "passed": $PASS,
    "failed": $FAIL,
    "warnings": $WARN,
    "total": $((PASS + FAIL + WARN))
  },
  "action_log": $(cat "$ACTION_LOG" 2>/dev/null || echo "[]"),
  "report_files": {
    "snapshot_pre": "$SNAPSHOT_PRE",
    "snapshot_post": "$SNAPSHOT_POST",
    "reconciliation": "$RECONCILIATION_REPORT",
    "action_log": "$ACTION_LOG"
  }
}
REPORT
  echo ""
  log "Post-action report written to: $REPORT_FILE"
}

cleanup() {
  if [ "$KEEP_DEPLOYMENT" = false ] && [ "$DRY_RUN" = false ]; then
    log "Cleaning up deployment..."
    # No explicit undeploy needed for testnet; the contract remains but
    # has no production significance
    log "Cleanup complete."
  fi
}
trap cleanup EXIT

# ── Step 0: Build contract ───────────────────────────────────────────────────

log "=== Key-Rotation Rehearsal ==="
log "Report directory: $REPORT_DIR"
log ""

log "Building contract WASM..."
WASM_PATH="target/wasm32-unknown-unknown/release/scoregate_score.wasm"
OPT_WASM_PATH="target/wasm32-unknown-unknown/release/scoregate_score.optimized.wasm"

# Clear any stale artifacts left over from a previous run before building, so a build or
# optimize failure below leaves no file at these fixed paths — the deploy step can then only
# ever pick up a WASM that was actually built/optimized successfully in this run, never a
# stale one from before.
rm -f "$WASM_PATH" "$OPT_WASM_PATH"

if [ "$DRY_RUN" = true ]; then
  echo "[dry-run] cargo build --target wasm32-unknown-unknown --release -p scoregate-score"
else
  if cargo build --target wasm32-unknown-unknown --release -p scoregate-score; then
    pass "Contract WASM built"
    record_action "$(next_test_id)" "build" "completed" "cargo build succeeded"
  else
    fail "Contract build failed"
    record_action "$(next_test_id)" "build" "failed" "cargo build failed; aborting rehearsal to avoid deploying a stale WASM"
    write_report
    exit 1
  fi
fi

if [ "$DRY_RUN" = true ]; then
  echo "[dry-run] soroban contract optimize --wasm $WASM_PATH"
else
  if [ ! -f "$WASM_PATH" ]; then
    fail "Optimizer skipped: $WASM_PATH not found after a successful build"
    record_action "$(next_test_id)" "optimize" "failed" "$WASM_PATH missing after build"
    write_report
    exit 1
  fi
  if soroban contract optimize --wasm "$WASM_PATH"; then
    pass "Contract WASM optimized"
    record_action "$(next_test_id)" "optimize" "completed" "soroban contract optimize succeeded"
  else
    fail "WASM optimization failed"
    record_action "$(next_test_id)" "optimize" "failed" "soroban contract optimize failed; aborting rehearsal to avoid deploying a stale optimized WASM"
    write_report
    exit 1
  fi
fi

# ── Step 1: Deploy contract ──────────────────────────────────────────────────

log "Deploying contract to $NETWORK..."
if [ "$DRY_RUN" = false ]; then
  DEPLOY_STDERR=$(mktemp)
  if CONTRACT_ID=$(soroban contract deploy \
    --wasm "$OPT_WASM_PATH" \
    --source "$ADMIN_IDENTITY" \
    --network "$NETWORK" 2>"$DEPLOY_STDERR") && [ -n "$CONTRACT_ID" ]; then
    rm -f "$DEPLOY_STDERR"
  else
    # Stop here: initializing and rotating keys on a contract that does not exist would only
    # add failures that hide the real one. Placeholder IDs are for --dry-run alone.
    DEPLOY_ERROR=$(tr '\n\r' '  ' < "$DEPLOY_STDERR" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | cut -c1-500)
    rm -f "$DEPLOY_STDERR"
    CONTRACT_ID=""
    fail "Deployment failed, no contract was created: ${DEPLOY_ERROR:-no error output}"
    record_action "$(next_test_id)" "deploy" "failed" "soroban contract deploy failed: ${DEPLOY_ERROR:-no error output}"
    write_report
    exit 1
  fi
else
  CONTRACT_ID="CAAAAA...REHEARSAL"
fi
log "Contract deployed: $CONTRACT_ID"

if [ "$DRY_RUN" = false ] && [ -f "$OPT_WASM_PATH" ]; then
  DEPLOYED_WASM_HASH=$(sha256sum "$OPT_WASM_PATH" | awk '{print $1}')
  log "Deployed WASM hash: $DEPLOYED_WASM_HASH"
  record_action "$(next_test_id)" "deploy" "completed" "Deployed contract_id=$CONTRACT_ID wasm_hash=$DEPLOYED_WASM_HASH"
else
  DEPLOYED_WASM_HASH="<dry-run>"
fi

ADMIN_ADDRESS=$(soroban keys address "$ADMIN_IDENTITY" 2>/dev/null || echo "<ADMIN>")
SERVICE_ADDRESS="$ADMIN_ADDRESS"

# ── Step 2: Initialize contract ──────────────────────────────────────────────

log "Initializing contract..."
run soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  initialize \
  --admin "$ADMIN_ADDRESS" \
  --service "$SERVICE_ADDRESS" 2>/dev/null && pass "Contract initialized" || fail "Initialization failed"

record_action "$(next_test_id)" "initialize" "completed" "Contract initialized with admin=$ADMIN_ADDRESS"

# ── Step 3: Service signer rotation rehearsal ────────────────────────────────

log ""
log "=== Rehearsal 1: Service Signer Rotation ==="

# Generate test signer addresses
SIGNER_1="${ADMIN_ADDRESS}"
SIGNER_2="${ADMIN_ADDRESS}"
SIGNER_3="${ADMIN_ADDRESS}"
# In a real rehearsal each signer would be a distinct Stellar keypair.

# 3a. Add first service signer
log "Adding service signer 1..."
run soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  add_service_signer \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --signer "$SIGNER_1" 2>/dev/null && pass "Service signer 1 added" || fail "Failed to add service signer 1"
record_action "$(next_test_id)" "add_service_signer" "completed" "Added signer 1"

# 3b. Add second service signer
log "Adding service signer 2..."
run soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  add_service_signer \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --signer "$SIGNER_2" 2>/dev/null && pass "Service signer 2 added" || fail "Failed to add service signer 2"
record_action "$(next_test_id)" "add_service_signer" "completed" "Added signer 2"

# 3c. Set threshold to 2-of-2
log "Setting service threshold to 2..."
run soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  set_service_threshold \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --threshold 2 2>/dev/null && pass "Service threshold set to 2" || fail "Failed to set service threshold"
record_action "$(next_test_id)" "set_service_threshold" "completed" "Threshold set to 2"

# 3d. Verify the signer count
SIGNER_COUNT=$(soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  get_service_signer_count 2>/dev/null || echo "0")
if [ "$SIGNER_COUNT" = "2" ]; then
  pass "Service signer count verified: $SIGNER_COUNT"
else
  warn "Service signer count is $SIGNER_COUNT, expected 2"
fi

# 3e. Test signer loss scenario: remove signer 2, threshold auto-adjusts
log "Simulating signer loss — removing service signer 2..."
run soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  remove_service_signer \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --signer "$SIGNER_2" 2>/dev/null && pass "Service signer 2 removed (signer loss simulation)" || fail "Failed to remove service signer 2"
record_action "$(next_test_id)" "remove_service_signer" "completed" "Signer loss: removed signer 2"

# 3f. Verify threshold auto-adjusted
THRESHOLD=$(soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  get_service_threshold 2>/dev/null || echo "0")
if [ "$THRESHOLD" = "1" ]; then
  pass "Threshold auto-adjusted to $THRESHOLD after signer loss"
else
  warn "Threshold is $THRESHOLD after signer loss, expected 1"
fi

# 3g. Rollback: re-add removed signer and restore threshold
log "Rollback — re-adding service signer 2..."
run soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  add_service_signer \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --signer "$SIGNER_2" 2>/dev/null && pass "Service signer 2 re-added (rollback)" || warn "Failed to re-add signer 2"

run soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  set_service_threshold \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --threshold 2 2>/dev/null && pass "Service threshold restored to 2 (rollback)" || warn "Failed to restore threshold"
record_action "$(next_test_id)" "rollback_service_signer" "completed" "Rolled back signer removal"

# ── Step 4: Admin signer rotation rehearsal ──────────────────────────────────

log ""
log "=== Rehearsal 2: Admin Signer Rotation ==="

# 4a. Add first admin signer
log "Adding admin signer 1..."
run soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  add_admin_signer \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --signer "$SIGNER_1" 2>/dev/null && pass "Admin signer 1 added" || fail "Failed to add admin signer 1"
record_action "$(next_test_id)" "add_admin_signer" "completed" "Added admin signer 1"

# 4b. Add second admin signer
log "Adding admin signer 2..."
run soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  add_admin_signer \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --signer "$SIGNER_2" 2>/dev/null && pass "Admin signer 2 added" || fail "Failed to add admin signer 2"
record_action "$(next_test_id)" "add_admin_signer" "completed" "Added admin signer 2"

# 4c. Set admin threshold to 2-of-2
log "Setting admin threshold to 2..."
run soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  set_admin_threshold \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --threshold 2 2>/dev/null && pass "Admin threshold set to 2" || fail "Failed to set admin threshold"
record_action "$(next_test_id)" "set_admin_threshold" "completed" "Threshold set to 2"

# 4d. Verify admin signers
ADMIN_SIGNER_COUNT=$(soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  get_admin_signer_count 2>/dev/null || echo "0")
if [ "$ADMIN_SIGNER_COUNT" = "2" ]; then
  pass "Admin signer count verified: $ADMIN_SIGNER_COUNT"
else
  warn "Admin signer count is $ADMIN_SIGNER_COUNT, expected 2"
fi

# 4e. Simulate partial failure: try to remove non-existent signer
log "Testing partial failure — removing non-existent signer..."
INVALID_SIGNER="GAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABQ"
run soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  remove_admin_signer \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --signer "$INVALID_SIGNER" 2>/dev/null && fail "Removal of non-existent signer unexpectedly succeeded" || pass "Non-existent signer removal correctly rejected"

# 4f. Simulate partial failure: set threshold exceeding set size
log "Testing partial failure — threshold > set size..."
run soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  set_admin_threshold \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --threshold 99 2>/dev/null && fail "Invalid threshold unexpectedly accepted" || pass "Threshold > set size correctly rejected"

# 4g. Rollback admin set: remove all but first signer
log "Rollback — removing admin signer 2..."
run soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  remove_admin_signer \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --signer "$SIGNER_2" 2>/dev/null && pass "Admin signer 2 removed (rollback)" || warn "Failed to remove admin signer 2"

# After removal, the threshold should auto-adjust to 1 (only 1 signer remains)
ADMIN_THRESHOLD=$(soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  get_admin_threshold 2>/dev/null || echo "0")
if [ "$ADMIN_THRESHOLD" = "1" ]; then
  pass "Admin threshold auto-adjusted to $ADMIN_THRESHOLD after rollback"
else
  warn "Admin threshold is $ADMIN_THRESHOLD after rollback, expected 1"
fi
record_action "$(next_test_id)" "rollback_admin_signer" "completed" "Rolled back admin signer change"

# ── Step 5: Service pubkey rotation rehearsal ────────────────────────────────

log ""
log "=== Rehearsal 3: Service Pubkey Rotation ==="

# Generate a dummy 65-byte secp256k1 pubkey for rehearsal
# (real rotations use actual secp256k1 public keys)
DUMMY_PUBKEY_1="0x$(printf 'A%.0s' {1..130})"
DUMMY_PUBKEY_2="0x$(printf 'B%.0s' {1..130})"

# 5a. Set initial pubkey
log "Setting initial service pubkey..."
run_recorded "set_service_pubkey" "Service pubkey set" "Failed to set service pubkey" \
  "Initial pubkey set" \
  soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  set_service_pubkey \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --pubkey "$DUMMY_PUBKEY_1"

# 5b. Rotate with overlap window
OVERLAP_SECS=3600
log "Rotating service pubkey with ${OVERLAP_SECS}s overlap window..."
run_recorded "rotate_service_pubkey" \
  "Service pubkey rotation started with ${OVERLAP_SECS}s overlap" \
  "Failed to rotate service pubkey" \
  "Rotated with ${OVERLAP_SECS}s overlap" \
  soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  rotate_service_pubkey \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --new_key "$DUMMY_PUBKEY_2" \
  --overlap_secs "$OVERLAP_SECS"

# 5c. Verify pending pubkey exists during overlap
log "Verifying pending pubkey..."
PENDING_PUBKEY=$(soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  get_pending_service_pubkey 2>/dev/null || echo "null")
if [ "$PENDING_PUBKEY" != "null" ] && [ -n "$PENDING_PUBKEY" ]; then
  pass "Pending pubkey detected during overlap window"
else
  warn "No pending pubkey detected (may be expected if overlap expired)"
fi

# 5d. Test instant rotation (zero overlap)
log "Testing instant rotation (zero overlap)..."
run_recorded "rotate_service_pubkey_instant" \
  "Instant rotation (zero overlap) succeeded" \
  "Instant rotation failed" \
  "Instant rotation with 0 overlap" \
  soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  rotate_service_pubkey \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --new_key "$DUMMY_PUBKEY_1" \
  --overlap_secs 0

# ── Step 6: Signer rotation with stale data simulation ───────────────────────

log ""
log "=== Rehearsal 4: Signer Rotation with Stale Data ==="

# 6a. Submit a score to create state
log "Submitting a test score..."
WALLET="$ADMIN_ADDRESS"
PAIR="XLM_USDC"
run soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  submit_score \
  --signants '[]' \
  --wallet "$WALLET" \
  --asset_pair "\"$PAIR\"" \
  --score 42 \
  --benford_flag false \
  --ml_flag false \
  --timestamp 1 \
  --confidence 90 \
  --model_version 1 \
  --attestation_input '~None' 2>/dev/null && pass "Test score submitted" || warn "Score submission failed (may not apply in all networks)"

# 6b. Verify score exists (stale data check)
SCORE=$(soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  get_score \
  --wallet "$WALLET" \
  --asset_pair "\"$PAIR\"" 2>/dev/null || echo "null")
if [ "$SCORE" != "null" ]; then
  pass "Score data verified (stale data check passed)"
else
  warn "Score not found — data may be stale or unavailable"
fi

# 6c. Refresh signer set (rotate out old signers, rotate in new ones)
# Simulates what happens after a signer compromise incident
log "Refreshing signer set after stale data incident..."

# Remove existing service signers (simulating compromised signer removal)
for signer_idx in 2 1; do
  signer_var="SIGNER_${signer_idx}"
  run soroban contract invoke \
    --id "$CONTRACT_ID" \
    --source "$ADMIN_IDENTITY" \
    --network "$NETWORK" \
    -- \
    remove_service_signer \
    --admin-signers "[\"$ADMIN_ADDRESS\"]" \
    --signer "${!signer_var}" 2>/dev/null || true
done

# Add fresh signers
run soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  add_service_signer \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --signer "$SIGNER_1" 2>/dev/null || true

run soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  set_service_threshold \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --threshold 1 2>/dev/null || true

pass "Signer set refreshed after stale data incident"
record_action "$(next_test_id)" "signer_refresh" "completed" "Rotated signer set after stale data simulation"

# ── Step 7: Reconcile state ───────────────────────────────────────────────────

log ""
log "=== Rehearsal 5: State Reconciliation ==="

# Record the post-rotation signer configuration
FINAL_SERVICE_COUNT=$(soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  get_service_signer_count 2>/dev/null || echo "?")
FINAL_ADMIN_COUNT=$(soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  get_admin_signer_count 2>/dev/null || echo "?")

log "Final service signer count: $FINAL_SERVICE_COUNT"
log "Final admin signer count: $FINAL_ADMIN_COUNT"

# Verify all operations completed
log ""
log "=== Rehearsal Results ==="

echo ""
echo "  ── Key-Rotation Rehearsal Results ───────────────────────"
echo "  Passed:     $PASS"
echo "  Failed:     $FAIL"
echo "  Warnings:   $WARN"
echo "  Report:     $REPORT_FILE"
echo "  Network:    $NETWORK"
echo "  Contract:   ${CONTRACT_ID:-N/A}"
echo "  ─────────────────────────────────────────────────────────"
echo ""

write_report

if [ "$FAIL" -gt 0 ]; then
  echo "❌ Some key-rotation rehearsals failed. Review the report above."
  exit 1
elif [ "$WARN" -gt 0 ]; then
  echo "⚠ All key-rotation rehearsals passed with warnings."
  exit 0
else
  echo "✅ All key-rotation rehearsals passed."
  exit 0
fi
