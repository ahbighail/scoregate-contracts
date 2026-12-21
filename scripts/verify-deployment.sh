#!/usr/bin/env bash
set -euo pipefail

VERIFY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$VERIFY_DIR/.." && pwd)"

DRY_RUN=false
SKIP_SMOKE=false
POSITIONAL=()

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=true ;;
    --skip-smoke) SKIP_SMOKE=true ;;
    --help)
      sed -n '3,15p' "$0"
      exit 0
      ;;
    *) POSITIONAL+=("$arg") ;;
  esac
done
set -- "${POSITIONAL[@]+"${POSITIONAL[@]}"}"

NETWORK="${1:?ERROR: network argument is required}"
CONTRACT_ID="${2:?ERROR: contract-id argument is required}"
ADMIN_IDENTITY="${3:?ERROR: admin-identity argument is required}"

ADMIN_ADDRESS=$(soroban keys address "$ADMIN_IDENTITY" 2>/dev/null || echo "<ADMIN_ADDRESS>")

log() {
  local ts
  ts=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
  echo "[$ts] $*"
}

PASS=0
FAIL=0
WARN=0
SKIPPED=0
PLANNED=0

check() {
  local label="$1"
  local result="$2"
  if [ -n "$result" ] && [ "$result" != "FAIL" ] && [ "$result" != "VERIFY_FAILED" ] && [ "$result" != "SCORE_NOT_FOUND" ]; then
    log "  PASS: $label"
    PASS=$((PASS + 1))
  else
    log "  FAIL: $label"
    FAIL=$((FAIL + 1))
  fi
}

# fail_check <label> <detail>: record a failed check with the reason.
fail_check() {
  log "  FAIL: $1 ($2)"
  FAIL=$((FAIL + 1))
}

# plan_check <label> <detail>: record a check that would run in a live verification. Used only in
# dry-run mode so planned checks are clearly distinguished from observed results.
plan_check() {
  log "  PLAN: $1 ($2)"
  PLANNED=$((PLANNED + 1))
}

# invoke_contract <function> [args...]: the single entry point for contract calls. In dry-run mode
# it never invokes the CLI; it records the planned call and returns a non-zero status so callers
# take their failure/plan path without touching the deployment.
invoke_contract() {
  if [ "$DRY_RUN" = true ]; then
    plan_check "invoke $1" "dry-run: contract call not executed"
    return 1
  fi
  soroban contract invoke \
    --id "$CONTRACT_ID" \
    --source "$ADMIN_IDENTITY" \
    --network "$NETWORK" \
    -- \
    "$@"
}

# read_value <function> [args...]: call a contract view function, keeping its exit status apart
# from its output. Sets READ_OK (true only when the call succeeded) and READ_VALUE (stdout with one
# pair of surrounding double quotes removed). A failed call never yields a value.
read_value() {
  local out
  if out=$(invoke_contract "$@" 2>/dev/null); then
    READ_OK=true
    READ_VALUE="${out#\"}"
    READ_VALUE="${READ_VALUE%\"}"
  else
    READ_OK=false
    READ_VALUE=""
  fi
}

# check_number_in_range <label> <function> <min> <max>: pass only when the call succeeds and returns
# an unsigned integer within [min, max]. A failed call, malformed output or an out-of-domain value
# fails; nothing is substituted for a failed read.
check_number_in_range() {
  local label="$1" fn="$2" min="$3" max="$4"
  if [ "$DRY_RUN" = true ]; then
    plan_check "$label" "dry-run: $fn not called"
    return 0
  fi
  read_value "$fn"
  if [ "$READ_OK" != true ]; then
    fail_check "$label" "$fn call failed"
  elif ! [[ "$READ_VALUE" =~ ^[0-9]{1,18}$ ]]; then
    fail_check "$label" "$fn returned '$READ_VALUE', expected an unsigned integer"
  elif [ "$((10#$READ_VALUE))" -lt "$min" ] || [ "$((10#$READ_VALUE))" -gt "$max" ]; then
    fail_check "$label" "$fn returned $READ_VALUE, expected $min to $max"
  else
    check "$label" "$READ_VALUE"
  fi
}

log "Verifying deployment on $NETWORK (contract=$CONTRACT_ID)"
log "Admin: $ADMIN_ADDRESS"
if [ "$DRY_RUN" = true ]; then
  log "DRY-RUN: no contract calls will be executed; planned checks are reported as PLAN"
fi
echo ""

# ── 1. Basic state checks ──────────────────────────────
log "1. Basic state checks"

if [ "$DRY_RUN" = true ]; then
  plan_check "get_admin returns valid address" "dry-run: get_admin not called"
  plan_check "get_service returns valid address" "dry-run: get_service not called"
else
  ADMIN=$(invoke_contract get_admin 2>/dev/null || echo "VERIFY_FAILED")
  if [ "$ADMIN" != "VERIFY_FAILED" ]; then
    check "get_admin returns valid address" "$ADMIN"
  else
    check "get_admin returns valid address" "FAIL"
  fi

  SERVICE=$(invoke_contract get_service 2>/dev/null || echo "VERIFY_FAILED")
  if [ "$SERVICE" != "VERIFY_FAILED" ]; then
    check "get_service returns valid address" "$SERVICE"
  else
    check "get_service returns valid address" "FAIL"
  fi
fi

# CONTRACT_VERSION is positive; get_version returns a u32.
check_number_in_range "get_version returns non-zero" get_version 1 4294967295

# is_paused returns a boolean. An unreadable or malformed pause state is a failure; only a
# readable true is a (non-critical) warning.
if [ "$DRY_RUN" = true ]; then
  plan_check "Contract pause state is readable" "dry-run: is_paused not called"
else
  read_value is_paused
  if [ "$READ_OK" != true ]; then
    fail_check "Contract pause state is readable" "is_paused call failed"
  elif [ "$READ_VALUE" = "false" ]; then
    check "Contract is not paused" "true"
  elif [ "$READ_VALUE" = "true" ]; then
    WARN=$((WARN + 1))
    log "  WARN: Contract is paused (is_paused=true)"
  else
    fail_check "Contract pause state is readable" "is_paused returned '$READ_VALUE', expected true or false"
  fi
fi

# 0 disables the finality buffer and is valid; the setter rejects more than 24 hours.
check_number_in_range "Finality buffer is within its allowed range" get_finality_buffer 0 86400

# MIN_COOLDOWN_SECS..MAX_COOLDOWN_SECS (1 minute to 24 hours).
check_number_in_range "Cooldown is configured" get_cooldown 60 86400

# MIN_UPGRADE_DELAY_SECS..MAX_UPGRADE_DELAY_SECS (48 hours to 14 days).
check_number_in_range "Upgrade delay is configured" get_upgrade_delay 172800 1209600

echo ""

# ── 2. Functional smoke tests ──────────────────────────
log "2. Functional smoke tests"

# json_number <json> <field>: the unsigned integer value of a top-level field in the CLI's JSON
# output (a bare or quoted number), or nothing when the field is absent or not a number.
json_number() {
  printf '%s' "$1" | tr -d '\n' \
    | grep -oE "\"$2\"[[:space:]]*:[[:space:]]*\"?[0-9]+" | head -1 | grep -oE '[0-9]+$' || true
}

if [ "$SKIP_SMOKE" = true ]; then
  SKIPPED=$((SKIPPED + 1))
  log "  SKIPPED: functional smoke tests (--skip-smoke); the submit/read round trip was NOT verified"
elif [ "$DRY_RUN" = true ]; then
  plan_check "Smoke test score submission" "dry-run: submit_score not called"
  plan_check "Smoke test round trip" "dry-run: get_score not called"
else
  # A pair that no earlier run can have written (S + 8 hex digits of the start time, 9 characters),
  # a timestamp from this run, and a score that is read back and compared, so a pre-existing record
  # or unrelated output can never satisfy the round trip.
  TEST_TIMESTAMP=$(date +%s)
  TEST_PAIR=$(printf 'S%08x' $((TEST_TIMESTAMP % 4294967296)))
  TEST_SCORE=42

  if SUBMIT_RESULT=$(invoke_contract \
    submit_score \
    --signers "[]" \
    --wallet "$ADMIN_ADDRESS" \
    --asset-pair "$TEST_PAIR" \
    --score "$TEST_SCORE" \
    --benford-flag false \
    --ml-flag false \
    --timestamp "$TEST_TIMESTAMP" \
    --confidence 80 \
    --model-version 1 \
    --attestation-input null 2>&1); then
    check "Smoke test score submission succeeded" "submitted"
    if SCORE_JSON=$(invoke_contract \
      get_score \
      --wallet "$ADMIN_ADDRESS" \
      --asset-pair "$TEST_PAIR" 2>/dev/null); then
      READ_SCORE=$(json_number "$SCORE_JSON" score)
      READ_TIMESTAMP=$(json_number "$SCORE_JSON" timestamp)
      if [ "$READ_SCORE" = "$TEST_SCORE" ] && [ "$READ_TIMESTAMP" = "$TEST_TIMESTAMP" ]; then
        check "Smoke test round trip returned the submitted score and timestamp" "matched"
      else
        fail_check "Smoke test round trip" "submitted score $TEST_SCORE at $TEST_TIMESTAMP, read score '${READ_SCORE:-none}' at '${READ_TIMESTAMP:-none}'"
      fi
    else
      fail_check "Smoke test round trip" "get_score failed for the pair just submitted"
    fi
  else
    # Attestation-enforcing deployments reject an unsigned submission; that is a failed smoke test,
    # not a warning. Use --skip-smoke to run the other checks without it.
    fail_check "Smoke test score submission" "submit_score failed: $SUBMIT_RESULT"
  fi
fi

echo ""

# ── 3. Pending upgrade check ───────────────────────────
log "3. Pending upgrade check"
# get_pending_upgrade returns the pending upgrade when one exists and fails with the documented
# empty-state contract error when none is pending. Only that contract error means "no pending
# upgrade"; any other failure (RPC outage, transport error, unexpected output) is a failed check so
# an operator cannot miss a proposal during an outage.
if [ "$DRY_RUN" = true ]; then
  plan_check "No unexpected pending upgrade" "dry-run: get_pending_upgrade not called"
else
  PENDING_UPGRADE_OUT=$(soroban contract invoke \
    --id "$CONTRACT_ID" \
    --source "$ADMIN_IDENTITY" \
    --network "$NETWORK" \
    -- \
    get_pending_upgrade 2>&1) && PENDING_UPGRADE_OK=true || PENDING_UPGRADE_OK=false
  if [ "$PENDING_UPGRADE_OK" = true ]; then
    if [ -z "$PENDING_UPGRADE_OUT" ]; then
      check "No unexpected pending upgrade" "true"
    else
      WARN=$((WARN + 1))
      log "  WARN: Pending upgrade exists — may be intentional (governance review): $PENDING_UPGRADE_OUT"
    fi
  elif printf '%s' "$PENDING_UPGRADE_OUT" | grep -qE 'NoPendingUpgrade|no pending upgrade'; then
    check "No unexpected pending upgrade" "true"
  else
    fail_check "Pending upgrade query" "get_pending_upgrade failed: $PENDING_UPGRADE_OUT"
  fi
fi
fi

echo ""

# ── 4. Service set check ──────────────────────────────
log "4. Service configuration check"
if [ "$DRY_RUN" = true ]; then
  plan_check "Service signers are configured" "dry-run: get_service_signers not called"
else
  read_value get_service_signers
  if [ "$READ_OK" != true ]; then
    fail_check "Service signers are configured" "get_service_signers call failed"
  else
    SIGNERS_JSON="$READ_VALUE"
    # Count distinct signer identities in the returned array. Each entry is a quoted string; the
    # array may be empty ("[]") or span multiple lines.
    DISTINCT_SIGNERS=$(printf '%s' "$SIGNERS_JSON" \
      | grep -oE '"[^"]+"' | sort -u | wc -l | tr -d ' ')
    if [ "$DISTINCT_SIGNERS" -gt 0 ]; then
      check "Service signers are configured" "$DISTINCT_SIGNERS"
    else
      fail_check "Service signers are configured" "get_service_signers returned no signer identities"
    fi

    read_value get_service_threshold
    if [ "$READ_OK" != true ]; then
      fail_check "Service signing threshold is configured" "get_service_threshold call failed"
    elif ! [[ "$READ_VALUE" =~ ^[0-9]{1,18}$ ]]; then
      fail_check "Service signing threshold is configured" "get_service_threshold returned '$READ_VALUE', expected an unsigned integer"
    elif [ "$((10#$READ_VALUE))" -lt 1 ]; then
      fail_check "Service signing threshold is configured" "get_service_threshold returned $READ_VALUE, expected a positive threshold"
    elif [ "$((10#$READ_VALUE))" -gt "$DISTINCT_SIGNERS" ]; then
      fail_check "Service signing threshold is attainable" "threshold $READ_VALUE exceeds $DISTINCT_SIGNERS distinct signer(s)"
    else
      check "Service signing threshold is attainable" "$READ_VALUE of $DISTINCT_SIGNERS"
    fi
  fi
fi

echo ""

# ── Summary ────────────────────────────────────────────
log "Verification summary: $PASS passed, $FAIL failed, $WARN warnings, $SKIPPED skipped, $PLANNED planned"
if [ "$DRY_RUN" = true ]; then
  log "DRY-RUN complete: $PLANNED planned check(s); no contract calls were executed"
  exit 0
fi
if [ "$FAIL" -gt 0 ]; then
  log "Deployment verification FAILED"
  exit 1
fi
log "Deployment verification PASSED"
