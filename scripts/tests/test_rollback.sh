#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

WASM_FILE="$TMP_DIR/previous.wasm"
printf 'previous-reviewed-wasm-binary' > "$WASM_FILE"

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

assert_not_contains() {
  local file="$1" needle="$2"
  if grep -Fq -- "$needle" "$file"; then
    echo "FAIL: did not expect '$needle' in $file" >&2
    cat "$file" >&2
    exit 1
  fi
}

make_mock_bin() {
  local dir="$1"
  local mode="$2"
  local call_log="$3"
  mkdir -p "$dir"
  : > "$call_log"
  local state_dir="$dir/state"
  mkdir -p "$state_dir"
  echo "0" > "$state_dir/threshold_calls"

  cat > "$dir/soroban" <<EOF
#!/usr/bin/env bash
set -euo pipefail
mode="${mode}"
call_log="${call_log}"
state_dir="${state_dir}"
wasm_file="${WASM_FILE}"

printf '%s\n' "\$*" >> "\$call_log"

cmd="\$1"
shift

if [ "\$cmd" = "keys" ] && [ "\${1:-}" = "address" ]; then
  case "\${2:-}" in
    admin1) echo "GADMIN1AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" ;;
    admin2) echo "GADMIN2BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB" ;;
    admin3) echo "GADMIN3CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC" ;;
    intruder) echo "GINTRUDERDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD" ;;
    *) exit 1 ;;
  esac
  exit 0
fi

if [ "\$cmd" = "contract" ] && [ "\${1:-}" = "install" ]; then
  echo "installed-wasm-hash"
  exit 0
fi

if [ "\$cmd" = "contract" ] && [ "\${1:-}" = "fetch" ]; then
  out_file=""
  prev=""
  for arg in "\$@"; do
    if [ "\$prev" = "--out-file" ]; then
      out_file="\$arg"
    fi
    prev="\$arg"
  done
  cp "\$wasm_file" "\$out_file"
  exit 0
fi

if [ "\$cmd" = "contract" ] && [ "\${1:-}" = "invoke" ]; then
  action=""
  build_only=false
  admin_signers_arg=""
  prev=""
  for arg in "\$@"; do
    if [ "\$arg" = "--build-only" ]; then
      build_only=true
    fi
    if [ "\$prev" = "--admin-signers" ]; then
      admin_signers_arg="\$arg"
    fi
    case "\$arg" in
      get_admin_threshold|get_admin_signers|propose_upgrade|execute_upgrade|get_version|get_admin)
        action="\$arg"
        ;;
    esac
    prev="\$arg"
  done

  case "\$action" in
    get_admin_threshold)
      count=\$(cat "\$state_dir/threshold_calls")
      count=\$((count + 1))
      echo "\$count" > "\$state_dir/threshold_calls"
      case "\$mode" in
        single) echo "0" ;;
        two-of-three) echo "2" ;;
        threshold-raised)
          if [ "\$count" -eq 1 ]; then
            echo "2"
          else
            echo "3"
          fi
          ;;
      esac
      exit 0
      ;;
    get_admin_signers)
      case "\$mode" in
        single) echo '[]' ;;
        two-of-three|threshold-raised)
          echo '["GADMIN1AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","GADMIN2BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB","GADMIN3CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC"]'
          ;;
      esac
      exit 0
      ;;
    propose_upgrade)
      echo "\$admin_signers_arg" > "\$state_dir/propose_signers.json"
      if [ "\$build_only" = true ]; then
        echo "UNSIGNED_PROPOSE_XDR_PAYLOAD"
      else
        echo "proposal-ok"
      fi
      exit 0
      ;;
    execute_upgrade)
      echo "\$admin_signers_arg" > "\$state_dir/execute_signers.json"
      if [ "\$build_only" = true ]; then
        echo "UNSIGNED_EXECUTE_XDR_PAYLOAD"
      else
        echo "execute-ok"
      fi
      exit 0
      ;;
    get_version)
      echo "5"
      exit 0
      ;;
    get_admin)
      echo "GADMIN1AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
      exit 0
      ;;
  esac
fi

echo "unexpected soroban invocation: \$cmd \$*" >&2
exit 1
EOF
  chmod +x "$dir/soroban"
}

# 1. Single-admin legacy invocation preserved
bin_single="$TMP_DIR/bin-single"
log_single="$TMP_DIR/calls-single.log"
out_single="$TMP_DIR/out-single.log"
make_mock_bin "$bin_single" "single" "$log_single"

echo "yes" | PATH="$bin_single:$PATH" bash "$ROOT_DIR/scripts/rollback.sh" \
  testnet admin1 CCONTRACT001 "$WASM_FILE" > "$out_single" 2>&1

assert_eq '["GADMIN1AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"]' \
  "$(cat "$bin_single/state/propose_signers.json")" \
  "single-admin propose_upgrade must serialize single admin signer"
assert_eq '["GADMIN1AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"]' \
  "$(cat "$bin_single/state/execute_signers.json")" \
  "single-admin execute_upgrade must serialize single admin signer"
assert_contains "$out_single" "legacy single-admin"
assert_contains "$out_single" "Rollback complete"

# 2. 2-of-3 multisig: single-admin invocation fails preflight before execution
bin_insuff="$TMP_DIR/bin-insuff"
log_insuff="$TMP_DIR/calls-insuff.log"
out_insuff="$TMP_DIR/out-insuff.log"
make_mock_bin "$bin_insuff" "two-of-three" "$log_insuff"

set +e
PATH="$bin_insuff:$PATH" bash "$ROOT_DIR/scripts/rollback.sh" \
  testnet admin1 CCONTRACT002 "$WASM_FILE" > "$out_insuff" 2>&1
rc=$?
set -e

assert_eq "1" "$rc" "single signer against 2-of-3 config must fail before execution"
assert_contains "$out_insuff" "Insufficient admin authorizations before propose_upgrade"
assert_contains "$out_insuff" "provided 1 of 2 required"
assert_contains "$out_insuff" "2-of-3 multisig"
assert_not_contains "$log_insuff" "contract install"
assert_not_contains "$log_insuff" "propose_upgrade"
assert_not_contains "$log_insuff" "execute_upgrade"

# 3. 2-of-3 multisig: duplicate signer rejected before execution
bin_dup="$TMP_DIR/bin-dup"
log_dup="$TMP_DIR/calls-dup.log"
out_dup="$TMP_DIR/out-dup.log"
make_mock_bin "$bin_dup" "two-of-three" "$log_dup"

set +e
PATH="$bin_dup:$PATH" bash "$ROOT_DIR/scripts/rollback.sh" \
  --admin-signer admin1 --admin-signer admin1 \
  testnet admin1 CCONTRACT002 "$WASM_FILE" > "$out_dup" 2>&1
rc=$?
set -e

assert_eq "1" "$rc" "duplicate admin signer must fail"
assert_contains "$out_dup" "Duplicate admin signer detected"
assert_not_contains "$log_dup" "propose_upgrade"

# 4. 2-of-3 multisig: non-member signer rejected before execution
bin_nonmem="$TMP_DIR/bin-nonmem"
log_nonmem="$TMP_DIR/calls-nonmem.log"
out_nonmem="$TMP_DIR/out-nonmem.log"
make_mock_bin "$bin_nonmem" "two-of-three" "$log_nonmem"

set +e
PATH="$bin_nonmem:$PATH" bash "$ROOT_DIR/scripts/rollback.sh" \
  --admin-signer admin1 --admin-signer intruder \
  testnet admin1 CCONTRACT002 "$WASM_FILE" > "$out_nonmem" 2>&1
rc=$?
set -e

assert_eq "1" "$rc" "non-member admin signer must fail preflight"
assert_contains "$out_nonmem" "not in configured admin set"
assert_contains "$out_nonmem" "GINTRUDER"
assert_not_contains "$log_nonmem" "propose_upgrade"

# 5. 2-of-3 multisig: valid 2-of-3 invocation with --admin-signer succeeds
bin_2of3="$TMP_DIR/bin-2of3"
log_2of3="$TMP_DIR/calls-2of3.log"
out_2of3="$TMP_DIR/out-2of3.log"
make_mock_bin "$bin_2of3" "two-of-three" "$log_2of3"

echo "yes" | PATH="$bin_2of3:$PATH" bash "$ROOT_DIR/scripts/rollback.sh" \
  --admin-signer admin1 --admin-signer admin2 \
  testnet admin1 CCONTRACT002 "$WASM_FILE" > "$out_2of3" 2>&1

expected_2of3='["GADMIN1AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","GADMIN2BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"]'
assert_eq "$expected_2of3" "$(cat "$bin_2of3/state/propose_signers.json")" "2-of-3 propose_upgrade must pass both signers"
assert_eq "$expected_2of3" "$(cat "$bin_2of3/state/execute_signers.json")" "2-of-3 execute_upgrade must pass both signers"
assert_contains "$out_2of3" "2-of-3 multisig"
assert_contains "$out_2of3" "Rollback complete"

# 6. 2-of-3 multisig: --co-signer and --admin-signers CSV variants work
bin_cosig="$TMP_DIR/bin-cosig"
log_cosig="$TMP_DIR/calls-cosig.log"
out_cosig="$TMP_DIR/out-cosig.log"
make_mock_bin "$bin_cosig" "two-of-three" "$log_cosig"

echo "yes" | PATH="$bin_cosig:$PATH" bash "$ROOT_DIR/scripts/rollback.sh" \
  --co-signer admin3 testnet admin1 CCONTRACT002 "$WASM_FILE" > "$out_cosig" 2>&1

expected_cosig='["GADMIN1AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","GADMIN3CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC"]'
assert_eq "$expected_cosig" "$(cat "$bin_cosig/state/propose_signers.json")" "--co-signer must combine admin1 and admin3"
assert_eq "$expected_cosig" "$(cat "$bin_cosig/state/execute_signers.json")" "--co-signer must pass admin1 and admin3 to execute_upgrade"

# 7. 2-of-3 multisig: --build-only --xdr-out-dir writes unsigned XDRs for authorization collection
bin_xdr="$TMP_DIR/bin-xdr"
log_xdr="$TMP_DIR/calls-xdr.log"
out_xdr="$TMP_DIR/out-xdr.log"
xdr_dir="$TMP_DIR/xdrs"
make_mock_bin "$bin_xdr" "two-of-three" "$log_xdr"

PATH="$bin_xdr:$PATH" bash "$ROOT_DIR/scripts/rollback.sh" \
  --admin-signers "admin2,admin3" --xdr-out-dir "$xdr_dir" \
  testnet admin1 CCONTRACT002 "$WASM_FILE" > "$out_xdr" 2>&1

expected_23='["GADMIN2BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB","GADMIN3CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC"]'
assert_eq "$expected_23" "$(cat "$bin_xdr/state/propose_signers.json")" "--admin-signers CSV must resolve admin2 and admin3"
assert_eq "UNSIGNED_PROPOSE_XDR_PAYLOAD" "$(cat "$xdr_dir/propose_upgrade.xdr")" "propose_upgrade.xdr must be written"
assert_eq "UNSIGNED_EXECUTE_XDR_PAYLOAD" "$(cat "$xdr_dir/execute_upgrade.xdr")" "execute_upgrade.xdr must be written"
assert_contains "$out_xdr" "Collect signatures from each authorizing admin"

# 8. Threshold increased between propose_upgrade and execute_upgrade is caught before execution
bin_raised="$TMP_DIR/bin-raised"
log_raised="$TMP_DIR/calls-raised.log"
out_raised="$TMP_DIR/out-raised.log"
make_mock_bin "$bin_raised" "threshold-raised" "$log_raised"

set +e
echo "yes" | PATH="$bin_raised:$PATH" bash "$ROOT_DIR/scripts/rollback.sh" \
  --admin-signer admin1 --admin-signer admin2 \
  testnet admin1 CCONTRACT002 "$WASM_FILE" > "$out_raised" 2>&1
rc=$?
set -e

assert_eq "1" "$rc" "insufficient authorizations at execute_upgrade time must fail before execution"
assert_contains "$out_raised" "Insufficient admin authorizations before execute_upgrade"
assert_contains "$out_raised" "provided 2 of 3 required"
assert_contains "$log_raised" "propose_upgrade"
assert_not_contains "$log_raised" "execute_upgrade"

echo "rollback.sh multisig and single-admin tests passed"
