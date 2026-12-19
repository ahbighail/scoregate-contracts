#!/usr/bin/env bash
# Hermetic regression tests for scripts/wasm-size-report.sh.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT_DIR/scripts/wasm-size-report.sh"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

STUB_BIN="$TMP_DIR/bin"
mkdir -p "$STUB_BIN"
CARGO_CALLED="$TMP_DIR/cargo_called"
TWIGGY_LOG="$TMP_DIR/twiggy_args.log"

cat >"$STUB_BIN/cargo" <<EOF
#!/usr/bin/env bash
touch "$CARGO_CALLED"
exit 0
EOF
chmod +x "$STUB_BIN/cargo"

cat >"$STUB_BIN/twiggy" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$TWIGGY_LOG"
echo "stub twiggy output"
EOF
chmod +x "$STUB_BIN/twiggy"

# 1. Invalid --top values must fail before invoking cargo or twiggy
for bad_top in 0 -1 -10 abc 1.5 "" 05; do
  rm -f "$CARGO_CALLED" "$TWIGGY_LOG"
  if PATH="$STUB_BIN:$PATH" bash "$SCRIPT" --top "$bad_top" >/dev/null 2>&1; then
    echo "FAIL: expected --top '$bad_top' to fail" >&2
    exit 1
  fi
  if [[ -e "$CARGO_CALLED" || -e "$TWIGGY_LOG" ]]; then
    echo "FAIL: --top '$bad_top' invoked cargo or twiggy before failing" >&2
    exit 1
  fi
done

# Missing --top argument must also fail before invoking cargo or twiggy
rm -f "$CARGO_CALLED" "$TWIGGY_LOG"
if PATH="$STUB_BIN:$PATH" bash "$SCRIPT" --top >/dev/null 2>&1; then
  echo "FAIL: expected bare --top to fail" >&2
  exit 1
fi
if [[ -e "$CARGO_CALLED" || -e "$TWIGGY_LOG" ]]; then
  echo "FAIL: bare --top invoked cargo or twiggy before failing" >&2
  exit 1
fi

# 2. Valid --top reaches both twiggy report sections
WASM_FILE="$TMP_DIR/sample.wasm"
printf 'WASM_MAGIC_BYTES' >"$WASM_FILE"
rm -f "$TWIGGY_LOG"
REPORT_FILE="$TMP_DIR/report.md"
PATH="$STUB_BIN:$PATH" bash "$SCRIPT" --top 7 --wasm "$WASM_FILE" --output "$REPORT_FILE" >/dev/null
grep -Fxq "top -n 7 $WASM_FILE" "$TWIGGY_LOG"
grep -Fxq "dominators -r 7 $WASM_FILE" "$TWIGGY_LOG"

# 3. Output identical to input WASM fails with original bytes intact
if PATH="$STUB_BIN:$PATH" bash "$SCRIPT" --wasm "$WASM_FILE" --output "$WASM_FILE" >/dev/null 2>&1; then
  echo "FAIL: expected identical --wasm and --output to fail" >&2
  exit 1
fi
[[ "$(cat "$WASM_FILE")" == "WASM_MAGIC_BYTES" ]] || {
  echo "FAIL: identical --output modified WASM bytes" >&2
  exit 1
}

# 4. Output hard-linked to input WASM fails with original bytes intact
HARDLINK_FILE="$TMP_DIR/hardlink.wasm"
ln "$WASM_FILE" "$HARDLINK_FILE"
if PATH="$STUB_BIN:$PATH" bash "$SCRIPT" --wasm "$WASM_FILE" --output "$HARDLINK_FILE" >/dev/null 2>&1; then
  echo "FAIL: expected hard-linked --output to fail" >&2
  exit 1
fi
[[ "$(cat "$WASM_FILE")" == "WASM_MAGIC_BYTES" ]] || {
  echo "FAIL: hard-linked --output modified WASM bytes" >&2
  exit 1
}

echo "PASS: test_wasm_size_report.sh"
