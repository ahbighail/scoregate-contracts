#!/usr/bin/env bash
# --- usage ---
# Build, optimize, deploy and initialize the ScoreGate score contract.
#
# Usage:
#   ./deploy.sh [options] <network> <admin-identity> <service-address>
#
# Options:
#   --dry-run          Print the commands that would be executed without running them.
#   --check-toolchain  Validate the reviewed manifest and local tool versions, then exit.
#   --manifest <path>  Override the default reviewed manifest path for <network>.
#   --help             Show this help message.
#
# Arguments:
#   network           reviewed deployment manifest selector (e.g. testnet, futurenet, mainnet)
#   admin-identity    stellar/soroban CLI identity used to deploy and initialize
#   service-address   Stellar public key authorised to call submit_score
#
# See docs/network-matrix.md for the supported deployment profiles and
# failure modes.
# --- end usage ---

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=deploy/validate_manifest.sh
source "$SCRIPT_DIR/deploy/validate_manifest.sh"

print_usage() {
  # Extract the usage block delimited by the marker comments in the header.
  # The markers are validated first so a broken header fails loudly (non-zero
  # exit, clear error) instead of leaking shell source into --help output or
  # silently truncating the usage text.
  grep -q '^# --- usage ---$' "$0" || {
    echo "ERROR: $0 is missing the '# --- usage ---' marker." >&2
    return 1
  }
  grep -q '^# --- end usage ---$' "$0" || {
    echo "ERROR: $0 is missing the '# --- end usage ---' marker." >&2
    return 1
  }
  awk '
    /^# --- usage ---$/     { in_usage = 1; next }
    /^# --- end usage ---$/ { in_usage = 0; next }
    in_usage                { sub(/^# ?/, ""); print }
  ' "$0"
}

DRY_RUN=false
CHECK_TOOLCHAIN_ONLY=false
MANIFEST_OVERRIDE=""
CANARY=false
CANARY_KEYS=false
POSITIONAL=()
SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    --check-toolchain)
      CHECK_TOOLCHAIN_ONLY=true
      shift
      ;;
    --manifest)
      [ "$#" -ge 2 ] || { echo "ERROR: --manifest requires a path." >&2; exit 1; }
      MANIFEST_OVERRIDE="$2"
      shift 2
      ;;
    --canary-keys)
      CANARY_KEYS=true
      shift
      ;;
    --help)
      print_usage
      exit 0
      ;;
    --canary)
      CANARY=true
      shift
      ;;
    *)
      POSITIONAL+=("$1")
      shift
      ;;
  esac
done
set -- "${POSITIONAL[@]+"${POSITIONAL[@]}"}"

NETWORK_SELECTOR="${1:-testnet}"
ADMIN_IDENTITY="${2:-deployer}"
SERVICE_ADDRESS="${3:-}"
if [ "$CHECK_TOOLCHAIN_ONLY" = false ] && [ -z "$SERVICE_ADDRESS" ]; then
  echo "ERROR: service-address argument is required." >&2
  exit 1
fi

MANIFEST_PATH="${MANIFEST_OVERRIDE:-"$SCRIPT_DIR/deploy/manifests/$NETWORK_SELECTOR.env"}"
EXPECTED_RUST_VERSION=""
EXPECTED_STELLAR_CLI_VERSION=""
NETWORK_ALIAS=""
NETWORK_PASSPHRASE=""
RPC_URL=""
REQUIRE_MAINNET_CONFIRMATION=""
CLI_BIN=""
CLI_LABEL=""
CARGO_BIN="cargo"
WASM_PATH="target/wasm32-unknown-unknown/release/scoregate_score.wasm"
OPTIMIZED_WASM_PATH="target/wasm32-unknown-unknown/release/scoregate_score.optimized.wasm"

# ── Helpers ───────────────────────────────────────────────────────────────────

run() {
  if [ "$DRY_RUN" = true ]; then
    echo "[dry-run] $*"
  else
    "$@"
  fi
}

log() { echo "==> $*"; }

die() {
  echo "ERROR: $*" >&2
  exit 1
}

trim() {
  local value="$1"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  printf '%s' "$value"
}

strip_quotes() {
  local value="$1"
  if [ "${value#\"}" != "$value" ] && [ "${value%\"}" != "$value" ]; then
    value="${value#\"}"
    value="${value%\"}"
  fi
  printf '%s' "$value"
}

# Validate a deployed contract identifier. The CLI may emit status diagnostics
# on stderr; only a single, well-formed contract ID on stdout is accepted.
validate_contract_id() {
  local raw="$1"
  local trimmed line count=0 candidate=""
  trimmed="$(trim "$raw")"
  if [ -z "$trimmed" ]; then
    echo "ERROR: deployment did not return a contract identifier." >&2
    echo "Raw deployment output:" >&2
    printf '%s\n' "$raw" >&2
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    line="$(trim "$line")"
    [ -z "$line" ] && continue
    count=$((count + 1))
    candidate="$line"
  done <<< "$trimmed"
  if [ "$count" -ne 1 ]; then
    echo "ERROR: deployment returned multiple contract identifiers; refusing to continue." >&2
    echo "Raw deployment output:" >&2
    printf '%s\n' "$raw" >&2
    return 1
  fi
  if ! printf '%s' "$candidate" | grep -Eq '^C[A-Z2-7]{55}$'; then
    echo "ERROR: deployment returned a malformed contract identifier: $candidate" >&2
    echo "Raw deployment output:" >&2
    printf '%s\n' "$raw" >&2
    return 1
  fi
  printf '%s' "$candidate"
}

load_manifest() {
  [ -f "$MANIFEST_PATH" ] || die "deployment manifest not found: $MANIFEST_PATH"

  # Parse into a private context so values inherited from the launching
  # environment (e.g. SCHEMA_VERSION) can never satisfy manifest checks.
  local parsed_schema_version=""
  local parsed_network_alias=""
  local parsed_network_passphrase=""
  local parsed_rpc_url=""
  local parsed_require_mainnet_confirmation=""
  local parsed_expected_stellar_cli_version=""

  local line key value line_no=0
  while IFS= read -r line || [ -n "$line" ]; do
    line_no=$((line_no + 1))
    line="$(trim "$line")"
    [ -z "$line" ] && continue
    case "$line" in
      \#*) continue ;;
    esac

    case "$line" in
      *=*) ;;
      *) die "invalid manifest entry at $MANIFEST_PATH:$line_no: expected KEY=VALUE" ;;
    esac

    key="$(trim "${line%%=*}")"
    value="$(trim "${line#*=}")"
    value="$(strip_quotes "$value")"

    case "$seen_entries" in
      *"|${key}:"*)
        first_line="${seen_entries#*|${key}:}"
        first_line="${first_line%%|*}"
        die "duplicate manifest key '$key' in $MANIFEST_PATH: first declared on line $first_line, repeated on line $line_no"
        ;;
    esac
    seen_entries="${seen_entries}|${key}:${line_no}|"

    case "$key" in
      SCHEMA_VERSION) parsed_schema_version="$value" ;;
      NETWORK_ALIAS) parsed_network_alias="$value" ;;
      NETWORK_PASSPHRASE) parsed_network_passphrase="$value" ;;
      RPC_URL) parsed_rpc_url="$value" ;;
      REQUIRE_MAINNET_CONFIRMATION) parsed_require_mainnet_confirmation="$value" ;;
      EXPECTED_STELLAR_CLI_VERSION) parsed_expected_stellar_cli_version="$value" ;;
      *)
        die "unexpected manifest key '$key' in $MANIFEST_PATH; reviewed manifests must not carry secrets or undeclared fields"
        ;;
    esac
  done < "$MANIFEST_PATH"

  [ -n "$parsed_schema_version" ] || die "manifest missing SCHEMA_VERSION: $MANIFEST_PATH"
  [ "$parsed_schema_version" = "1" ] || die "manifest schema_version must be 1 in $MANIFEST_PATH"
  [ -n "$parsed_network_alias" ] || die "manifest missing NETWORK_ALIAS: $MANIFEST_PATH"
  [ -n "$parsed_network_passphrase" ] || die "manifest missing NETWORK_PASSPHRASE: $MANIFEST_PATH"
  [ -n "$parsed_rpc_url" ] || die "manifest missing RPC_URL: $MANIFEST_PATH"
  manifest_is_valid_network_passphrase "$parsed_network_passphrase" || die "manifest NETWORK_PASSPHRASE must be a non-empty single-line value: $MANIFEST_PATH"
  manifest_is_valid_rpc_url "$parsed_rpc_url" || die "manifest RPC_URL must be an HTTPS URL: $MANIFEST_PATH"
  [ -n "$parsed_require_mainnet_confirmation" ] || die "manifest missing REQUIRE_MAINNET_CONFIRMATION: $MANIFEST_PATH"
  [ -n "$parsed_expected_stellar_cli_version" ] || die "manifest missing EXPECTED_STELLAR_CLI_VERSION: $MANIFEST_PATH"

  case "$parsed_require_mainnet_confirmation" in
    true|false) ;;
    *) die "REQUIRE_MAINNET_CONFIRMATION must be true or false in $MANIFEST_PATH" ;;
  esac

  SCHEMA_VERSION="$parsed_schema_version"
  NETWORK_ALIAS="$parsed_network_alias"
  NETWORK_PASSPHRASE="$parsed_network_passphrase"
  RPC_URL="$parsed_rpc_url"
  REQUIRE_MAINNET_CONFIRMATION="$parsed_require_mainnet_confirmation"
  EXPECTED_STELLAR_CLI_VERSION="$parsed_expected_stellar_cli_version"
}

load_expected_rust_version() {
  EXPECTED_RUST_VERSION="$(sed -n 's/^[[:space:]]*channel[[:space:]]*=[[:space:]]*\"\([^\"]*\)\".*/\1/p' "$SCRIPT_DIR/rust-toolchain.toml" | head -n 1)"
  [ -n "$EXPECTED_RUST_VERSION" ] || die "failed to read pinned Rust toolchain from rust-toolchain.toml"
}

detect_cli() {
  if command -v stellar >/dev/null 2>&1; then
    CLI_BIN="stellar"
    CLI_LABEL="Stellar CLI"
    return
  fi
  if command -v soroban >/dev/null 2>&1; then
    CLI_BIN="soroban"
    CLI_LABEL="Soroban CLI"
    return
  fi
  if [ "$DRY_RUN" = true ]; then
    # Dry runs only print reviewed commands; use the current CLI name without
    # requiring the binary to be installed on the CI runner.
    CLI_BIN="stellar"
    CLI_LABEL="Stellar CLI"
    return
  fi
  die "neither 'stellar' nor 'soroban' was found in PATH"
}

# extract_semver <tool-name> <raw-banner>
#
# Extract the semantic version token reported by the actual tool, retaining
# any prerelease/build suffix (e.g. "1.2.3-beta.1+build.5").
#
# Matching policy (see check_toolchain_versions):
#   * The version token must be the one attached to the tool's own name in the
#     banner (e.g. "rustc 1.80.0 (...)" or "stellar 21.0.0 (...)"); unrelated
#     numbers printed elsewhere in the banner are ignored.
#   * Only an exact stable release matches the reviewed manifest version.
#     Prerelease and build-metadata suffixes are retained and therefore fail
#     the equality check against a stable reviewed version (e.g. "1.80.0-beta.1"
#     does not satisfy "1.80.0").
extract_semver() {
  local tool="$1"
  local raw="$2"
  local version
  version="$(printf '%s\n' "$raw" \
    | grep -Eio "(^|[^[:alnum:]_-])${tool}[[:space:]]+v?[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.-]+)?" \
    | head -n 1 \
    | grep -Eo 'v?[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.-]+)?' \
    | sed 's/^v//' || true)"
  [ -n "$version" ] || die "could not parse a semantic version for '$tool' from: $raw"
  printf '%s' "$version"
}

check_toolchain_versions() {
  load_expected_rust_version
  detect_cli

  local rust_raw rust_actual cli_raw cli_actual cargo_raw
  rust_raw="$(rustc --version 2>/dev/null || true)"
  cargo_raw="$(cargo --version 2>/dev/null || true)"
  [ -n "$rust_raw" ] || die "rustc is not installed. Install Rust $EXPECTED_RUST_VERSION with: rustup toolchain install $EXPECTED_RUST_VERSION"
  [ -n "$cargo_raw" ] || die "cargo is not installed. Install Rust $EXPECTED_RUST_VERSION with: rustup toolchain install $EXPECTED_RUST_VERSION"
  rust_actual="$(extract_semver rustc "$rust_raw")"
  if [ "$rust_actual" != "$EXPECTED_RUST_VERSION" ]; then
    echo "Toolchain drift detected for Rust." >&2
    echo "  Expected: $EXPECTED_RUST_VERSION" >&2
    echo "  Actual:   $rust_actual" >&2
    echo "  Upgrade:  rustup toolchain install $EXPECTED_RUST_VERSION && rustup override set $EXPECTED_RUST_VERSION" >&2
    exit 1
  fi

  if [ "$DRY_RUN" = true ]; then
    log "Dry run: reviewed CLI target is $CLI_BIN $EXPECTED_STELLAR_CLI_VERSION"
    return
  fi

  cli_raw="$("$CLI_BIN" --version 2>/dev/null || true)"
  [ -n "$cli_raw" ] || die "$CLI_LABEL is not installed. Install version $EXPECTED_STELLAR_CLI_VERSION before deploying."
  cli_actual="$(extract_semver "$CLI_BIN" "$cli_raw")"
  if [ "$cli_actual" != "$EXPECTED_STELLAR_CLI_VERSION" ]; then
    echo "Toolchain drift detected for $CLI_LABEL." >&2
    echo "  Expected: $EXPECTED_STELLAR_CLI_VERSION" >&2
    echo "  Actual:   $cli_actual" >&2
    echo "  Upgrade:  install the reviewed $CLI_LABEL version $EXPECTED_STELLAR_CLI_VERSION, then re-run deploy.sh" >&2
    exit 1
  fi

  log "Reviewed toolchain OK: rustc $rust_actual, $CLI_BIN $cli_actual"
}

# ── Validate inputs ───────────────────────────────────────────────────────────

load_manifest
load_expected_rust_version
check_toolchain_versions

if [ "$NETWORK_ALIAS" != "$NETWORK_SELECTOR" ]; then
  die "manifest/network mismatch: selector '$NETWORK_SELECTOR' does not match NETWORK_ALIAS '$NETWORK_ALIAS' in $MANIFEST_PATH"
fi

log "Using manifest: $MANIFEST_PATH"
log "Network alias: $NETWORK_ALIAS"
log "RPC URL: $RPC_URL"

if [ "$CHECK_TOOLCHAIN_ONLY" = true ]; then
  log "Manifest validated and toolchain drift check passed."
  exit 0
fi

if [ "$REQUIRE_MAINNET_CONFIRMATION" = "true" ]; then
  echo ""
  echo "  ╔══════════════════════════════════════════════════════╗"
  echo "  ║  MAINNET DEPLOYMENT — this action cannot be undone  ║"
  echo "  ╚══════════════════════════════════════════════════════╝"
  echo ""
  read -rp "  Type 'deploy-mainnet' to confirm: " CONFIRM
  [ "$CONFIRM" = "deploy-mainnet" ] || { echo "Aborted."; exit 1; }
fi

# ── Build ─────────────────────────────────────────────────────────────────────

log "Building contract (wasm32-unknown-unknown, release)"
run "$CARGO_BIN" build --target wasm32-unknown-unknown --release -p scoregate-score

log "Optimizing wasm"
run "$CLI_BIN" contract optimize --wasm "$WASM_PATH"

# ── Deploy ────────────────────────────────────────────────────────────────────

log "Deploying to $NETWORK_ALIAS"
if [ "$DRY_RUN" = true ]; then
  CONTRACT_ID="<CONTRACT_ID_PLACEHOLDER>"
  echo "[dry-run] $CLI_BIN contract deploy --wasm $OPTIMIZED_WASM_PATH --source $ADMIN_IDENTITY --rpc-url $RPC_URL --network-passphrase $NETWORK_PASSPHRASE"
else
  if ! CONTRACT_ID=$("$CLI_BIN" contract deploy \
    --wasm "$OPTIMIZED_WASM_PATH" \
    --source "$ADMIN_IDENTITY" \
    --rpc-url "$RPC_URL" \
    --network-passphrase "$NETWORK_PASSPHRASE" 2>&1); then
    echo "$CONTRACT_ID" >&2
    case "$CONTRACT_ID" in
      *connection\ refused*|*dns\ error*|*request\ failed*)
        die "RPC endpoint appears unavailable."
        ;;
      *) die "Deployment failed." ;;
    esac
  fi
fi

[ -n "$CONTRACT_ID" ] || die "Deployment returned an empty contract id."
log "Deployment transaction returned contract id: $CONTRACT_ID"

# ── Initialize ────────────────────────────────────────────────────────────────

if [ "$DRY_RUN" = true ]; then
  ADMIN_ADDRESS="<ADMIN_ADDRESS>"
else
  ADMIN_ADDRESS=$("$CLI_BIN" keys address "$ADMIN_IDENTITY" 2>/dev/null || echo "<ADMIN_ADDRESS>")
fi

log "Initializing contract (admin=$ADMIN_ADDRESS, service=$SERVICE_ADDRESS)"
if ! INIT_OUTPUT=$(run "$CLI_BIN" contract invoke \
  --id "$CONTRACT_ID" \
  --source "$ADMIN_IDENTITY" \
  --rpc-url "$RPC_URL" \
  --network-passphrase "$NETWORK_PASSPHRASE" \
  -- \
  initialize \
  --admin "$ADMIN_ADDRESS" \
  --service "$SERVICE_ADDRESS" 2>&1); then
  echo "$INIT_OUTPUT" >&2
  echo "Contract id: $CONTRACT_ID" >&2
  case "$INIT_OUTPUT" in
    *timed\ out*|*timeout*)
      die "Initialization timed out; deployment state is unconfirmed."
      ;;
    *tx_bad_seq*|*bad\ sequence*)
      die "Sequence number rejected during initialization."
      ;;
    *) die "Initialization failed; do not treat this deployment as successful." ;;
  esac
fi

# ── Verify ────────────────────────────────────────────────────────────────────

log "Verifying deployment"
if [ "$DRY_RUN" = false ]; then
  STORED_ADMIN=$("$CLI_BIN" contract invoke \
    --id "$CONTRACT_ID" \
    --source "$ADMIN_IDENTITY" \
    --rpc-url "$RPC_URL" \
    --network-passphrase "$NETWORK_PASSPHRASE" \
    -- \
    get_admin) || {
      echo "Contract id: $CONTRACT_ID" >&2
      die "Post-deployment verification failed."
    }

  log "Admin verified on-chain: $STORED_ADMIN"

  CONTRACT_VERSION=$("$CLI_BIN" contract invoke \
    --id "$CONTRACT_ID" \
    --source "$ADMIN_IDENTITY" \
    --rpc-url "$RPC_URL" \
    --network-passphrase "$NETWORK_PASSPHRASE" \
    -- \
    get_version) || {
      echo "Contract id: $CONTRACT_ID" >&2
      die "Deployment verification could not read the contract version."
    }

  log "Contract version: $CONTRACT_VERSION"

  # ── Canary checks (testnet only) ──────────────────────────────────────────
  if [ "$CANARY" = true ] && [ "$NETWORK_SELECTOR" = "testnet" ]; then
    log "Running canary checks for post-incident reconciliation (#631)..."

    CANARY_IDENTITY="$ADMIN_IDENTITY"
    if [ "$CANARY_KEYS" = true ]; then
      # Use alternate signing identity for canary checks if provided
      CANARY_IDENTITY="canary-signer"
    fi

    CANARY_FAILED=false

    # Check supported interfaces
    for cap in checksum snapshot freeze export_score reconcile; do
      if RESULT=$("$CLI_BIN" contract invoke \
        --id "$CONTRACT_ID" \
        --source "$CANARY_IDENTITY" \
        --rpc-url "$RPC_URL" \
        --network-passphrase "$NETWORK_PASSPHRASE" \
        -- \
        supports_interface \
        --capability "\"$cap\"" 2>&1); then
        if echo "$RESULT" | grep -q "true"; then
          log "  ✅ Interface '$cap' supported"
        else
          log "  ⚠ Interface '$cap' not supported"
          CANARY_FAILED=true
        fi
      else
        log "  ❌ Interface check '$cap' failed: $RESULT"
        CANARY_FAILED=true
      fi
    done

    # Verify freeze/unfreeze cycle
    log "  Testing freeze/unfreeze cycle..."
    if FREEZE_OUTPUT=$("$CLI_BIN" contract invoke \
      --id "$CONTRACT_ID" \
      --source "$CANARY_IDENTITY" \
      --rpc-url "$RPC_URL" \
      --network-passphrase "$NETWORK_PASSPHRASE" \
      -- \
      freeze_contract \
      --admin_signers "[\"$ADMIN_ADDRESS\"]" 2>&1); then
      log "  ✅ freeze_contract OK"
    else
      log "  ❌ freeze_contract failed: $FREEZE_OUTPUT"
      CANARY_FAILED=true
    fi

    if UNFREEZE_OUTPUT=$("$CLI_BIN" contract invoke \
      --id "$CONTRACT_ID" \
      --source "$CANARY_IDENTITY" \
      --rpc-url "$RPC_URL" \
      --network-passphrase "$NETWORK_PASSPHRASE" \
      -- \
      unfreeze_contract \
      --admin_signers "[\"$ADMIN_ADDRESS\"]" 2>&1); then
      log "  ✅ unfreeze_contract OK"
    else
      log "  ❌ unfreeze_contract failed: $UNFREEZE_OUTPUT"
      CANARY_FAILED=true
    fi

    if [ "$CANARY_FAILED" = true ]; then
      die "Canary checks failed; deployment not verified."
    fi

    log "Canary checks complete."
  fi
fi

# ── Summary ───────────────────────────────────────────────────────────────────

echo ""
echo "  ── Deployment complete ──────────────────────────────────"
echo "  Network:    $NETWORK_ALIAS"
echo "  RPC URL:    $RPC_URL"
echo "  Contract:   $CONTRACT_ID"
echo "  Admin:      $ADMIN_ADDRESS"
echo "  Service:    $SERVICE_ADDRESS"
echo "  ─────────────────────────────────────────────────────────"
echo ""
echo "  Save CONTRACT_ID=$CONTRACT_ID in your environment and in"
echo "  the api repo's .env before routing submit_score calls."
echo ""
