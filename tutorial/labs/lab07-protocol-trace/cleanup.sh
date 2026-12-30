#!/usr/bin/env bash
set -euo pipefail

LAB_DIR="$(cd "$(dirname "$0")" && pwd)"
RUN_DIR="$LAB_DIR/.run"

# 反向停进程，避免 frpc 先断时 socat 报错；并清理 socat fork 出来的子进程
for name in frpc frpc-nomux frpc-v2 socat frps frps-nomux http; do
  f="$RUN_DIR/$name.pid"
  if [[ -f "$f" ]]; then
    pid="$(cat "$f")"
    pkill -TERM -P "$pid" 2>/dev/null || true
    kill "$pid" 2>/dev/null || true
    rm -f "$f"
  fi
done

if [[ -d "$RUN_DIR" ]]; then
  for f in "$RUN_DIR"/*.pid; do
    [[ -e "$f" ]] || continue
    pid="$(cat "$f")"
    pkill -TERM -P "$pid" 2>/dev/null || true
    kill "$pid" 2>/dev/null || true
    rm -f "$f"
  done
  rm -rf "$RUN_DIR"
fi

echo "已清理 lab07-protocol-trace 临时文件与后台进程。"
