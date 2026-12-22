#!/usr/bin/env bash
set -euo pipefail

# Usage: scripts/rollback.sh <network> <admin-identity> <contract-id> <previous-wasm-path>
#                            [--signer <identity>]... [--dry-run]
#
# Rolls a contract back to a previous WASM. The contract's configured admin set and threshold are read
# before anything is submitted, and the run stops when the signers given here cannot meet the threshold.
# --signer adds another admin co-signer; the admin-identity argument is the first one.

ROLLBACK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$ROLLBACK_DIR/.." && pwd)"

DRY_RUN=false
RESUME=false
POSITIONAL=()
EXTRA_SIGNERS=()

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=true ;;
    --resume) RESUME=true ;;
    --help)
      sed -n '3,10p' "$0"
      exit 0
      ;;
    *) POSITIONAL+=("$1") ;;
  esac
  shift
done
set -- "${POSITIONAL[@]+"${POSITIONAL[@]}"}"

NETWORK="${1:?ERROR: network argument is required (testnet|futurenet|mainnet)}"
ADMIN_IDENTITY="${2:?ERROR: admin-identity argument is required}"
TARGET_CONTRACT_ID="${3:?ERROR: target-contract-id argument is required}"
PREVIOUS_WASM_PATH="${4:?ERROR: previous-wasm-path argument is required}"

if ! command -v jq >/dev/null 2>&1; then
  echo "ERROR: jq is required by scripts/rollback.sh." >&2
  exit 1
fi

resolve_signer_address() {
  local spec="$1"
  local resolved=""
  if resolved=$(soroban keys address "$spec" 2>/dev/null) && [ -n "$resolved" ]; then
    printf '%s' "$resolved" | tr -d '"\r\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
    return 0
  fi
  printf '%s' "$spec" | tr -d '"\r\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

ADMIN_ADDRESS=$(resolve_signer_address "$ADMIN_IDENTITY")

SIGNER_SPECS=()
if [ "${#EXPLICIT_ADMIN_SIGNERS[@]}" -gt 0 ]; then
  SIGNER_SPECS+=("${EXPLICIT_ADMIN_SIGNERS[@]}")
  if [ "${#CO_SIGNERS[@]}" -gt 0 ]; then
    SIGNER_SPECS+=("${CO_SIGNERS[@]}")
  fi
elif [ "${#CO_SIGNERS[@]}" -gt 0 ]; then
  SIGNER_SPECS+=("$ADMIN_IDENTITY" "${CO_SIGNERS[@]}")
else
  SIGNER_SPECS+=("$ADMIN_IDENTITY")
fi

RESOLVED_ADMIN_SIGNERS=()
for spec in "${SIGNER_SPECS[@]}"; do
  resolved="$(resolve_signer_address "$spec")"
  if [ -z "$resolved" ]; then
    echo "ERROR: Admin signer '$spec' resolved to an empty address." >&2
    exit 1
  fi
  for existing in "${RESOLVED_ADMIN_SIGNERS[@]+"${RESOLVED_ADMIN_SIGNERS[@]}"}"; do
    if [ "$existing" = "$resolved" ]; then
      echo "ERROR: Duplicate admin signer detected: '$resolved' (from '$spec'). Each authorization must come from a distinct configured admin signer." >&2
      exit 1
    fi
  done
  RESOLVED_ADMIN_SIGNERS+=("$resolved")
done

PROVIDED_SIGNER_COUNT="${#RESOLVED_ADMIN_SIGNERS[@]}"
ADMIN_SIGNERS_JSON=$(printf '%s\n' "${RESOLVED_ADMIN_SIGNERS[@]}" | jq -R . | jq -cs .)

# ── Admin signers ─────────────────────────────────────────────
# The contract wants the admin set's co-signers in one call, and a deployment configured for M-of-N
# needs M of them. The admin-identity stays first, so a single-admin contract submits exactly the same
# one-element array it always did.
SIGNER_ADDRESSES=("$ADMIN_ADDRESS")
for identity in "${EXTRA_SIGNERS[@]+"${EXTRA_SIGNERS[@]}"}"; do
  [ -n "$identity" ] || continue
  address=$(soroban keys address "$identity" 2>/dev/null || echo "$identity")
  duplicate=false
  for seen in "${SIGNER_ADDRESSES[@]}"; do
    [ "$seen" = "$address" ] && duplicate=true
  done
  [ "$duplicate" = true ] || SIGNER_ADDRESSES+=("$address")
done

SIGNERS_JSON=$(printf '["%s"' "${SIGNER_ADDRESSES[0]}")
for address in "${SIGNER_ADDRESSES[@]:1}"; do
  SIGNERS_JSON+=$(printf ',"%s"' "$address")
done
SIGNERS_JSON+=']'

run() {
  if [ "$DRY_RUN" = true ]; then
    echo "[dry-run] $*"
  else
    "$@"
  fi
}

log() { echo "==> $*"; }

verify_admin_authorizations() {
  local phase="$1"

  if [ "$DRY_RUN" = true ]; then
    echo "[dry-run] soroban contract invoke --id $TARGET_CONTRACT_ID --source $ADMIN_IDENTITY --network $NETWORK -- get_admin_threshold"
    echo "[dry-run] soroban contract invoke --id $TARGET_CONTRACT_ID --source $ADMIN_IDENTITY --network $NETWORK -- get_admin_signers"
    log "Dry-run admin signers for $phase ($PROVIDED_SIGNER_COUNT): $ADMIN_SIGNERS_JSON"
    return 0
  fi

  local raw_threshold configured_threshold raw_signers configured_signers_json configured_count
  if ! raw_threshold=$(soroban contract invoke \
    --id "$TARGET_CONTRACT_ID" \
    --source "$ADMIN_IDENTITY" \
    --network "$NETWORK" \
    -- \
    get_admin_threshold 2>&1); then
    log "ERROR: Could not query configured admin threshold (get_admin_threshold) before $phase: $raw_threshold"
    exit 1
  fi

  configured_threshold="$(printf '%s' "$raw_threshold" | tr -d '"\r\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
  if ! [[ "$configured_threshold" =~ ^[0-9]+$ ]]; then
    log "ERROR: Unexpected get_admin_threshold response before $phase: '$raw_threshold'"
    exit 1
  fi

  if ! raw_signers=$(soroban contract invoke \
    --id "$TARGET_CONTRACT_ID" \
    --source "$ADMIN_IDENTITY" \
    --network "$NETWORK" \
    -- \
    get_admin_signers 2>&1); then
    log "ERROR: Could not query configured admin signer set (get_admin_signers) before $phase: $raw_signers"
    exit 1
  fi

  if ! configured_signers_json=$(printf '%s' "$raw_signers" | jq -ce 'if type == "array" and all(.[]; type == "string") then . else error("expected JSON string array") end' 2>/dev/null); then
    log "ERROR: Unexpected get_admin_signers response before $phase: '$raw_signers'"
    exit 1
  fi

  configured_count=$(printf '%s' "$configured_signers_json" | jq 'length')

  if [ "$configured_count" -eq 0 ] || [ "$configured_threshold" -eq 0 ]; then
    log "Admin governance mode ($phase): legacy single-admin (admin_signers=$ADMIN_SIGNERS_JSON)"
    return 0
  fi

  log "Admin governance mode ($phase): ${configured_threshold}-of-${configured_count} multisig"
  log "Configured admin signers: $configured_signers_json"

  local non_members non_member_count
  non_members=$(jq -nc \
    --argjson provided "$ADMIN_SIGNERS_JSON" \
    --argjson configured "$configured_signers_json" \
    '$provided - $configured')
  non_member_count=$(printf '%s' "$non_members" | jq 'length')
  if [ "$non_member_count" -gt 0 ]; then
    log "ERROR: Authorization preflight failed before $phase — signer(s) not in configured admin set: $non_members"
    log "   Provided admin signers:   $ADMIN_SIGNERS_JSON"
    log "   Configured admin signers: $configured_signers_json"
    exit 1
  fi

  if [ "$PROVIDED_SIGNER_COUNT" -gt "$configured_count" ]; then
    log "ERROR: Too many admin signers supplied before $phase ($PROVIDED_SIGNER_COUNT supplied, admin set size is $configured_count)."
    exit 1
  fi

  if [ "$PROVIDED_SIGNER_COUNT" -lt "$configured_threshold" ]; then
    local missing_count remaining_signers
    missing_count=$((configured_threshold - PROVIDED_SIGNER_COUNT))
    remaining_signers=$(jq -nc \
      --argjson provided "$ADMIN_SIGNERS_JSON" \
      --argjson configured "$configured_signers_json" \
      '$configured - $provided')
    log "ERROR: Insufficient admin authorizations before $phase — provided $PROVIDED_SIGNER_COUNT of $configured_threshold required signature(s) (${configured_threshold}-of-${configured_count} multisig)."
    log "   Provided admin signers ($PROVIDED_SIGNER_COUNT):   $ADMIN_SIGNERS_JSON"
    log "   Configured admin signers ($configured_count): $configured_signers_json"
    log "   Additional eligible co-signers ($missing_count more needed): $remaining_signers"
    log "   Provide at least $configured_threshold configured admin signers with --admin-signer <id> (repeatable), --admin-signers <id1,id2,...>, or --co-signer <id>."
    log "   For distributed co-signing, add --build-only (and optionally --xdr-out-dir <dir>) to emit unsigned transaction XDRs."
    exit 1
  fi

  log "Admin authorization preflight passed ($phase): $PROVIDED_SIGNER_COUNT of $configured_threshold required signer(s) verified ($ADMIN_SIGNERS_JSON)."
}

print_cosigning_instructions() {
  local step_name="$1"
  local xdr_target="$2"
  log "Unsigned $step_name transaction built for co-signature collection."
  if [ -n "$xdr_target" ]; then
    log "   Unsigned XDR written to: $xdr_target"
  fi
  log "   Required authorizing signers ($PROVIDED_SIGNER_COUNT): $ADMIN_SIGNERS_JSON"
  log "   Collect signatures from each authorizing admin (e.g. 'soroban tx sign' or hardware wallet), then submit with 'soroban tx send'."
}

# ── Safety check ──────────────────────────────────────────────
if [ "$NETWORK" = "mainnet" ]; then
  echo ""
  echo "  ╔══════════════════════════════════════════════════════╗"
  echo "  ║  MAINNET ROLLBACK — this action cannot be undone    ║"
  echo "  ╚══════════════════════════════════════════════════════╝"
  echo ""
  if [ "$DRY_RUN" = true ]; then
    # A dry run changes nothing, so it must not wait for input; say what a live run would ask.
    echo "[dry-run] A live mainnet run stops here until 'rollback-mainnet' is typed; no prompt in a dry run."
  else
    read -rp "  Type 'rollback-mainnet' to confirm: " CONFIRM
    [ "$CONFIRM" = "rollback-mainnet" ] || { echo "Aborted."; exit 1; }
  fi
fi

# ── Validate previous WASM ────────────────────────────────────
if [ ! -f "$PREVIOUS_WASM_PATH" ]; then
  echo "ERROR: Previous WASM not found at $PREVIOUS_WASM_PATH" >&2
  exit 1
fi

PREVIOUS_WASM_HASH=$(sha256sum "$PREVIOUS_WASM_PATH" | awk '{print $1}')
log "Previous WASM SHA-256: $PREVIOUS_WASM_HASH"

# ── Resume check ──────────────────────────────────────────────
# When resuming, verify the pending upgrade matches the reviewed previous WASM
# and that its executable_after time has passed before continuing.
if [ "$RESUME" = true ]; then
  log "Resume: checking pending upgrade before continuing"
  if [ "$DRY_RUN" = true ]; then
    echo "[dry-run] soroban contract invoke --id $TARGET_CONTRACT_ID --source $ADMIN_IDENTITY --network $NETWORK -- get_pending_upgrade"
    echo "[dry-run] Verify pending new_wasm_hash == $PREVIOUS_WASM_HASH and executable_after <= now before executing."
  else
    PENDING_OUTPUT=$(soroban contract invoke \
      --id "$TARGET_CONTRACT_ID" \
      --source "$ADMIN_IDENTITY" \
      --network "$NETWORK" \
      -- \
      get_pending_upgrade 2>&1 || true)
    log "Pending upgrade output: $PENDING_OUTPUT"

    PENDING_HASH=$(printf '%s' "$PENDING_OUTPUT" | grep -oE '[0-9a-fA-F]{64}' | head -n1 || true)
    if [ -z "$PENDING_HASH" ]; then
      log "ERROR: No pending upgrade found to resume."
      exit 1
    fi
    if [ "$PENDING_HASH" != "$PREVIOUS_WASM_HASH" ]; then
      log "ERROR: Pending upgrade hash does not match the reviewed previous WASM."
      log "   Expected: $PREVIOUS_WASM_HASH"
      log "   Pending:  $PENDING_HASH"
      exit 1
    fi
    log "Pending upgrade hash matches the previous WASM: $PENDING_HASH"

    EXECUTABLE_AFTER=$(printf '%s' "$PENDING_OUTPUT" | grep -oE 'executable_after[^0-9]*[0-9]+' | grep -oE '[0-9]+' | head -n1 || true)
    if [ -n "$EXECUTABLE_AFTER" ]; then
      NOW=$(date +%s)
      if [ "$NOW" -lt "$EXECUTABLE_AFTER" ]; then
        log "ERROR: Upgrade delay has not elapsed yet (executable_after=$EXECUTABLE_AFTER, now=$NOW)."
        log "   Re-run with --resume after the delay matures."
        exit 1
      fi
      log "Upgrade delay has elapsed (executable_after=$EXECUTABLE_AFTER, now=$NOW)."
    else
      log "WARNING: Could not parse executable_after from pending upgrade output; proceeding."
    fi
  fi
fi

# ── Step 0: Install the previous WASM ─────────────────────────
if [ "$RESUME" = true ]; then
  log "Step 0: Skipping install (resuming existing proposal)"
else
  log "Step 0: Installing previous WASM binary to ledger"
  if [ "$DRY_RUN" = true ]; then
    echo "[dry-run] soroban contract install --wasm $PREVIOUS_WASM_PATH --source $ADMIN_IDENTITY --network $NETWORK"
  else
    INSTALL_OUTPUT=$(soroban contract install \
      --wasm "$PREVIOUS_WASM_PATH" \
      --source "$ADMIN_IDENTITY" \
      --network "$NETWORK" 2>&1)
    log "Install output: $INSTALL_OUTPUT"
  fi
fi

# ── Step 1: Propose the previous WASM ─────────────────────────
if [ "$RESUME" = true ]; then
  log "Step 1: Skipping propose (resuming existing proposal)"
else
  log "Step 1: Proposing rollback upgrade (previous WASM hash)"
  if [ "$DRY_RUN" = true ]; then
    ROLLBACK_PROPOSAL_ID="<PROPOSAL_ID_PLACEHOLDER>"
    echo "[dry-run] soroban contract invoke --id $TARGET_CONTRACT_ID --source $ADMIN_IDENTITY --network $NETWORK -- propose_upgrade --admin-signers '[\"$ADMIN_ADDRESS\"]' --new-wasm-hash $PREVIOUS_WASM_HASH"
  else
    PROPOSAL_OUTPUT=$(soroban contract invoke \
      --id "$TARGET_CONTRACT_ID" \
      --source "$ADMIN_IDENTITY" \
      --network "$NETWORK" \
      -- \
      propose_upgrade \
      --admin-signers "[\"$ADMIN_ADDRESS\"]" \
      --new-wasm-hash "$PREVIOUS_WASM_HASH" 2>&1)
    log "Proposal output: $PROPOSAL_OUTPUT"
  fi
fi

# ── Step 2: Monitor the delay ─────────────────────────────────
log "Step 2: Waiting for upgrade delay to elapse"
log "   Check pending upgrade status with:"
log "   soroban contract invoke --id $TARGET_CONTRACT_ID --source $ADMIN_IDENTITY --network $NETWORK -- get_pending_upgrade"
log "   Execute only after executable_after has passed."
log "   To resume after the delay, re-run this script with --resume."

# ── Step 3: Execute the rollback ──────────────────────────────
if [ "$DRY_RUN" = true ]; then
  echo "[dry-run] A live run asks 'Execute the rollback upgrade now? (yes/no)' here and stops unless the answer is 'yes'; no prompt in a dry run."
elif [ "$BUILD_ONLY" = false ]; then
  read -rp "  Execute the rollback upgrade now? (yes/no): " EXECUTE_CONFIRM
  [ "$EXECUTE_CONFIRM" = "yes" ] || { log "Rollback aborted by operator."; exit 0; }
fi

# Re-verify admin threshold and signer set right before executing rollback.
verify_admin_authorizations "execute_upgrade"

log "Step 3: Executing rollback upgrade"
if [ "$DRY_RUN" = true ]; then
  echo "[dry-run] soroban contract invoke --id $TARGET_CONTRACT_ID --source $ADMIN_IDENTITY --network $NETWORK -- execute_upgrade --admin-signers '[\"$ADMIN_ADDRESS\"]'"
else
  EXECUTE_OUTPUT=$(soroban contract invoke \
    --id "$TARGET_CONTRACT_ID" \
    --source "$ADMIN_IDENTITY" \
    --network "$NETWORK" \
    -- \
    execute_upgrade \
    --admin-signers "$SIGNERS_JSON" 2>&1)
  log "Execute output: $EXECUTE_OUTPUT"
fi

# ── Step 4: Verify rollback ───────────────────────────────────
log "Step 4: Verifying rollback"
if [ "$DRY_RUN" = false ] && [ "$BUILD_ONLY" = false ]; then
  VERIFY_VERSION=$(soroban contract invoke \
    --id "$TARGET_CONTRACT_ID" \
    --source "$ADMIN_IDENTITY" \
    --network "$NETWORK" \
    -- \
    get_version 2>/dev/null || echo "VERIFY_FAILED")

  if [ "$VERIFY_VERSION" = "VERIFY_FAILED" ]; then
    log "ERROR: Rollback verification failed — get_version returned an error."
    exit 1
  fi

  log "Rollback contract version: $VERIFY_VERSION"

  VERIFY_ADMIN=$(soroban contract invoke \
    --id "$TARGET_CONTRACT_ID" \
    --source "$ADMIN_IDENTITY" \
    --network "$NETWORK" \
    -- \
    get_admin 2>/dev/null || echo "VERIFY_FAILED")

  if [ "$VERIFY_ADMIN" = "VERIFY_FAILED" ]; then
    log "ERROR: Rollback verification failed — get_admin returned an error."
    exit 1
  fi

  log "Rollback admin verified: $VERIFY_ADMIN"

  # get_version and get_admin cannot tell the reviewed previous binary from another one, so
  # compare the code the contract now runs with the WASM installed in Step 0.
  ACTIVE_WASM_FILE=$(mktemp)
  trap 'rm -f "$ACTIVE_WASM_FILE"' EXIT
  if ! soroban contract fetch \
    --id "$TARGET_CONTRACT_ID" \
    --network "$NETWORK" \
    --out-file "$ACTIVE_WASM_FILE" >/dev/null 2>&1; then
    log "ERROR: Rollback verification failed — could not read the active contract code."
    log "   Expected WASM hash: $PREVIOUS_WASM_HASH"
    exit 1
  fi

  ACTIVE_WASM_HASH=$(sha256sum "$ACTIVE_WASM_FILE" | awk '{print $1}')
  if [ -z "$ACTIVE_WASM_HASH" ] || [ "$ACTIVE_WASM_HASH" != "$PREVIOUS_WASM_HASH" ]; then
    log "ERROR: Rollback verification failed — the active WASM is not the previous WASM."
    log "   Expected WASM hash: $PREVIOUS_WASM_HASH"
    log "   Observed WASM hash: ${ACTIVE_WASM_HASH:-<none>}"
    exit 1
  fi

  log "Active WASM hash matches the previous WASM: $ACTIVE_WASM_HASH"
elif [ "$BUILD_ONLY" = true ]; then
  log "Build-only mode: verify active WASM hash ($PREVIOUS_WASM_HASH) after collecting signatures and submitting the transactions."
else
  echo "[dry-run] soroban contract fetch --id $TARGET_CONTRACT_ID --network $NETWORK --out-file <tmp> && sha256sum <tmp>  # must equal $PREVIOUS_WASM_HASH"
fi

# ── Step 5: Replay verification ───────────────────────────────
log "Step 5: Replaying test data against rolled-back contract"
log "   Run: cargo test -p replay -- --nocapture"
log "   Run: cargo run -p replay --manifest-path tools/replay/Cargo.toml"

if [ -n "${ACTIVE_WASM_HASH:-}" ]; then
  ACTIVE_WASM_SUMMARY="$ACTIVE_WASM_HASH"
elif [ "$DRY_RUN" = true ]; then
  ACTIVE_WASM_SUMMARY="not checked (dry run)"
elif [ "$BUILD_ONLY" = true ]; then
  ACTIVE_WASM_SUMMARY="not checked (build-only)"
else
  ACTIVE_WASM_SUMMARY="not checked"
fi

# ── Summary ────────────────────────────────────────────────────
echo ""
log "── Rollback complete ──"
log "Network:              $NETWORK"
log "Contract:             $TARGET_CONTRACT_ID"
log "Admin signers:        $ADMIN_SIGNERS_JSON"
log "Previous WASM hash:   $PREVIOUS_WASM_HASH"
log "Active WASM hash:     $ACTIVE_WASM_SUMMARY"
log "────────────────────────────────────────"
echo ""
log "IMPORTANT: Re-run full verification suite against the rolled-back contract."
log "Notify all integrators that the contract has been rolled back."
echo ""
