#!/usr/bin/env bash
set -euo pipefail

LAB_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$LAB_DIR/../common/lib.sh"

cleanup_lab() {
  local f pid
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
}
trap cleanup_lab EXIT

FRPS_PORT="$(lab_port 0)"    # 20800
DLV_PORT="$(lab_port 1)"     # 20801
REMOTE_PORT="$(lab_port 10)" # 20810
LOCAL_PORT="$(lab_port 50)"  # 20850

if ! command -v dlv >/dev/null 2>&1; then
  fail "未找到 dlv，请先执行: go install github.com/go-delve/delve/cmd/dlv@latest"
fi

ensure_built

info "校验 TOML 配置文件"
"$FRPS" verify -c "$LAB_DIR/frps.toml" >/dev/null
"$FRPC" verify -c "$LAB_DIR/frpc.toml" >/dev/null

if [[ ! -x "$RUN_DIR/frps-debug" ]]; then
  info "构建调试版 frps (.run/frps-debug) ..."
  (cd "$FRP_ROOT" && go build -gcflags="all=-N -l" -tags "frps,noweb" -o "$RUN_DIR/frps-debug" ./cmd/frps)
fi
if [[ ! -x "$RUN_DIR/frpc-debug" ]]; then
  info "构建调试版 frpc (.run/frpc-debug) ..."
  (cd "$FRP_ROOT" && go build -gcflags="all=-N -l" -tags "frpc,noweb" -o "$RUN_DIR/frpc-debug" ./cmd/frpc)
fi

mkdir -p "$RUN_DIR/www"
printf 'hello from lab08 debug\n' >"$RUN_DIR/www/index.html"

start_bg backend python3 -m http.server "$LOCAL_PORT" --bind 127.0.0.1 --directory "$RUN_DIR/www"
wait_port "$LOCAL_PORT" 10

info "以 dlv headless 模式启动 frps-debug (127.0.0.1:$DLV_PORT)"
start_bg dlv-server dlv exec "$RUN_DIR/frps-debug" \
  --headless --listen="127.0.0.1:$DLV_PORT" --api-version=2 --accept-multiclient \
  -- -c "$LAB_DIR/frps.toml"
wait_port "$DLV_PORT" 10

cat >"$RUN_DIR/dlv.cmds" <<'EOF'
break github.com/fatedier/frp/server/proxy.(*BaseProxy).handleUserTCPConnection
continue
bt 12
args
print pxy.name
clear 1
exit -c
EOF

info "连接 dlv 并下断点到 BaseProxy.handleUserTCPConnection"
env NO_COLOR=1 dlv connect "127.0.0.1:$DLV_PORT" <"$RUN_DIR/dlv.cmds" >"$RUN_DIR/dlv-trace.log" 2>&1 &
echo $! >"$RUN_DIR/dlv-trace.pid"
wait_log dlv-trace "Breakpoint 1 set" 10
wait_port "$FRPS_PORT" 10

start_bg frpc "$RUN_DIR/frpc-debug" -c "$LAB_DIR/frpc.toml"
wait_log frpc "start proxy success" 15

info "请求 http://127.0.0.1:$REMOTE_PORT/ 触发断点"
BODY="$(curl -fsS --max-time 10 "http://127.0.0.1:$REMOTE_PORT/")"

DLV_TRACE_PID="$(cat "$RUN_DIR/dlv-trace.pid")"
wait "$DLV_TRACE_PID" || true
rm -f "$RUN_DIR/dlv-trace.pid"

TRACE="$(cat "$RUN_DIR/dlv-trace.log")"
assert_contains "$BODY" "hello from lab08 debug" "穿透请求返回预期 HTTP 响应"
assert_contains "$TRACE" "handleUserTCPConnection" "Delve 日志包含 handleUserTCPConnection 栈帧"
assert_contains "$TRACE" "startCommonTCPListenersHandler" "Delve 调用栈包含 startCommonTCPListenersHandler"
assert_contains "$TRACE" "web-http" "Delve 打印出 pxy.name == \"web-http\""

info "Delve 断点调用栈摘录："
grep -A 8 'handleUserTCPConnection(' "$RUN_DIR/dlv-trace.log" | head -n 9 || true
pass "Lab08 Delve 断点调试验证通过"
