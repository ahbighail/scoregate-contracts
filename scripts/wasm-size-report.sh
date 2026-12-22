#!/usr/bin/env bash
set -euo pipefail

TOP=10
OUTPUT=""
WASM_PATH="target/wasm32-unknown-unknown/release/scoregate_score.wasm"
EXPLICIT_WASM=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --top)
      if [[ $# -lt 2 || ! "$2" =~ ^[1-9][0-9]*$ ]]; then
        echo "Error: --top requires a positive integer (got: '${2:-}')" >&2
        exit 1
      fi
      TOP="$2"
      shift 2
      ;;
    --output)
      OUTPUT="$2"
      shift 2
      ;;
    --wasm)
      WASM_PATH="$2"
      EXPLICIT_WASM=true
      shift 2
      ;;
    -h|--help)
      echo "Usage: $0 [--top <N>] [--output <PATH>] [--wasm <PATH>]"
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

if [[ "$EXPLICIT_WASM" = true ]]; then
  if [[ ! -f "$WASM_PATH" ]]; then
    echo "Error: Explicit WASM binary not found at $WASM_PATH" >&2
    exit 1
  fi
elif [[ ! -f "$WASM_PATH" ]]; then
  echo "WASM binary not found at $WASM_PATH. Building..."
  cargo build --target wasm32-unknown-unknown --release -p scoregate-score
  if [[ ! -f "$WASM_PATH" ]]; then
    echo "Error: Build succeeded but expected output not found at $WASM_PATH" >&2
    exit 1
  fi
fi

if [[ -n "$OUTPUT" && "$OUTPUT" -ef "$WASM_PATH" ]]; then
  echo "Error: Output path '$OUTPUT' resolves to the same file as input WASM binary '$WASM_PATH'" >&2
  exit 1
fi

if ! command -v twiggy &> /dev/null; then
  echo "Error: twiggy is not installed. Install it with: cargo install twiggy" >&2
  exit 1
fi

generate_report() {
  local artifact_name
  artifact_name="$(basename "$WASM_PATH")"
  echo "# WASM Binary Size Report: $artifact_name"
  echo ""
  echo "Binary: $WASM_PATH"
  echo "Binary Size: $(wc -c < "$WASM_PATH" | tr -d ' ') bytes"
  echo ""
  echo "## 1. Top Shallow Size Contributors (twiggy top)"
  echo ""
  echo "\`\`\`"
  twiggy top -n "$TOP" "$WASM_PATH"
  echo "\`\`\`"
  echo ""
  echo "## 2. Top Retained Size / Dominator Tree (twiggy dominators)"
  echo ""
  echo "\`\`\`"
  twiggy dominators -r "$TOP" "$WASM_PATH"
  echo "\`\`\`"
}

if [[ -n "$OUTPUT" ]]; then
  TMPFILE="$(dirname "$OUTPUT")/.wasm-size-report-$$.tmp"
  mkdir -p "$(dirname "$OUTPUT")"
  if generate_report > "$TMPFILE"; then
    mv "$TMPFILE" "$OUTPUT"
    echo "WASM size report written to: $OUTPUT"
  else
    rm -f "$TMPFILE"
    echo "Error: report generation failed; previous report at $OUTPUT was not modified" >&2
    exit 1
  fi
else
  generate_report
fi
