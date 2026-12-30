#!/usr/bin/env bash
source "$(dirname "$0")/../common/lib.sh"

PORT_FRPS="$(lab_port 0)"   # 20700
PORT_SOCAT="$(lab_port 1)"  # 20701
PORT_PROXY="$(lab_port 10)" # 20710
PORT_HTTP="$(lab_port 50)"  # 20750

stop_round() {
  local name f pid
  for name in frpc frpc-nomux frpc-v2 socat-v1 socat-nomux socat-v2 frps frps-nomux; do
    f="$RUN_DIR/$name.pid"
    if [[ -f "$f" ]]; then
      pid="$(cat "$f")"
      pkill -TERM -P "$pid" 2>/dev/null || true
      kill "$pid" 2>/dev/null || true
      rm -f "$f"
    fi
  done
  sleep 0.4
}

cleanup_exit() {
  stop_round
  stop_all
}
trap cleanup_exit EXIT

wait_port_free() {
  local port="$1" timeout="${2:-10}" i
  for ((i = 0; i < timeout * 10; i++)); do
    if ! (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
      return 0
    fi
    sleep 0.1
  done
  fail "等待端口 $port 释放超时"
}

count_tcp_to_frps() {
  ss -tnH state established "( dport = :$PORT_FRPS )" 2>/dev/null | wc -l | tr -d ' '
}

wait_log_count() {
  local name="$1" pattern="$2" expected="$3" timeout="${4:-15}" i c
  for ((i = 0; i < timeout * 10; i++)); do
    c="$(grep -c -- "$pattern" "$RUN_DIR/$name.log" 2>/dev/null || true)"
    if [[ "${c:-0}" -ge "$expected" ]]; then
      return 0
    fi
    sleep 0.1
  done
  fail "等待 .run/$name.log 中 \"$pattern\" 达到 $expected 次超时（当前 ${c:-0}）"
}

ensure_built

info "校验全部 TOML 配置..."
"$FRPS" verify -c "$LAB_DIR/frps.toml" >/dev/null
"$FRPS" verify -c "$LAB_DIR/frps-nomux.toml" >/dev/null
"$FRPC" verify -c "$LAB_DIR/frpc.toml" >/dev/null
"$FRPC" verify -c "$LAB_DIR/frpc-nomux.toml" >/dev/null
"$FRPC" verify -c "$LAB_DIR/frpc-v2.toml" >/dev/null
pass "所有配置文件校验通过"

# 启动本地 HTTP 服务（整个实验复用）
mkdir -p "$RUN_DIR/www"
echo "hello-lab07" >"$RUN_DIR/www/index.html"
start_bg http python3 -m http.server "$PORT_HTTP" --bind 127.0.0.1 --directory "$RUN_DIR/www"
wait_port "$PORT_HTTP"

# ==============================================================================
# Round 1: tcpMux = true, wireProtocol = "v1", poolCount = 3
# ==============================================================================
info "=== Round 1: wire v1 + tcpMux=true + poolCount=3 ==="
start_bg frps "$FRPS" -c "$LAB_DIR/frps.toml"
wait_port "$PORT_FRPS"

socat -v -x "TCP-LISTEN:$PORT_SOCAT,reuseaddr,fork" "TCP:127.0.0.1:$PORT_FRPS" \
  >/dev/null 2>"$RUN_DIR/wire.log" &
echo $! >"$RUN_DIR/socat-v1.pid"
wait_port "$PORT_SOCAT"

start_bg frpc "$FRPC" -c "$LAB_DIR/frpc.toml"
wait_log frpc "start proxy success"
wait_log frps "new proxy \[web\] type \[tcp\] success"
wait_log_count frps "new work connection registered" 3
sleep 0.3

mux_conns="$(count_tcp_to_frps)"
info "Round 1（tcpMux=true, poolCount=3）curl 前 frps:$PORT_FRPS 上的 ESTABLISHED TCP 连接数 = $mux_conns"
if [[ "$mux_conns" -eq 1 ]]; then
  pass "tcpMux=true 时只建立了 1 条底层 TCP 连接（control 与 3 条预建 work conn 均为 yamux stream）"
else
  fail "期望 tcpMux=true 时底层 TCP 连接数为 1，实际为 $mux_conns"
fi

pre_pool_count="$(grep -c -- "new work connection registered" "$RUN_DIR/frps.log" || true)"
info "Round 1 curl 前 frps 日志中已注册工作连接数 = $pre_pool_count"
if [[ "$pre_pool_count" -eq 3 ]]; then
  pass "poolCount=3 时预建并注册了 3 条工作连接"
else
  fail "期望 poolCount=3 时预建工作连接数为 3，实际为 $pre_pool_count"
fi

resp1="$(curl -sS "http://127.0.0.1:$PORT_PROXY/")"
assert_contains "$resp1" "hello-lab07" "Round 1 穿透请求返回 hello-lab07"
sleep 0.5

post_pool_count="$(grep -c -- "new work connection registered" "$RUN_DIR/frps.log" || true)"
info "Round 1 curl 后 frps 日志中累计注册工作连接数 = $post_pool_count（消费 1 条后自动补 1 条）"
if [[ "$post_pool_count" -ge 4 ]]; then
  pass "消费工作连接后触发补池（累计 >= 4 条）"
else
  fail "期望 curl 后累计注册工作连接数 >= 4，实际为 $post_pool_count"
fi

wait_log frps "get work connection from pool"
pass "frps 日志中出现 get work connection from pool"

info "使用 decode/main.go 解析 .run/wire.log ..."
(cd "$LAB_DIR" && go run ./decode .run/wire.log >"$RUN_DIR/decoded-v1.txt")
decoded_v1="$(cat "$RUN_DIR/decoded-v1.txt")"
assert_contains "$decoded_v1" '"version"' "wire.log 解码后包含 Login 的 \"version\" 字段"
assert_contains "$decoded_v1" '"privilege_key"' "wire.log 解码后包含 Login 的 \"privilege_key\" 字段"
assert_contains "$decoded_v1" '"proxy_name"' "wire.log 解码后包含 StartWorkConn 的 \"proxy_name\" 字段"

stop_round
wait_port_free "$PORT_FRPS"
wait_port_free "$PORT_SOCAT"

# ==============================================================================
# Round 2: tcpMux = false, wireProtocol = "v1", poolCount = 3
# ==============================================================================
info "=== Round 2: wire v1 + tcpMux=false + poolCount=3 ==="
start_bg frps-nomux "$FRPS" -c "$LAB_DIR/frps-nomux.toml"
wait_port "$PORT_FRPS"

socat -v -x "TCP-LISTEN:$PORT_SOCAT,reuseaddr,fork" "TCP:127.0.0.1:$PORT_FRPS" \
  >/dev/null 2>"$RUN_DIR/wire-nomux.log" &
echo $! >"$RUN_DIR/socat-nomux.pid"
wait_port "$PORT_SOCAT"

start_bg frpc-nomux "$FRPC" -c "$LAB_DIR/frpc-nomux.toml"
wait_log frpc-nomux "start proxy success"
wait_log frps-nomux "new proxy \[web\] type \[tcp\] success"
wait_log_count frps-nomux "new work connection registered" 3
sleep 0.3

nomux_conns="$(count_tcp_to_frps)"
info "Round 2（tcpMux=false, poolCount=3）curl 前 frps:$PORT_FRPS 上的 ESTABLISHED TCP 连接数 = $nomux_conns"
if [[ "$nomux_conns" -eq 4 ]]; then
  pass "tcpMux=false 时建立了 4 条底层 TCP 连接（1 条 control + 3 条预建 work conn）"
else
  fail "期望 tcpMux=false 时底层 TCP 连接数为 4，实际为 $nomux_conns"
fi

resp2="$(curl -sS "http://127.0.0.1:$PORT_PROXY/")"
assert_contains "$resp2" "hello-lab07" "Round 2（tcpMux=false）穿透请求返回 hello-lab07"

stop_round
wait_port_free "$PORT_FRPS"
wait_port_free "$PORT_SOCAT"

# ==============================================================================
# Round 3: wire v2 + tcpMux = true + poolCount = 3
# ==============================================================================
info "=== Round 3: wire v2 + tcpMux=true + poolCount=3 ==="
start_bg frps "$FRPS" -c "$LAB_DIR/frps.toml"
wait_port "$PORT_FRPS"

socat -v -x "TCP-LISTEN:$PORT_SOCAT,reuseaddr,fork" "TCP:127.0.0.1:$PORT_FRPS" \
  >/dev/null 2>"$RUN_DIR/wire-v2.log" &
echo $! >"$RUN_DIR/socat-v2.pid"
wait_port "$PORT_SOCAT"

start_bg frpc-v2 "$FRPC" -c "$LAB_DIR/frpc-v2.toml"
wait_log frpc-v2 "start proxy success"
wait_log frps "new proxy \[web\] type \[tcp\] success"
wait_log_count frps "new work connection registered" 3
sleep 0.3

resp3="$(curl -sS "http://127.0.0.1:$PORT_PROXY/")"
assert_contains "$resp3" "hello-lab07" "Round 3（wire v2）穿透请求返回 hello-lab07"
sleep 0.5

info "使用 decode/main.go 解析 .run/wire-v2.log ..."
(cd "$LAB_DIR" && go run ./decode .run/wire-v2.log >"$RUN_DIR/decoded-v2.txt")
decoded_v2="$(cat "$RUN_DIR/decoded-v2.txt")"
assert_contains "$decoded_v2" "Wire V2 Magic" "wire-v2.log 包含 Wire V2 Magic"
assert_contains "$decoded_v2" "Frame=ClientHello(1)" "wire-v2.log 包含 ClientHello 帧"
assert_contains "$decoded_v2" "Frame=ServerHello(2)" "wire-v2.log 包含 ServerHello 帧"
assert_contains "$decoded_v2" "Msg=Login(1)" "wire-v2.log 包含 Login(1) 消息"
assert_contains "$decoded_v2" "Msg=StartWorkConn(8)" "wire-v2.log 包含 StartWorkConn(8) 消息"

pass "Lab07 全部验证通过！（tcpMux=true 连接数=$mux_conns vs tcpMux=false 连接数=$nomux_conns）"
