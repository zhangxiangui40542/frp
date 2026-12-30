#!/usr/bin/env bash
set -euo pipefail

LAB_DIR="$(cd "$(dirname "$0")" && pwd)"
RUN_DIR="$LAB_DIR/.run"

if [[ -d "$RUN_DIR" ]]; then
  for f in "$RUN_DIR"/*.pid; do
    [[ -e "$f" ]] || continue
    pid="$(cat "$f" 2>/dev/null || true)"
    if [[ -n "$pid" ]]; then
      pkill -TERM -P "$pid" 2>/dev/null || true
      kill "$pid" 2>/dev/null || true
    fi
    rm -f "$f"
  done
  pkill -TERM -f "$RUN_DIR/frps-debug" 2>/dev/null || true
  pkill -TERM -f "$RUN_DIR/frpc-debug" 2>/dev/null || true
  rm -rf "$RUN_DIR"
fi

echo "cleaned lab08-debug-source"
