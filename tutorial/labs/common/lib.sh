#!/usr/bin/env bash
# 所有实验共用的辅助函数。用法：在 run.sh 顶部
#   source "$(dirname "$0")/../common/lib.sh"
#
# 约定：
#   - 每个实验有独立端口段：labNN 使用 20000 + NN*100 ~ 20000 + NN*100 + 99
#   - 运行时文件（pid、日志）放在实验目录下的 .run/，cleanup 时删除
#   - 二进制默认使用仓库根目录 bin/frps、bin/frpc（可用 FRPS / FRPC 环境变量覆盖）

set -euo pipefail

LAB_DIR="$(cd "$(dirname "${BASH_SOURCE[1]:-$0}")" && pwd)"
COMMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FRP_ROOT="$(cd "$COMMON_DIR/../../.." && pwd)"
RUN_DIR="$LAB_DIR/.run"
FRPS="${FRPS:-$FRP_ROOT/bin/frps}"
FRPC="${FRPC:-$FRP_ROOT/bin/frpc}"

mkdir -p "$RUN_DIR"

c_green=$'\033[32m'; c_red=$'\033[31m'; c_blue=$'\033[34m'; c_reset=$'\033[0m'

info() { echo "${c_blue}==>${c_reset} $*"; }
pass() { echo "${c_green}[PASS]${c_reset} $*"; }
fail() {
  echo "${c_red}[FAIL]${c_reset} $*" >&2
  echo "      日志目录: $RUN_DIR" >&2
  exit 1
}

# lab_port <offset>：返回本实验端口段内的端口，例如 lab_port 0 -> 20100（lab01）
lab_port() {
  local nn
  nn="$(basename "$LAB_DIR" | sed -E 's/^lab0*([0-9]+).*/\1/')"
  echo $((20000 + nn * 100 + $1))
}

# ensure_built：若 bin/frps、bin/frpc 不存在则执行 make build
ensure_built() {
  if [[ ! -x "$FRPS" || ! -x "$FRPC" ]]; then
    info "未找到 frps/frpc，执行 make build ..."
    (cd "$FRP_ROOT" && make build >/dev/null)
  fi
}

# start_bg <name> <cmd...>：后台启动进程，输出写入 .run/<name>.log，pid 写入 .run/<name>.pid
start_bg() {
  local name="$1"; shift
  "$@" >"$RUN_DIR/$name.log" 2>&1 &
  echo $! >"$RUN_DIR/$name.pid"
  info "已启动 $name (pid $!)，日志: .run/$name.log"
}

# stop_bg <name>：停止由 start_bg 启动的进程
stop_bg() {
  local f="$RUN_DIR/$1.pid"
  if [[ -f "$f" ]]; then
    kill "$(cat "$f")" 2>/dev/null || true
    rm -f "$f"
  fi
}

# stop_all：停止本实验所有后台进程
stop_all() {
  local f
  for f in "$RUN_DIR"/*.pid; do
    [[ -e "$f" ]] || continue
    kill "$(cat "$f")" 2>/dev/null || true
    rm -f "$f"
  done
}

# wait_port <port> [timeout_s] [host]：等待 TCP 端口可连接
wait_port() {
  local port="$1" timeout="${2:-15}" host="${3:-127.0.0.1}" i
  for ((i = 0; i < timeout * 10; i++)); do
    if (exec 3<>"/dev/tcp/$host/$port") 2>/dev/null; then
      return 0
    fi
    sleep 0.1
  done
  fail "等待 $host:$port 超时（${timeout}s）"
}

# wait_log <name> <pattern> [timeout_s]：等待 .run/<name>.log 中出现某个字符串
wait_log() {
  local name="$1" pattern="$2" timeout="${3:-15}" i
  for ((i = 0; i < timeout * 10; i++)); do
    if grep -q -- "$pattern" "$RUN_DIR/$name.log" 2>/dev/null; then
      return 0
    fi
    sleep 0.1
  done
  fail "等待日志 .run/$name.log 出现 \"$pattern\" 超时"
}

# assert_contains <actual> <expected-substring> <描述>
assert_contains() {
  if [[ "$1" == *"$2"* ]]; then
    pass "$3"
  else
    echo "      实际输出: $1" >&2
    fail "$3（期望包含 \"$2\"）"
  fi
}
