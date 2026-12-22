#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# ── 1. Test #558: mutation.yml plan step resolves shards from schedule ────────
python3 - "$ROOT_DIR/.github/workflows/mutation.yml" "$TMP_DIR" <<'PY'
import os
import subprocess
import sys
import tempfile

workflow_path, tmp_dir = sys.argv[1], sys.argv[2]
with open(workflow_path, "r", encoding="utf-8") as f:
    lines = f.readlines()

# Extract the `run: |` block of the `pick` step
in_pick = False
in_run = False
run_indent = None
script_lines = []
for line in lines:
    if "id: pick" in line:
        in_pick = True
        continue
    if in_pick and not in_run and line.lstrip().startswith("run: |"):
        in_run = True
        continue
    if in_run:
        if line.strip() == "":
            script_lines.append("")
            continue
        indent = len(line) - len(line.lstrip())
        if run_indent is None:
            run_indent = indent
        if indent < run_indent:
            break
        script_lines.append(line[run_indent:])

raw_script = "".join(script_lines)

stub_bin = os.path.join(tmp_dir, "stub_date")
os.makedirs(stub_bin, exist_ok=True)
date_stub = os.path.join(stub_bin, "date")
with open(date_stub, "w", encoding="utf-8") as f:
    f.write("#!/usr/bin/env bash\necho \"${SIMULATED_DOW:-6}\"\n")
os.chmod(date_stub, 0o755)

def run_pick(event_name, schedule="", dispatch_shard="", simulated_dow="6"):
    script = (
        raw_script
        .replace("${{ github.event_name }}", event_name)
        .replace("${{ github.event.schedule }}", schedule)
        .replace("${{ github.event.inputs.shard }}", dispatch_shard)
    )
    with tempfile.NamedTemporaryFile("w", delete=False) as out_f:
        out_path = out_f.name
    env = os.environ.copy()
    env["GITHUB_OUTPUT"] = out_path
    env["PATH"] = f"{stub_bin}:{env.get('PATH', '')}"
    env["SIMULATED_DOW"] = simulated_dow
    proc = subprocess.run(["bash", "-euo", "pipefail", "-c", script], env=env, capture_output=True, text=True)
    with open(out_path, "r", encoding="utf-8") as f:
        output = f.read().strip()
    os.unlink(out_path)
    return proc.returncode, output, proc.stderr

expected_schedules = {
    "0 3 * * 1,3,5": 'shards=["shard-a","shard-c"]',
    "0 3 * * 2,4": 'shards=["shard-b","shard-d"]',
    "0 4 * * 0": 'shards=["shard-e"]',
}

# Replay each cron payload across different simulated weekdays
for cron, expected in expected_schedules.items():
    for dow in ("1", "2", "6", "7"):
        rc, out, err = run_pick("schedule", schedule=cron, simulated_dow=dow)
        assert rc == 0, f"schedule {cron} on dow={dow} failed: {err}"
        assert out == expected, f"schedule {cron} on dow={dow}: got {out!r}, expected {expected!r}"

# Explicit dispatch choices remain separate
rc, out, err = run_pick("workflow_dispatch", dispatch_shard="all")
assert rc == 0 and out == 'shards=["shard-a","shard-b","shard-c","shard-d","shard-e"]', (rc, out, err)
rc, out, err = run_pick("workflow_dispatch", dispatch_shard="shard-c")
assert rc == 0 and out == 'shards=["shard-c"]', (rc, out, err)

# Unexpected schedule fails planning with a diagnostic
rc, out, err = run_pick("schedule", schedule="0 12 * * 6")
assert rc != 0, "expected unexpected schedule to fail"
assert "unexpected schedule" in err.lower(), f"expected diagnostic in stderr, got: {err!r}"
print("mutation.yml plan step tests passed")
PY

# ── 2. Test #551: reproduce-historical-wasm.sh isolates CARGO_TARGET_DIR ────
STUB_BIN="$TMP_DIR/repro_stubs"
CALLER_CACHE="$TMP_DIR/caller_cargo_cache"
mkdir -p "$STUB_BIN" "$CALLER_CACHE"

cat >"$STUB_BIN/cargo" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "+1.85.0" ] && [ "${2:-}" = "--version" ]; then
  echo "cargo 1.85.0"
  exit 0
fi
if [ "${1:-}" = "+1.85.0" ] && [ "${2:-}" = "build" ]; then
  if [ -z "${CARGO_TARGET_DIR:-}" ]; then
    echo "CARGO_TARGET_DIR must be set" >&2
    exit 1
  fi
  printf '%s\n' "$CARGO_TARGET_DIR" >"$TEST_RECORD_DIR/cargo_target_dir"
  mkdir -p "$CARGO_TARGET_DIR/wasm32-unknown-unknown/release"
  printf 'fake-wasm' >"$CARGO_TARGET_DIR/wasm32-unknown-unknown/release/ledgerlens_score.wasm"
  exit 0
fi
exit 0
EOF

cat >"$STUB_BIN/wasm-opt" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
  echo "wasm-opt version 131"
  exit 0
fi
printf '%s\n' "$1" >"$TEST_RECORD_DIR/wasm_opt_input"
# Copy expected fixture bytes so shasum and cmp pass
cp "$TEST_EXPECTED_WASM" "$3"
EOF

cat >"$STUB_BIN/git" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "-C" ] && [ "${3:-}" = "worktree" ] && [ "${4:-}" = "add" ]; then
  mkdir -p "$6"
  exit 0
fi
if [ "${1:-}" = "-C" ] && [ "${3:-}" = "worktree" ] && [ "${4:-}" = "remove" ]; then
  rm -rf "$6"
  exit 0
fi
command git "$@"
EOF

chmod +x "$STUB_BIN/cargo" "$STUB_BIN/wasm-opt" "$STUB_BIN/git"

TEST_RECORD_DIR="$TMP_DIR" \
TEST_EXPECTED_WASM="$ROOT_DIR/tests/fixtures/historical/ledgerlens-score-v3-8336828.wasm" \
CARGO_TARGET_DIR="$CALLER_CACHE" \
PATH="$STUB_BIN:$PATH" \
bash "$ROOT_DIR/scripts/reproduce-historical-wasm.sh"

RECORDED_TARGET="$(cat "$TMP_DIR/cargo_target_dir")"
RECORDED_WASM_IN="$(cat "$TMP_DIR/wasm_opt_input")"

[ "$RECORDED_TARGET" != "$CALLER_CACHE" ] || {
  echo "CARGO_TARGET_DIR leaked caller cache: $RECORDED_TARGET" >&2
  exit 1
}
[ "$RECORDED_WASM_IN" = "$RECORDED_TARGET/wasm32-unknown-unknown/release/ledgerlens_score.wasm" ] || {
  echo "wasm-opt did not read from private target dir: $RECORDED_WASM_IN vs $RECORDED_TARGET" >&2
  exit 1
}
[ -z "$(ls -A "$CALLER_CACHE")" ] || {
  echo "caller CARGO_TARGET_DIR was modified" >&2
  exit 1
}

echo "reproduce-historical-wasm.sh isolation tests passed"
