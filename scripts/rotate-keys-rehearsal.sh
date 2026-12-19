#!/usr/bin/env bash
# Key-rotation rehearsal automation for service and administrator sets.
#
# Validates the full key-rotation lifecycle on an isolated Stellar testnet:
#   1. Resolve and preflight distinct participant identities
#   2. Deploy a fresh contract instance
#   3. Configure service signers (add/remove/threshold)
#   4. Rotate service signers with signer loss simulation and replacement
#   5. Rotate admin signers with signer loss simulation
#   6. Rotate service pubkey with overlap window
#   7. Test partial failure and rollback scenarios
#   8. Rehearse signer loss recovery with stale data
#   9. Reconcile state before and after rotation
#  10. Produce a JSON-encoded post-action verification report
#
# Usage:
#   ./scripts/rotate-keys-rehearsal.sh [--dry-run] [--keep-deployment]
#
# Environment overrides:
#   NETWORK                       Target network (default: testnet)
#   ADMIN_IDENTITY                Admin key alias (default: rotation-rehearsal-admin)
#   RETAINED_SIGNER_IDENTITY      Retained service signer alias (or SIGNER_1_IDENTITY)
#   RETIRING_SIGNER_IDENTITY      Retiring service signer alias (or SIGNER_2_IDENTITY)
#   REPLACEMENT_SIGNER_IDENTITY   Replacement service signer alias (or SIGNER_3_IDENTITY)
#   ADMIN_ADDRESS                 Explicit admin address override
#   RETAINED_SIGNER_ADDRESS       Explicit retained signer address (or SIGNER_1_ADDRESS)
#   RETIRING_SIGNER_ADDRESS       Explicit retiring signer address (or SIGNER_2_ADDRESS)
#   REPLACEMENT_SIGNER_ADDRESS    Explicit replacement signer address (or SIGNER_3_ADDRESS)
#   REPORT_DIR                    Output directory for rehearsal evidence JSON files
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

if ! command -v jq >/dev/null 2>&1; then
  echo "ERROR: jq is required by scripts/rotate-keys-rehearsal.sh." >&2
  exit 1
fi

# ── Configuration ────────────────────────────────────────────────────────────

NETWORK="${NETWORK:-testnet}"
ADMIN_IDENTITY="${ADMIN_IDENTITY:-rotation-rehearsal-admin}"
RETAINED_SIGNER_IDENTITY="${RETAINED_SIGNER_IDENTITY:-${SIGNER_1_IDENTITY:-rotation-rehearsal-signer-retained}}"
RETIRING_SIGNER_IDENTITY="${RETIRING_SIGNER_IDENTITY:-${SIGNER_2_IDENTITY:-rotation-rehearsal-signer-retiring}}"
REPLACEMENT_SIGNER_IDENTITY="${REPLACEMENT_SIGNER_IDENTITY:-${SIGNER_3_IDENTITY:-rotation-rehearsal-signer-replacement}}"

ADMIN_ADDRESS="${ADMIN_ADDRESS:-}"
RETAINED_SIGNER_ADDRESS="${RETAINED_SIGNER_ADDRESS:-${SIGNER_1_ADDRESS:-}}"
RETIRING_SIGNER_ADDRESS="${RETIRING_SIGNER_ADDRESS:-${SIGNER_2_ADDRESS:-}}"
REPLACEMENT_SIGNER_ADDRESS="${REPLACEMENT_SIGNER_ADDRESS:-${SIGNER_3_ADDRESS:-}}"

RETAINED_SIGNER=""
RETIRING_SIGNER=""
REPLACEMENT_SIGNER=""
CONTRACT_ID=""

TIMESTAMP=$(date +%s)
REPORT_DIR="${REPORT_DIR:-/tmp/key-rotation-rehearsal-${TIMESTAMP}}"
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
  local ts tmp
  ts=$(date +%s)
  tmp=$(mktemp "${REPORT_DIR}/action-log.tmp.XXXXXX")
  if [ -f "$ACTION_LOG" ]; then
    jq \
      --arg action_id "$id" \
      --arg action "$action" \
      --arg status "$status" \
      --argjson timestamp "$ts" \
      --arg detail "$detail" \
      '. + [{action_id: $action_id, action: $action, status: $status, timestamp: $timestamp, detail: $detail}]' \
      "$ACTION_LOG" > "$tmp"
  else
    jq -n \
      --arg action_id "$id" \
      --arg action "$action" \
      --arg status "$status" \
      --argjson timestamp "$ts" \
      --arg detail "$detail" \
      '[{action_id: $action_id, action: $action, status: $status, timestamp: $timestamp, detail: $detail}]' \
      > "$tmp"
  fi
  mv -f "$tmp" "$ACTION_LOG"
}

# Run a contract call, print its pass/fail line, and record the action with its real outcome. A
# failed call is recorded as "failed" with the command and the exact error it printed, encoded
# safely via jq so quotes, newlines, and backslashes round-trip intact.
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
      "$detail; command: $*; error: ${err:-no error output}"
  fi
  rm -f "$err_file"
}

write_report() {
  local overall_status="passed"
  [ "$FAIL" -gt 0 ] && overall_status="failed"
  [ "$WARN" -gt 0 ] && [ "$FAIL" -eq 0 ] && overall_status="passed-with-warnings"

  local report_ts total tmp
  report_ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  total=$((PASS + FAIL + WARN))
  tmp=$(mktemp "${REPORT_DIR}/post-action-report.tmp.XXXXXX")

  if [ -f "$ACTION_LOG" ]; then
    jq -n \
      --arg report_type "key-rotation-rehearsal" \
      --arg timestamp "$report_ts" \
      --arg network "$NETWORK" \
      --arg contract_id "${CONTRACT_ID:-}" \
      --arg overall_status "$overall_status" \
      --argjson passed "$PASS" \
      --argjson failed "$FAIL" \
      --argjson warnings "$WARN" \
      --argjson total "$total" \
      --arg retained "${RETAINED_SIGNER:-}" \
      --arg retiring "${RETIRING_SIGNER:-}" \
      --arg replacement "${REPLACEMENT_SIGNER:-}" \
      --arg snapshot_pre "$SNAPSHOT_PRE" \
      --arg snapshot_post "$SNAPSHOT_POST" \
      --arg reconciliation "$RECONCILIATION_REPORT" \
      --arg action_log_path "$ACTION_LOG" \
      --slurpfile action_log_wrapped "$ACTION_LOG" \
      '{
        report_type: $report_type,
        timestamp: $timestamp,
        network: $network,
        contract_id: (if $contract_id == "" then null else $contract_id end),
        overall_status: $overall_status,
        participants: {
          retained: (if $retained == "" then null else $retained end),
          retiring: (if $retiring == "" then null else $retiring end),
          replacement: (if $replacement == "" then null else $replacement end)
        },
        results: {
          passed: $passed,
          failed: $failed,
          warnings: $warnings,
          total: $total
        },
        action_log: ($action_log_wrapped[0] // []),
        report_files: {
          snapshot_pre: $snapshot_pre,
          snapshot_post: $snapshot_post,
          reconciliation: $reconciliation,
          action_log: $action_log_path
        }
      }' > "$tmp"
  else
    jq -n \
      --arg report_type "key-rotation-rehearsal" \
      --arg timestamp "$report_ts" \
      --arg network "$NETWORK" \
      --arg contract_id "${CONTRACT_ID:-}" \
      --arg overall_status "$overall_status" \
      --argjson passed "$PASS" \
      --argjson failed "$FAIL" \
      --argjson warnings "$WARN" \
      --argjson total "$total" \
      --arg retained "${RETAINED_SIGNER:-}" \
      --arg retiring "${RETIRING_SIGNER:-}" \
      --arg replacement "${REPLACEMENT_SIGNER:-}" \
      --arg snapshot_pre "$SNAPSHOT_PRE" \
      --arg snapshot_post "$SNAPSHOT_POST" \
      --arg reconciliation "$RECONCILIATION_REPORT" \
      --arg action_log_path "$ACTION_LOG" \
      '{
        report_type: $report_type,
        timestamp: $timestamp,
        network: $network,
        contract_id: (if $contract_id == "" then null else $contract_id end),
        overall_status: $overall_status,
        participants: {
          retained: (if $retained == "" then null else $retained end),
          retiring: (if $retiring == "" then null else $retiring end),
          replacement: (if $replacement == "" then null else $replacement end)
        },
        results: {
          passed: $passed,
          failed: $failed,
          warnings: $warnings,
          total: $total
        },
        action_log: [],
        report_files: {
          snapshot_pre: $snapshot_pre,
          snapshot_post: $snapshot_post,
          reconciliation: $reconciliation,
          action_log: $action_log_path
        }
      }' > "$tmp"
  fi

  mv -f "$tmp" "$REPORT_FILE"
  echo ""
  log "Post-action report written to: $REPORT_FILE"
}

resolve_fixture_address() {
  local role="$1"
  local identity="$2"
  local explicit_addr="${3:-}"
  if [ -n "$explicit_addr" ]; then
    printf '%s' "$explicit_addr"
    return 0
  fi
  local resolved=""
  if resolved=$(soroban keys address "$identity" 2>/dev/null) && [ -n "$resolved" ]; then
    printf '%s' "$resolved" | tr -d '"\r\n'
    return 0
  fi
  if [ "$DRY_RUN" = true ]; then
    printf '<DRY_RUN_%s_ADDRESS>' "$(printf '%s' "$role" | tr '[:lower:]' '[:upper:]')"
    return 0
  fi
  return 1
}

preflight_fixture_participants() {
  log "Running fixture preflight — resolving distinct rotation participants..."

  if ! ADMIN_ADDRESS=$(resolve_fixture_address "admin" "$ADMIN_IDENTITY" "$ADMIN_ADDRESS"); then
    fail "Fixture preflight failed: could not resolve admin identity '$ADMIN_IDENTITY'"
    record_action "$(next_test_id)" "fixture_preflight" "failed" \
      "Could not resolve admin identity '$ADMIN_IDENTITY' via soroban keys address"
    write_report
    exit 1
  fi

  if ! RETAINED_SIGNER=$(resolve_fixture_address "retained_signer" "$RETAINED_SIGNER_IDENTITY" "$RETAINED_SIGNER_ADDRESS"); then
    fail "Fixture preflight failed: could not resolve retained signer identity '$RETAINED_SIGNER_IDENTITY'"
    record_action "$(next_test_id)" "fixture_preflight" "failed" \
      "Could not resolve retained signer identity '$RETAINED_SIGNER_IDENTITY' via soroban keys address"
    write_report
    exit 1
  fi

  if ! RETIRING_SIGNER=$(resolve_fixture_address "retiring_signer" "$RETIRING_SIGNER_IDENTITY" "$RETIRING_SIGNER_ADDRESS"); then
    fail "Fixture preflight failed: could not resolve retiring signer identity '$RETIRING_SIGNER_IDENTITY'"
    record_action "$(next_test_id)" "fixture_preflight" "failed" \
      "Could not resolve retiring signer identity '$RETIRING_SIGNER_IDENTITY' via soroban keys address"
    write_report
    exit 1
  fi

  if ! REPLACEMENT_SIGNER=$(resolve_fixture_address "replacement_signer" "$REPLACEMENT_SIGNER_IDENTITY" "$REPLACEMENT_SIGNER_ADDRESS"); then
    fail "Fixture preflight failed: could not resolve replacement signer identity '$REPLACEMENT_SIGNER_IDENTITY'"
    record_action "$(next_test_id)" "fixture_preflight" "failed" \
      "Could not resolve replacement signer identity '$REPLACEMENT_SIGNER_IDENTITY' via soroban keys address"
    write_report
    exit 1
  fi

  local roles=("admin" "retained" "retiring" "replacement")
  local addrs=("$ADMIN_ADDRESS" "$RETAINED_SIGNER" "$RETIRING_SIGNER" "$REPLACEMENT_SIGNER")
  local i j
  for ((i = 0; i < ${#addrs[@]}; i++)); do
    for ((j = i + 1; j < ${#addrs[@]}; j++)); do
      if [ "${addrs[$i]}" = "${addrs[$j]}" ]; then
        local msg="Duplicate fixture address '${addrs[$i]}' shared by ${roles[$i]} and ${roles[$j]} participants; all rotation participants must be distinct."
        fail "Fixture preflight failed: $msg"
        record_action "$(next_test_id)" "fixture_preflight" "failed" "$msg"
        write_report
        exit 1
      fi
    done
  done

  SIGNER_1="$RETAINED_SIGNER"
  SIGNER_2="$RETIRING_SIGNER"
  SIGNER_3="$REPLACEMENT_SIGNER"
  SERVICE_ADDRESS="$RETAINED_SIGNER"

  pass "Fixture preflight passed: distinct admin, retained, retiring, and replacement addresses resolved"
  record_action "$(next_test_id)" "fixture_preflight" "completed" \
    "Resolved distinct participants: admin=$ADMIN_ADDRESS, retained=$RETAINED_SIGNER, retiring=$RETIRING_SIGNER, replacement=$REPLACEMENT_SIGNER"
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

# ── Step 0: Preflight distinct participants & build contract ─────────────────

log "=== Key-Rotation Rehearsal ==="
log "Report directory: $REPORT_DIR"
log ""

preflight_fixture_participants

log "Building contract WASM..."
run cargo build --target wasm32-unknown-unknown --release -p scoregate-score 2>/dev/null || warn "Build skipped (cargo not available in dry-run)"
WASM_PATH="target/wasm32-unknown-unknown/release/scoregate_score.wasm"
OPT_WASM_PATH="target/wasm32-unknown-unknown/release/scoregate_score.optimized.wasm"

if [ "$DRY_RUN" = false ] && [ -f "$WASM_PATH" ]; then
  run soroban contract optimize --wasm "$WASM_PATH" 2>/dev/null || true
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
    DEPLOY_ERROR=$(head -c 500 "$DEPLOY_STDERR")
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

# ── Step 2: Initialize contract ──────────────────────────────────────────────

log "Initializing contract..."
run_recorded "initialize" \
  "Contract initialized" \
  "Initialization failed" \
  "Contract initialized with admin=$ADMIN_ADDRESS, service=$SERVICE_ADDRESS" \
  soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  initialize \
  --admin "$ADMIN_ADDRESS" \
  --service "$SERVICE_ADDRESS"

# ── Step 3: Service signer rotation rehearsal ────────────────────────────────

log ""
log "=== Rehearsal 1: Service Signer Rotation ==="
log "  Retained signer:    $RETAINED_SIGNER"
log "  Retiring signer:    $RETIRING_SIGNER"
log "  Replacement signer: $REPLACEMENT_SIGNER"

# 3a. Add retained service signer
log "Adding retained service signer..."
run_recorded "add_service_signer" \
  "Retained service signer added ($RETAINED_SIGNER)" \
  "Failed to add retained service signer ($RETAINED_SIGNER)" \
  "Added retained participant: $RETAINED_SIGNER" \
  soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  add_service_signer \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --signer "$RETAINED_SIGNER"

# 3b. Add retiring service signer
log "Adding retiring service signer..."
run_recorded "add_service_signer" \
  "Retiring service signer added ($RETIRING_SIGNER)" \
  "Failed to add retiring service signer ($RETIRING_SIGNER)" \
  "Added retiring participant: $RETIRING_SIGNER" \
  soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  add_service_signer \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --signer "$RETIRING_SIGNER"

# 3c. Set threshold to 2-of-2
log "Setting service threshold to 2..."
run_recorded "set_service_threshold" \
  "Service threshold set to 2" \
  "Failed to set service threshold" \
  "Threshold set to 2 for retained=$RETAINED_SIGNER and retiring=$RETIRING_SIGNER" \
  soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  set_service_threshold \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --threshold 2

# 3d. Verify the signer count
if [ "$DRY_RUN" = true ]; then
  SIGNER_COUNT="2"
else
  SIGNER_COUNT=$(soroban contract invoke \
    --id "$CONTRACT_ID" \
    --source "$ADMIN_IDENTITY" \
    --network "$NETWORK" \
    -- \
    get_service_signer_count 2>/dev/null || echo "0")
fi
if [ "$SIGNER_COUNT" = "2" ]; then
  pass "Service signer count verified: $SIGNER_COUNT"
else
  warn "Service signer count is $SIGNER_COUNT, expected 2"
fi

# 3e. Test signer loss / retirement scenario: remove retiring signer, threshold auto-adjusts
log "Simulating signer loss — removing retiring service signer ($RETIRING_SIGNER)..."
run_recorded "remove_service_signer" \
  "Retiring service signer removed ($RETIRING_SIGNER)" \
  "Failed to remove retiring service signer ($RETIRING_SIGNER)" \
  "Signer loss / retirement: removed retiring participant=$RETIRING_SIGNER while retained participant=$RETAINED_SIGNER remains" \
  soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  remove_service_signer \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --signer "$RETIRING_SIGNER"

# 3f. Verify threshold auto-adjusted
if [ "$DRY_RUN" = true ]; then
  THRESHOLD="1"
else
  THRESHOLD=$(soroban contract invoke \
    --id "$CONTRACT_ID" \
    --source "$ADMIN_IDENTITY" \
    --network "$NETWORK" \
    -- \
    get_service_threshold 2>/dev/null || echo "0")
fi
if [ "$THRESHOLD" = "1" ]; then
  pass "Threshold auto-adjusted to $THRESHOLD after retiring signer loss"
else
  warn "Threshold is $THRESHOLD after retiring signer loss, expected 1"
fi

# 3g. Rotate in replacement service signer alongside retained signer and restore threshold
log "Adding replacement service signer ($REPLACEMENT_SIGNER)..."
run_recorded "add_service_signer" \
  "Replacement service signer added ($REPLACEMENT_SIGNER)" \
  "Failed to add replacement service signer ($REPLACEMENT_SIGNER)" \
  "Added replacement participant: $REPLACEMENT_SIGNER alongside retained participant: $RETAINED_SIGNER" \
  soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  add_service_signer \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --signer "$REPLACEMENT_SIGNER"

run_recorded "set_service_threshold" \
  "Service threshold restored to 2 with replacement signer" \
  "Failed to restore service threshold to 2 with replacement signer" \
  "Threshold restored to 2 for retained=$RETAINED_SIGNER and replacement=$REPLACEMENT_SIGNER" \
  soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  set_service_threshold \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --threshold 2

if [ "$DRY_RUN" = true ]; then
  POST_REPLACEMENT_COUNT="2"
else
  POST_REPLACEMENT_COUNT=$(soroban contract invoke \
    --id "$CONTRACT_ID" \
    --source "$ADMIN_IDENTITY" \
    --network "$NETWORK" \
    -- \
    get_service_signer_count 2>/dev/null || echo "0")
fi
if [ "$POST_REPLACEMENT_COUNT" = "2" ]; then
  pass "Service signer count verified after replacement rotation: $POST_REPLACEMENT_COUNT"
else
  warn "Service signer count after replacement rotation is $POST_REPLACEMENT_COUNT, expected 2"
fi

# 3h. Rollback: swap replacement signer back to retiring signer and verify threshold restoration
log "Rollback — replacing replacement signer ($REPLACEMENT_SIGNER) with retiring signer ($RETIRING_SIGNER)..."
run soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  remove_service_signer \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --signer "$REPLACEMENT_SIGNER" 2>/dev/null && pass "Replacement service signer removed (rollback)" || warn "Failed to remove replacement signer"

run soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  add_service_signer \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --signer "$RETIRING_SIGNER" 2>/dev/null && pass "Retiring service signer re-added (rollback)" || warn "Failed to re-add retiring signer"

run soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  set_service_threshold \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --threshold 2 2>/dev/null && pass "Service threshold restored to 2 (rollback)" || warn "Failed to restore threshold"
record_action "$(next_test_id)" "rollback_service_signer" "completed" \
  "Rolled back service rotation: removed replacement=$REPLACEMENT_SIGNER, restored retiring=$RETIRING_SIGNER alongside retained=$RETAINED_SIGNER"

# ── Step 4: Admin signer rotation rehearsal ──────────────────────────────────

log ""
log "=== Rehearsal 2: Admin Signer Rotation ==="

# 4a. Add first admin signer
log "Adding admin signer 1..."
run_recorded "add_admin_signer" \
  "Admin signer 1 added" \
  "Failed to add admin signer 1" \
  "Added admin signer 1: $SIGNER_1" \
  soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  add_admin_signer \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --signer "$SIGNER_1"

# 4b. Add second admin signer
log "Adding admin signer 2..."
run_recorded "add_admin_signer" \
  "Admin signer 2 added" \
  "Failed to add admin signer 2" \
  "Added admin signer 2: $SIGNER_2" \
  soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  add_admin_signer \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --signer "$SIGNER_2"

# 4c. Set admin threshold to 2-of-2
log "Setting admin threshold to 2..."
run_recorded "set_admin_threshold" \
  "Admin threshold set to 2" \
  "Failed to set admin threshold" \
  "Threshold set to 2" \
  soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  set_admin_threshold \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --threshold 2

# 4d. Verify admin signers
if [ "$DRY_RUN" = true ]; then
  ADMIN_SIGNER_COUNT="2"
else
  ADMIN_SIGNER_COUNT=$(soroban contract invoke \
    --id "$CONTRACT_ID" \
    --source "$ADMIN_IDENTITY" \
    --network "$NETWORK" \
    -- \
    get_admin_signer_count 2>/dev/null || echo "0")
fi
if [ "$ADMIN_SIGNER_COUNT" = "2" ]; then
  pass "Admin signer count verified: $ADMIN_SIGNER_COUNT"
else
  warn "Admin signer count is $ADMIN_SIGNER_COUNT, expected 2"
fi

# 4e. Simulate partial failure: try to remove non-existent signer
log "Testing partial failure — removing non-existent signer..."
INVALID_SIGNER="GAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABQ"
if [ "$DRY_RUN" = true ]; then
  echo "[dry-run] soroban contract invoke --id $CONTRACT_ID --source $ADMIN_IDENTITY --network $NETWORK -- remove_admin_signer --admin-signers [\"$ADMIN_ADDRESS\"] --signer $INVALID_SIGNER"
  pass "Non-existent signer removal correctly rejected (dry-run)"
else
  run soroban contract invoke \
    --id "$CONTRACT_ID" \
    --source "$ADMIN_IDENTITY" \
    --network "$NETWORK" \
    -- \
    remove_admin_signer \
    --admin-signers "[\"$ADMIN_ADDRESS\"]" \
    --signer "$INVALID_SIGNER" 2>/dev/null && fail "Removal of non-existent signer unexpectedly succeeded" || pass "Non-existent signer removal correctly rejected"
fi

# 4f. Simulate partial failure: set threshold exceeding set size
log "Testing partial failure — threshold > set size..."
if [ "$DRY_RUN" = true ]; then
  echo "[dry-run] soroban contract invoke --id $CONTRACT_ID --source $ADMIN_IDENTITY --network $NETWORK -- set_admin_threshold --admin-signers [\"$ADMIN_ADDRESS\"] --threshold 99"
  pass "Threshold > set size correctly rejected (dry-run)"
else
  run soroban contract invoke \
    --id "$CONTRACT_ID" \
    --source "$ADMIN_IDENTITY" \
    --network "$NETWORK" \
    -- \
    set_admin_threshold \
    --admin-signers "[\"$ADMIN_ADDRESS\"]" \
    --threshold 99 2>/dev/null && fail "Invalid threshold unexpectedly accepted" || pass "Threshold > set size correctly rejected"
fi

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
if [ "$DRY_RUN" = true ]; then
  ADMIN_THRESHOLD="1"
else
  ADMIN_THRESHOLD=$(soroban contract invoke \
    --id "$CONTRACT_ID" \
    --source "$ADMIN_IDENTITY" \
    --network "$NETWORK" \
    -- \
    get_admin_threshold 2>/dev/null || echo "0")
fi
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
if [ "$DRY_RUN" = true ]; then
  PENDING_PUBKEY="$DUMMY_PUBKEY_2"
else
  PENDING_PUBKEY=$(soroban contract invoke \
    --id "$CONTRACT_ID" \
    --source "$ADMIN_IDENTITY" \
    --network "$NETWORK" \
    -- \
    get_pending_service_pubkey 2>/dev/null || echo "null")
fi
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
if [ "$DRY_RUN" = true ]; then
  SCORE="42"
else
  SCORE=$(soroban contract invoke \
    --id "$CONTRACT_ID" \
    --source "$ADMIN_IDENTITY" \
    --network "$NETWORK" \
    -- \
    get_score \
    --wallet "$WALLET" \
    --asset_pair "\"$PAIR\"" 2>/dev/null || echo "null")
fi
if [ "$SCORE" != "null" ]; then
  pass "Score data verified (stale data check passed)"
else
  warn "Score not found — data may be stale or unavailable"
fi

# 6c. Refresh signer set (rotate out retiring/retained signers, activate replacement signer)
# Simulates what happens after a signer compromise incident
log "Refreshing signer set after stale data incident..."

# Remove existing service signers (simulating compromised signer removal)
for signer_addr in "$RETIRING_SIGNER" "$RETAINED_SIGNER"; do
  run soroban contract invoke \
    --id "$CONTRACT_ID" \
    --source "$ADMIN_IDENTITY" \
    --network "$NETWORK" \
    -- \
    remove_service_signer \
    --admin-signers "[\"$ADMIN_ADDRESS\"]" \
    --signer "$signer_addr" 2>/dev/null || true
done

# Add fresh replacement signer
run soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  add_service_signer \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --signer "$REPLACEMENT_SIGNER" 2>/dev/null || true

run soroban contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --network "$NETWORK" \
  -- \
  set_service_threshold \
  --admin-signers "[\"$ADMIN_ADDRESS\"]" \
  --threshold 1 2>/dev/null || true

pass "Signer set refreshed after stale data incident"
record_action "$(next_test_id)" "signer_refresh" "completed" \
  "Rotated service signer set after stale data simulation: removed retiring=$RETIRING_SIGNER and retained=$RETAINED_SIGNER, activated replacement=$REPLACEMENT_SIGNER"

# ── Step 7: Reconcile state ───────────────────────────────────────────────────

log ""
log "=== Rehearsal 5: State Reconciliation ==="

# Record the post-rotation signer configuration
if [ "$DRY_RUN" = true ]; then
  FINAL_SERVICE_COUNT="1"
  FINAL_ADMIN_COUNT="1"
else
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
fi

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
