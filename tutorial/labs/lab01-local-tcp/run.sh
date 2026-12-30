#!/usr/bin/env bash
source "$(dirname "$0")/../common/lib.sh"

trap stop_all EXIT

ensure_built

info "校验配置文件"
"$FRPS" verify -c "$LAB_DIR/frps.toml"
"$FRPC" verify -c "$LAB_DIR/frpc.toml"

mkdir -p "$RUN_DIR/www"
MARKER="hello-frp-lab01"
echo "$MARKER" >"$RUN_DIR/www/index.html"

info "启动本地 HTTP 服务 (127.0.0.1:20150)"
start_bg backend python3 -m http.server 20150 --bind 127.0.0.1 --directory "$RUN_DIR/www"
wait_port 20150

info "启动 frps (bindPort 20100)"
start_bg frps "$FRPS" -c "$LAB_DIR/frps.toml"
wait_port 20100

info "启动 frpc（将 127.0.0.1:20150 映射到 127.0.0.1:20110）"
start_bg frpc "$FRPC" -c "$LAB_DIR/frpc.toml"
wait_log frpc "start proxy success"
wait_port 20110

info "验证通过穿透端口 20110 访问本地服务"
resp="$(curl -fsS --max-time 5 http://127.0.0.1:20110/)"
assert_contains "$resp" "$MARKER" "经 frps 穿透端口 20110 访问返回预期内容"

info "Lab01 全部验证通过"
