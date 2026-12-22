#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

assert_eq() {
  local expected="$1" actual="$2" msg="$3"
  if [ "$expected" != "$actual" ]; then
    echo "FAIL: $msg (expected '$expected', got '$actual')" >&2
    exit 1
  fi
}

assert_contains() {
  local file="$1" needle="$2"
  if ! grep -Fq -- "$needle" "$file"; then
    echo "FAIL: expected '$needle' in $file" >&2
    cat "$file" >&2
    exit 1
  fi
}

setup_sandbox() {
  local scenario="$1"
  local sandbox="$TMP_DIR/$scenario"
  local mock_bin="$sandbox/bin"

  mkdir -p "$sandbox/scripts" "$sandbox/target/wasm32-unknown-unknown/release" "$mock_bin"
  cp "$ROOT_DIR/scripts/canary-deploy.sh" "$sandbox/scripts/canary-deploy.sh"
  chmod +x "$sandbox/scripts/canary-deploy.sh"

  # Create dummy WASM files so sha256sum succeeds.
  printf 'dummy-wasm-%s' "$scenario" > "$sandbox/target/wasm32-unknown-unknown/release/scoregate_score.wasm"
  printf 'dummy-opt-wasm-%s' "$scenario" > "$sandbox/target/wasm32-unknown-unknown/release/scoregate_score.optimized.wasm"

  cat > "$mock_bin/cargo" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$mock_bin/cargo"

  cat > "$mock_bin/soroban" <<EOF
#!/usr/bin/env bash
set -euo pipefail
scenario="${scenario}"
cmd="\$1"
shift

if [ "\$cmd" = "keys" ] && [ "\${1:-}" = "address" ]; then
  echo "GADMINCANARY0000000000000000000000000000000000000000000001"
  exit 0
fi

if [ "\$cmd" = "contract" ] && [ "\${1:-}" = "optimize" ]; then
  exit 0
fi

if [ "\$cmd" = "contract" ] && [ "\${1:-}" = "deploy" ]; then
  case "\$scenario" in
    fail-init) echo "CCANDIDATEFAILINIT00000000000000000000000000000000000002" ;;
    fail-version) echo "CCANDIDATEFAILVER000000000000000000000000000000000000003" ;;
    fail-score) echo "CCANDIDATEFAILSCORE0000000000000000000000000000000000004" ;;
    success) echo "CNEWVERIFIEDCANARY00000000000000000000000000000000000005" ;;
    *) echo "CUNKNOWN" ;;
  esac
  exit 0
fi

if [ "\$cmd" = "contract" ] && [ "\${1:-}" = "invoke" ]; then
  action=""
  for arg in "\$@"; do
    case "\$arg" in
      initialize|get_admin|get_version|submit_score|get_score) action="\$arg" ;;
    esac
  done

  case "\$scenario:\$action" in
    fail-init:initialize)
      echo "error: contract initialization failed" >&2
      exit 1
      ;;
    fail-version:get_version)
      echo "error: version probe failed" >&2
      exit 1
      ;;
    fail-score:get_score)
      echo "error: score not found" >&2
      exit 1
      ;;
    *:initialize)
      exit 0
      ;;
    *:get_admin)
      echo "GADMINCANARY0000000000000000000000000000000000000000000001"
      exit 0
      ;;
    *:get_version)
      echo "5"
      exit 0
      ;;
    *:submit_score)
      echo "ok"
      exit 0
      ;;
    *:get_score)
      echo '{"score":50}'
      exit 0
      ;;
  esac
fi

echo "unexpected mock soroban call: \$cmd \$*" >&2
exit 1
EOF
  chmod +x "$mock_bin/soroban"

  echo "$sandbox"
}

PREV_ID="CPREVIOUSVERIFIEDCANARY0000000000000000000000000000000001"

# 1. Failed initialization leaves previous verified canary ID untouched
sandbox=$(setup_sandbox "fail-init")
printf '%s\n' "$PREV_ID" > "$sandbox/.canary-TESTNET.cid"

set +e
PATH="$sandbox/bin:$PATH" bash "$sandbox/scripts/canary-deploy.sh" testnet admin-id GSERVICE > "$sandbox/run.out" 2>&1
rc=$?
set -e

assert_eq "1" "$rc" "failed initialization must exit 1"
assert_eq "$PREV_ID" "$(cat "$sandbox/.canary-TESTNET.cid")" "previous verified canary ID must remain after failed initialization"
assert_eq "CCANDIDATEFAILINIT00000000000000000000000000000000000002" "$(cat "$sandbox/.canary-TESTNET.cid.candidate")" "candidate ID should be recorded separately"
assert_contains "$sandbox/.canary-TESTNET.log" "Canary candidate contract deployed: CCANDIDATEFAILINIT00000000000000000000000000000000000002"
assert_contains "$sandbox/.canary-TESTNET.log" "Canary initialization failed"

# 2. Failed version check leaves previous verified canary ID untouched
sandbox=$(setup_sandbox "fail-version")
printf '%s\n' "$PREV_ID" > "$sandbox/.canary-TESTNET.cid"

set +e
PATH="$sandbox/bin:$PATH" bash "$sandbox/scripts/canary-deploy.sh" testnet admin-id GSERVICE > "$sandbox/run.out" 2>&1
rc=$?
set -e

assert_eq "1" "$rc" "failed version check must exit 1"
assert_eq "$PREV_ID" "$(cat "$sandbox/.canary-TESTNET.cid")" "previous verified canary ID must remain after failed version check"
assert_contains "$sandbox/.canary-TESTNET.log" "get_version returned"

# 3. Failed score round trip leaves previous verified canary ID untouched
sandbox=$(setup_sandbox "fail-score")
printf '%s\n' "$PREV_ID" > "$sandbox/.canary-TESTNET.cid"

set +e
PATH="$sandbox/bin:$PATH" bash "$sandbox/scripts/canary-deploy.sh" testnet admin-id GSERVICE > "$sandbox/run.out" 2>&1
rc=$?
set -e

assert_eq "1" "$rc" "failed score verification must exit 1"
assert_eq "$PREV_ID" "$(cat "$sandbox/.canary-TESTNET.cid")" "previous verified canary ID must remain after failed score check"

# 4. Successful run promotes new canary ID atomically and logs deployment
sandbox=$(setup_sandbox "success")
printf '%s\n' "$PREV_ID" > "$sandbox/.canary-TESTNET.cid"

PATH="$sandbox/bin:$PATH" bash "$sandbox/scripts/canary-deploy.sh" testnet admin-id GSERVICE > "$sandbox/run.out" 2>&1

assert_eq "CNEWVERIFIEDCANARY00000000000000000000000000000000000005" "$(cat "$sandbox/.canary-TESTNET.cid")" "successful run must promote new verified canary ID"
if [ -f "$sandbox/.canary-TESTNET.cid.candidate" ]; then
  echo "FAIL: candidate file should be removed after promotion" >&2
  exit 1
fi
assert_contains "$sandbox/.canary-TESTNET.log" "Canary candidate verified and atomically promoted"
assert_contains "$sandbox/.canary-TESTNET.log" "Canary ID:  CNEWVERIFIEDCANARY00000000000000000000000000000000000005"

echo "canary-deploy.sh verification and promotion tests passed"
