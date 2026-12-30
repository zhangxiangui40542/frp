#!/usr/bin/env bash
source "$(dirname "$0")/../common/lib.sh"

trap stop_all EXIT

ensure_built

info "校验 TOML 配置..."
"$FRPS" verify -c "$LAB_DIR/frps.toml" >/dev/null
"$FRPC" verify -c "$LAB_DIR/frpc.toml" >/dev/null
pass "配置文件 verify 通过"

info "编译结业项目 starter 插件..."
(cd "$LAB_DIR/starter" && go build -o "$RUN_DIR/lab12-starter" .)
pass "starter 插件编译成功"

info "启动本地 HTTP 服务 (21250)、starter 插件 (21201)、frps (21200) 和 frpc..."
mkdir -p "$RUN_DIR/www"
echo "hello-lab12-starter" >"$RUN_DIR/www/index.html"
start_bg backend python3 -m http.server 21250 --bind 127.0.0.1 --directory "$RUN_DIR/www"
wait_port 21250

start_bg plugin "$RUN_DIR/lab12-starter" -addr 127.0.0.1:21201
wait_port 21201

start_bg frps "$FRPS" -c "$LAB_DIR/frps.toml"
wait_port 21200
wait_port 21202

start_bg frpc "$FRPC" -c "$LAB_DIR/frpc.toml"
wait_log frpc "start proxy success"
wait_port 21210

resp="$(curl -fsS --max-time 5 http://127.0.0.1:21210/)"
assert_contains "$resp" "hello-lab12-starter" "starter 骨架链路冒烟通过"

plugin_log="$(cat "$RUN_DIR/plugin.log")"
assert_contains "$plugin_log" "[Login]" "starter 收到 Login 请求"
assert_contains "$plugin_log" "[NewProxy]" "starter 收到 NewProxy 请求"
assert_contains "$plugin_log" 'plan="free"' "starter 收到客户端上报的 metas.plan=free"
assert_contains "$plugin_log" "[NewUserConn]" "starter 收到 NewUserConn 请求"

pass "Lab12 starter 冒烟验证通过！接下来请打开 starter/main.go 完成 TODO。"
