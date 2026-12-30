#!/usr/bin/env bash
source "$(dirname "$0")/../common/lib.sh"

trap stop_all EXIT

ensure_built

info "校验配置文件"
"$FRPS" verify -c "$LAB_DIR/frps.toml"
"$FRPC" verify -c "$LAB_DIR/frpc-server.toml"
"$FRPC" verify -c "$LAB_DIR/frpc-visitor.toml"

mkdir -p "$RUN_DIR/www"
MARKER="hello-private-lab04"
echo "$MARKER" >"$RUN_DIR/www/index.html"

info "启动本地私密 HTTP 服务 (127.0.0.1:20450)"
start_bg backend python3 -m http.server 20450 --bind 127.0.0.1 --directory "$RUN_DIR/www"
wait_port 20450

info "启动 frps (bindPort 20400，注意没有为 stcp/xtcp 开放任何公网数据端口)"
start_bg frps "$FRPS" -c "$LAB_DIR/frps.toml"
wait_port 20400

info "启动被访问端 frpc-server"
start_bg frpc-server "$FRPC" -c "$LAB_DIR/frpc-server.toml"
wait_log frpc-server "\[secret-web\] start proxy success"
wait_log frpc-server "\[p2p-web\] start proxy success"

info "启动访问端 frpc-visitor"
start_bg frpc-visitor "$FRPC" -c "$LAB_DIR/frpc-visitor.toml"
wait_log frpc-visitor "\[secret-web-visitor\] start visitor success"
wait_log frpc-visitor "\[secret-web-fallback\] start visitor success"
wait_log frpc-visitor "\[p2p-web-visitor\] start visitor success"
wait_port 20410
wait_port 20411

info "断言 1：通过 stcp visitor (127.0.0.1:20410) 访问私密服务"
resp="$(curl -fsS --max-time 5 http://127.0.0.1:20410/)"
assert_contains "$resp" "$MARKER" "stcp visitor 经 frps 访问成功"

info "断言 2：通过 xtcp visitor (127.0.0.1:20411) 访问（打洞不可用时自动 fallback 到 stcp）"
xtcp_resp="$(curl -fsS --max-time 10 http://127.0.0.1:20411/)"
assert_contains "$xtcp_resp" "$MARKER" "xtcp visitor（含 fallbackTo stcp）访问成功"

info "检查 xtcp 日志（记录是否发生 P2P 打洞或回退）"
grep -E "fallback|transfer|tunnel|punch|nathole|stun" "$RUN_DIR/frpc-visitor.log" || true

info "Lab04 全部验证通过"
