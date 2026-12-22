#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

assert_eq() {
  local expected="$1" actual="$2" msg="$3"
  if [ "$expected" != "$actual" ]; then
    echo "FAIL: $msg" >&2
    printf '  expected: %q\n' "$expected" >&2
    printf '  actual:   %q\n' "$actual" >&2
    exit 1
  fi
}

assert_valid_json() {
  local file="$1"
  if ! jq empty "$file" >/dev/null 2>&1; then
    echo "FAIL: invalid JSON in $file" >&2
    cat "$file" >&2
    exit 1
  fi
}

make_mock_bin() {
  local dir="$1"
  local scenario="$2"
  local state_dir="$dir/state"
  mkdir -p "$dir" "$state_dir"
  : > "$state_dir/service_signers"
  echo "0" > "$state_dir/service_threshold"
  echo "0" > "$state_dir/admin_count"
  echo "0" > "$state_dir/admin_threshold"
  : > "$state_dir/calls.log"

  cat > "$dir/cargo" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$dir/cargo"

  cat > "$dir/soroban" <<EOF
#!/usr/bin/env bash
set -euo pipefail
scenario="${scenario}"
state_dir="${state_dir}"

printf '%s\n' "\$*" >> "\$state_dir/calls.log"

cmd="\$1"
shift

if [ "\$cmd" = "keys" ] && [ "\${1:-}" = "address" ]; then
  case "\${2:-}" in
    rotation-rehearsal-admin)
      echo "GADMINREHEARSAL0000000000000000000000000000000000000000001"
      ;;
    rotation-rehearsal-signer-retained)
      echo "GRETAINEDSIGNER0000000000000000000000000000000000000000002"
      ;;
    rotation-rehearsal-signer-retiring)
      if [ "\$scenario" = "dup-from-keys" ]; then
        echo "GRETAINEDSIGNER0000000000000000000000000000000000000000002"
      else
        echo "GRETIRINGSIGNER0000000000000000000000000000000000000000003"
      fi
      ;;
    rotation-rehearsal-signer-replacement)
      echo "GREPLACEMENTSIG0000000000000000000000000000000000000000004"
      ;;
    *)
      exit 1
      ;;
  esac
  exit 0
fi

if [ "\$cmd" = "contract" ] && [ "\${1:-}" = "optimize" ]; then
  exit 0
fi

if [ "\$cmd" = "contract" ] && [ "\${1:-}" = "deploy" ]; then
  if [ "\$scenario" = "deploy-fail-special" ]; then
    printf 'deploy failed: "quote" and \\\\backslash\\\\\nsecond line with "more quotes"\n' >&2
    exit 1
  fi
  echo "CREHEARSALCONTRACT000000000000000000000000000000000000001"
  exit 0
fi

if [ "\$cmd" = "contract" ] && [ "\${1:-}" = "invoke" ]; then
  action=""
  signer_arg=""
  threshold_arg=""
  prev=""
  for arg in "\$@"; do
    if [ "\$prev" = "--signer" ]; then
      signer_arg="\$arg"
    fi
    if [ "\$prev" = "--threshold" ]; then
      threshold_arg="\$arg"
    fi
    case "\$arg" in
      initialize|add_service_signer|remove_service_signer|set_service_threshold|get_service_signer_count|get_service_threshold|add_admin_signer|remove_admin_signer|set_admin_threshold|get_admin_signer_count|get_admin_threshold|set_service_pubkey|rotate_service_pubkey|get_pending_service_pubkey|submit_score|get_score)
        action="\$arg"
        ;;
    esac
    prev="\$arg"
  done

  case "\$action" in
    initialize)
      exit 0
      ;;
    add_service_signer)
      # Reject duplicate registrations just like the real contract
      if grep -Fxq -- "\$signer_arg" "\$state_dir/service_signers"; then
        echo "error: SignerAlreadyExists (\$signer_arg)" >&2
        exit 1
      fi
      printf '%s\n' "\$signer_arg" >> "\$state_dir/service_signers"
      exit 0
      ;;
    remove_service_signer)
      if ! grep -Fxq -- "\$signer_arg" "\$state_dir/service_signers"; then
        echo "error: SignerNotFound (\$signer_arg)" >&2
        exit 1
      fi
      grep -Fxv -- "\$signer_arg" "\$state_dir/service_signers" > "\$state_dir/service_signers.tmp" || true
      mv "\$state_dir/service_signers.tmp" "\$state_dir/service_signers"
      count=\$(wc -l < "\$state_dir/service_signers" | tr -d ' ')
      thr=\$(cat "\$state_dir/service_threshold")
      if [ "\$thr" -gt "\$count" ]; then
        echo "\$count" > "\$state_dir/service_threshold"
      fi
      exit 0
      ;;
    set_service_threshold)
      echo "\$threshold_arg" > "\$state_dir/service_threshold"
      exit 0
      ;;
    get_service_signer_count)
      wc -l < "\$state_dir/service_signers" | tr -d ' '
      exit 0
      ;;
    get_service_threshold)
      cat "\$state_dir/service_threshold"
      exit 0
      ;;
    add_admin_signer)
      c=\$(cat "\$state_dir/admin_count")
      echo \$((c + 1)) > "\$state_dir/admin_count"
      exit 0
      ;;
    remove_admin_signer)
      if [ "\$signer_arg" = "GAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABQ" ]; then
        echo "error: AdminSignerNotInSet" >&2
        exit 1
      fi
      c=\$(cat "\$state_dir/admin_count")
      c=\$((c - 1))
      echo "\$c" > "\$state_dir/admin_count"
      echo "\$c" > "\$state_dir/admin_threshold"
      exit 0
      ;;
    set_admin_threshold)
      if [ "\$threshold_arg" = "99" ]; then
        echo "error: InvalidThreshold" >&2
        exit 1
      fi
      echo "\$threshold_arg" > "\$state_dir/admin_threshold"
      exit 0
      ;;
    get_admin_signer_count)
      cat "\$state_dir/admin_count"
      exit 0
      ;;
    get_admin_threshold)
      cat "\$state_dir/admin_threshold"
      exit 0
      ;;
    set_service_pubkey)
      exit 0
      ;;
    rotate_service_pubkey)
      if [ "\$scenario" = "pubkey-fail-special" ]; then
        printf 'rpc failed: "bad \\\\path\\\\key"\nline2: "quoted" detail\n' >&2
        exit 1
      fi
      exit 0
      ;;
    get_pending_service_pubkey)
      echo "0xBB"
      exit 0
      ;;
    submit_score)
      exit 0
      ;;
    get_score)
      echo '{"score":42}'
      exit 0
      ;;
  esac
fi

echo "unexpected mock soroban call: \$cmd \$*" >&2
exit 1
EOF
  chmod +x "$dir/soroban"
}

# ── Test 1 (#553): Accidental repeated address fails fixture preflight ────────
bin_dup="$TMP_DIR/bin-dup"
rep_dup="$TMP_DIR/report-dup"
make_mock_bin "$bin_dup" "dup-from-keys"

set +e
PATH="$bin_dup:$PATH" REPORT_DIR="$rep_dup" \
  bash "$ROOT_DIR/scripts/rotate-keys-rehearsal.sh" > "$TMP_DIR/dup.out" 2>&1
rc=$?
set -e

assert_eq "1" "$rc" "duplicate participant address must fail fixture preflight"
if grep -Fq "contract deploy" "$bin_dup/state/calls.log"; then
  echo "FAIL: scenario must not start deployment when fixture preflight fails" >&2
  exit 1
fi
assert_valid_json "$rep_dup/action-log.json"
assert_valid_json "$rep_dup/post-action-report.json"
assert_eq "failed" "$(jq -r '.overall_status' "$rep_dup/post-action-report.json")" "preflight failure report status must be failed"
assert_eq "fixture_preflight" "$(jq -r '.[0].action' "$rep_dup/action-log.json")" "first logged action must be fixture_preflight"
assert_eq "failed" "$(jq -r '.[0].status' "$rep_dup/action-log.json")" "fixture_preflight must be logged as failed"

# Also test repeated address where replacement collides with admin via env override
rep_dup_admin="$TMP_DIR/report-dup-admin"
set +e
PATH="$bin_dup:$PATH" REPORT_DIR="$rep_dup_admin" \
  ADMIN_ADDRESS="GSHAREDADDR0000000000000000000000000000000000000000000001" \
  RETAINED_SIGNER_ADDRESS="GRETAINED000000000000000000000000000000000000000000000002" \
  RETIRING_SIGNER_ADDRESS="GRETIRING000000000000000000000000000000000000000000000003" \
  REPLACEMENT_SIGNER_ADDRESS="GSHAREDADDR0000000000000000000000000000000000000000000001" \
  bash "$ROOT_DIR/scripts/rotate-keys-rehearsal.sh" > "$TMP_DIR/dup-admin.out" 2>&1
rc=$?
set -e

assert_eq "1" "$rc" "replacement colliding with admin must fail fixture preflight"
assert_valid_json "$rep_dup_admin/post-action-report.json"

# ── Test 2 (#553 + #554): Successful rehearsal with genuinely distinct participants ──
bin_ok="$TMP_DIR/bin-ok"
rep_ok="$TMP_DIR/report-ok"
make_mock_bin "$bin_ok" "success"

PATH="$bin_ok:$PATH" REPORT_DIR="$rep_ok" \
  bash "$ROOT_DIR/scripts/rotate-keys-rehearsal.sh" > "$TMP_DIR/ok.out" 2>&1

assert_valid_json "$rep_ok/action-log.json"
assert_valid_json "$rep_ok/post-action-report.json"
assert_eq "passed" "$(jq -r '.overall_status' "$rep_ok/post-action-report.json")" "successful rehearsal must have passed status"

retained_addr="$(jq -r '.participants.retained' "$rep_ok/post-action-report.json")"
retiring_addr="$(jq -r '.participants.retiring' "$rep_ok/post-action-report.json")"
replacement_addr="$(jq -r '.participants.replacement' "$rep_ok/post-action-report.json")"

assert_eq "GRETAINEDSIGNER0000000000000000000000000000000000000000002" "$retained_addr" "retained participant address mismatch"
assert_eq "GRETIRINGSIGNER0000000000000000000000000000000000000000003" "$retiring_addr" "retiring participant address mismatch"
assert_eq "GREPLACEMENTSIG0000000000000000000000000000000000000000004" "$replacement_addr" "replacement participant address mismatch"

# Verify action log explicitly identifies separate retained, retiring, and replacement participants
jq -e --arg r "$retained_addr" 'any(.action_log[]; (.detail | contains("retained") and contains($r)))' "$rep_ok/post-action-report.json" >/dev/null
jq -e --arg t "$retiring_addr" 'any(.action_log[]; (.detail | contains("retiring") and contains($t)))' "$rep_ok/post-action-report.json" >/dev/null
jq -e --arg p "$replacement_addr" 'any(.action_log[]; (.detail | contains("replacement") and contains($p)))' "$rep_ok/post-action-report.json" >/dev/null

# ── Test 3 (#554): Round-trip quotes, newlines, and backslashes in failed rehearsals ──
bin_deploy_fail="$TMP_DIR/bin-deploy-fail"
rep_deploy_fail="$TMP_DIR/report-deploy-fail"
make_mock_bin "$bin_deploy_fail" "deploy-fail-special"

special_network='testnet "quoted" \branch'
set +e
PATH="$bin_deploy_fail:$PATH" NETWORK="$special_network" REPORT_DIR="$rep_deploy_fail" \
  bash "$ROOT_DIR/scripts/rotate-keys-rehearsal.sh" > "$TMP_DIR/deploy-fail.out" 2>&1
rc=$?
set -e

assert_eq "1" "$rc" "deploy failure rehearsal must exit 1"
assert_valid_json "$rep_deploy_fail/action-log.json"
assert_valid_json "$rep_deploy_fail/post-action-report.json"
assert_eq "failed" "$(jq -r '.overall_status' "$rep_deploy_fail/post-action-report.json")" "deploy failure status must be failed"
assert_eq "$special_network" "$(jq -r '.network' "$rep_deploy_fail/post-action-report.json")" "network with quotes and backslashes must round-trip intact"
assert_eq "null" "$(jq -r '.contract_id | tostring' "$rep_deploy_fail/post-action-report.json")" "empty contract_id must serialize as JSON null"

expected_deploy_detail=$(printf 'soroban contract deploy failed: deploy failed: "quote" and \\backslash\\\nsecond line with "more quotes"')
actual_deploy_detail="$(jq -r '.action_log[] | select(.action == "deploy") | .detail' "$rep_deploy_fail/post-action-report.json")"
assert_eq "$expected_deploy_detail" "$actual_deploy_detail" "deploy error detail with quotes, newlines, and backslashes must round-trip verbatim"

# Test failed run_recorded step with quotes, newlines, and backslashes
bin_pubkey_fail="$TMP_DIR/bin-pubkey-fail"
rep_pubkey_fail="$TMP_DIR/report-pubkey-fail"
make_mock_bin "$bin_pubkey_fail" "pubkey-fail-special"

set +e
PATH="$bin_pubkey_fail:$PATH" REPORT_DIR="$rep_pubkey_fail" \
  bash "$ROOT_DIR/scripts/rotate-keys-rehearsal.sh" > "$TMP_DIR/pubkey-fail.out" 2>&1
rc=$?
set -e

assert_eq "1" "$rc" "failed pubkey rotation rehearsal must exit 1"
assert_valid_json "$rep_pubkey_fail/action-log.json"
assert_valid_json "$rep_pubkey_fail/post-action-report.json"

failed_detail="$(jq -r '.action_log[] | select(.action == "rotate_service_pubkey" and .status == "failed") | .detail' "$rep_pubkey_fail/post-action-report.json")"
expected_err_snippet=$(printf 'rpc failed: "bad \\path\\key"\nline2: "quoted" detail')
case "$failed_detail" in
  *"$expected_err_snippet"*) ;;
  *)
    echo "FAIL: failed action detail did not round-trip quotes/newlines/backslashes verbatim" >&2
    printf '  got: %q\n' "$failed_detail" >&2
    exit 1
    ;;
esac

# ── Test 4: --dry-run succeeds with distinct placeholders and valid JSON ─────
rep_dry="$TMP_DIR/report-dry"
REPORT_DIR="$rep_dry" bash "$ROOT_DIR/scripts/rotate-keys-rehearsal.sh" --dry-run > "$TMP_DIR/dry.out" 2>&1
assert_valid_json "$rep_dry/action-log.json"
assert_valid_json "$rep_dry/post-action-report.json"
dry_unique_count="$(jq -r '[.participants.retained, .participants.retiring, .participants.replacement] | unique | length' "$rep_dry/post-action-report.json")"
assert_eq "3" "$dry_unique_count" "dry-run must use 3 distinct participant placeholders"

echo "rotate-keys-rehearsal.sh JSON encoding and distinct participant tests passed"
