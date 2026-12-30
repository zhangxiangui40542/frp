#!/usr/bin/env bash
source "$(dirname "$0")/../common/lib.sh"

trap stop_all EXIT

ensure_built

info "校验原始配置文件"
"$FRPS" verify -c "$LAB_DIR/frps.toml"
"$FRPC" verify -c "$LAB_DIR/frpc.toml"

mkdir -p "$RUN_DIR/www" "$RUN_DIR/files"
echo "hello-main-lab06" >"$RUN_DIR/www/index.html"
echo "hello-static-file-lab06" >"$RUN_DIR/files/hello.txt"

# 生成绝对路径副本，确保从任意工作目录执行都指向本实验 .run/
sed "s|localPath = \"./.run/files\"|localPath = \"$RUN_DIR/files\"|" \
  "$LAB_DIR/frpc.toml" >"$RUN_DIR/frpc.toml"
"$FRPC" verify -c "$RUN_DIR/frpc.toml"

info "启动本地后端 HTTP 服务 (127.0.0.1:20650)"
start_bg backend python3 -m http.server 20650 --bind 127.0.0.1 --directory "$RUN_DIR/www"
wait_port 20650

info "启动 frps (bindPort 20600, webServer 20601, metricsServer 20603)"
start_bg frps "$FRPS" -c "$LAB_DIR/frps.toml"
wait_port 20600
wait_port 20601
wait_port 20603

info "启动 frpc (webServer 20602)"
start_bg frpc "$FRPC" -c "$RUN_DIR/frpc.toml"
wait_log frpc "\[web-main\] start proxy success"
wait_log frpc "\[static-files\] start proxy success"
wait_port 20602
wait_port 20610
wait_port 20611

info "断言 1：基础 TCP 穿透与 static_file 插件文件下载"
main_resp="$(curl -fsS --max-time 5 http://127.0.0.1:20610/)"
assert_contains "$main_resp" "hello-main-lab06" "TCP 代理 web-main 访问成功"

unauth_code="$(curl -sS --max-time 5 -o /dev/null -w "%{http_code}" http://127.0.0.1:20611/files/hello.txt)"
[[ "$unauth_code" == "401" ]] && pass "static_file 未认证返回 401" \
  || fail "static_file 期望 401，实际 $unauth_code"

file_resp="$(curl -fsS --max-time 5 -u demo:demo http://127.0.0.1:20611/files/hello.txt)"
assert_contains "$file_resp" "hello-static-file-lab06" "static_file 插件下载 hello.txt 成功"

info "断言 2：frps Dashboard API (/api/serverinfo)"
serverinfo="$(curl -fsS --max-time 5 -u admin:admin http://127.0.0.1:20601/api/serverinfo)"
assert_contains "$serverinfo" '"bindPort":20600' "Dashboard API /api/serverinfo 返回 bindPort:20600"
assert_contains "$serverinfo" '"clientCounts":1' "Dashboard API /api/serverinfo 显示 1 个在线客户端"

info "断言 3：metricsServer (/healthz 免认证，/metrics 需独立认证且含 frp_ 指标)"
health_code="$(curl -sS --max-time 5 -o /dev/null -w "%{http_code}" http://127.0.0.1:20603/healthz)"
[[ "$health_code" == "200" ]] && pass "metricsServer /healthz 免认证返回 200" \
  || fail "metricsServer /healthz 期望 200，实际 $health_code"

metrics_unauth="$(curl -sS --max-time 5 -o /dev/null -w "%{http_code}" http://127.0.0.1:20603/metrics)"
[[ "$metrics_unauth" == "401" ]] && pass "metricsServer /metrics 未认证返回 401" \
  || fail "metricsServer /metrics 期望 401，实际 $metrics_unauth"

metrics="$(curl -fsS --max-time 5 -u monitor:monitor http://127.0.0.1:20603/metrics)"
assert_contains "$metrics" "frp_server_client_counts 1" "Prometheus 指标包含 frp_server_client_counts 1"
assert_contains "$metrics" 'frp_server_proxy_counts{type="tcp"} 2' "Prometheus 指标包含 frp_server_proxy_counts{type=\"tcp\"} 2"
assert_contains "$metrics" "frp_server_traffic_out" "Prometheus 指标包含 frp_server_traffic_out"

info "断言 4：frpc status 查看代理状态"
status_out="$("$FRPC" status -c "$RUN_DIR/frpc.toml")"
assert_contains "$status_out" "web-main" "frpc status 包含 web-main"
assert_contains "$status_out" "static-files" "frpc status 包含 static-files"
echo "$status_out"

info "断言 5：动态修改配置并执行 frpc reload 热重载"
old_pid="$(cat "$RUN_DIR/frpc.pid")"
cat >>"$RUN_DIR/frpc.toml" <<'EOF'

[[proxies]]
name = "web-reloaded"
type = "tcp"
localIP = "127.0.0.1"
localPort = 20650
remotePort = 20612
EOF
"$FRPC" verify -c "$RUN_DIR/frpc.toml"
reload_out="$("$FRPC" reload -c "$RUN_DIR/frpc.toml")"
assert_contains "$reload_out" "reload success" "frpc reload 返回 reload success"

wait_log frpc "\[web-reloaded\] start proxy success"
wait_port 20612
reloaded_resp="$(curl -fsS --max-time 5 http://127.0.0.1:20612/)"
assert_contains "$reloaded_resp" "hello-main-lab06" "热重载新增代理 web-reloaded (20612) 生效"

new_pid="$(cat "$RUN_DIR/frpc.pid")"
[[ "$old_pid" == "$new_pid" ]] && pass "frpc 进程 PID 未变化（$old_pid），确认是无重启热重载" \
  || fail "frpc PID 发生了变化：$old_pid -> $new_pid"

status_after="$("$FRPC" status -c "$RUN_DIR/frpc.toml")"
assert_contains "$status_after" "web-reloaded" "reload 后 frpc status 显示 web-reloaded"

info "Lab06 全部验证通过"
