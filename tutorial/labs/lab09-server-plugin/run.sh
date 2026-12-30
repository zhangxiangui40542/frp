#!/usr/bin/env bash
source "$(dirname "$0")/../common/lib.sh"

trap stop_all EXIT

ensure_built

info "校验 TOML 配置文件..."
"$FRPS" verify -c "$LAB_DIR/frps.toml" >/dev/null
"$FRPC" verify -c "$LAB_DIR/frpc-ok.toml" >/dev/null
"$FRPC" verify -c "$LAB_DIR/frpc-bad-user.toml" >/dev/null
"$FRPC" verify -c "$LAB_DIR/frpc-bad-port.toml" >/dev/null
pass "全部配置文件 verify 通过"

info "编译纯标准库 HTTP 插件..."
(cd "$LAB_DIR/plugin" && go build -o "$RUN_DIR/lab09-plugin" .)
pass "插件编译成功"

info "准备本地测试 HTTP 服务目录..."
mkdir -p "$RUN_DIR/www"
echo "hello-lab09" >"$RUN_DIR/www/index.html"
start_bg backend python3 -m http.server 20950 --bind 127.0.0.1 --directory "$RUN_DIR/www"
wait_port 20950

info "启动 HTTP 插件服务 (20901) 与 frps (20900 / dashboard 20902)..."
start_bg plugin "$RUN_DIR/lab09-plugin" -addr 127.0.0.1:20901 -allow-users alice,bob -min-port 10000
wait_port 20901

start_bg frps "$FRPS" -c "$LAB_DIR/frps.toml"
wait_port 20900
wait_port 20902

# 场景 1：合法用户 + 合法端口
info "场景 1：启动合法客户端 (user=alice, remotePort=20910)..."
start_bg frpc-ok "$FRPC" -c "$LAB_DIR/frpc-ok.toml"
wait_log frpc-ok "start proxy success"

resp="$(curl -fsS --max-time 5 http://127.0.0.1:20910/)"
assert_contains "$resp" "hello-lab09" "合法用户 + 合法端口代理穿透成功"

# 校验 NewUserConn 日志
plugin_log="$(cat "$RUN_DIR/plugin.log")"
assert_contains "$plugin_log" "[NewUserConn]" "插件日志记录了 NewUserConn"
assert_contains "$plugin_log" "alice.lab09-ok" "NewUserConn 日志包含代理名 alice.lab09-ok"

# 校验 NewProxy 注入 metas -> frps API v2 返回 metadatas
api_resp="$(curl -fsS --max-time 5 -u admin:admin http://127.0.0.1:20902/api/v2/proxies/alice.lab09-ok)"
assert_contains "$api_resp" '"approved_by":"lab09"' "Dashboard API v2 可观测到插件注入的 approved_by=lab09"
assert_contains "$api_resp" '"env":"dev"' "Dashboard API v2 保留了客户端原有 metadatas.env=dev"

# 场景 2：非白名单用户登录被拒
info "场景 2：启动非白名单用户客户端 (user=mallory)..."
set +e
"$FRPC" -c "$LAB_DIR/frpc-bad-user.toml" >"$RUN_DIR/frpc-bad-user.log" 2>&1
bad_user_rc=$?
set -e
if [[ "$bad_user_rc" -ne 0 ]]; then
  pass "非白名单用户 frpc 退出码非 0 ($bad_user_rc)"
else
  fail "期望非白名单用户登录失败并退出，但退出码为 0"
fi
bad_user_log="$(cat "$RUN_DIR/frpc-bad-user.log")"
assert_contains "$bad_user_log" "not in whitelist" "非白名单用户日志包含 reject_reason"

# 场景 3：非法端口 remotePort=6000 被拒
info "场景 3：启动非法端口客户端 (user=alice, remotePort=6000)..."
start_bg frpc-bad-port "$FRPC" -c "$LAB_DIR/frpc-bad-port.toml"
wait_log frpc-bad-port "remotePort must be >= 10000"
bad_port_log="$(cat "$RUN_DIR/frpc-bad-port.log")"
assert_contains "$bad_port_log" "remotePort must be >= 10000" "remotePort=6000 被插件拒绝且日志包含 reject_reason"
stop_bg frpc-bad-port

pass "Lab09 所有断言全部通过！"
