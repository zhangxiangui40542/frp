#!/usr/bin/env bash
source "$(dirname "$0")/../common/lib.sh"

trap stop_all EXIT

ensure_built

info "校验配置文件"
"$FRPS" verify -c "$LAB_DIR/frps.toml"
"$FRPC" verify -c "$LAB_DIR/frpc.toml"

info "启动 4 个本地后端服务 (20350-20353)"
start_bg backend-main python3 "$LAB_DIR/backend.py" 20350 main-app
start_bg backend-secret python3 "$LAB_DIR/backend.py" 20351 secret-area
start_bg backend-docs python3 "$LAB_DIR/backend.py" 20352 docs-subdomain
start_bg backend-rewrite python3 "$LAB_DIR/backend.py" 20353 rewrite-target
wait_port 20350
wait_port 20351
wait_port 20352
wait_port 20353

info "启动 frps (bindPort 20300, vhostHTTPPort 20380)"
start_bg frps "$FRPS" -c "$LAB_DIR/frps.toml"
wait_port 20300
wait_port 20380

info "启动 frpc"
start_bg frpc "$FRPC" -c "$LAB_DIR/frpc.toml"
for name in web-main web-secret web-docs web-rewrite; do
  wait_log frpc "\[$name\] start proxy success"
done

info "断言 1：customDomains 路由 (Host: app.example.test /)"
resp="$(curl -fsS --max-time 5 -H "Host: app.example.test" http://127.0.0.1:20380/)"
assert_contains "$resp" "backend=main-app" "customDomains 命中 main-app"

info "断言 2：locations + Basic Auth 未授权必须返回 401"
code="$(curl -sS --max-time 5 -o /dev/null -w "%{http_code}" -H "Host: app.example.test" http://127.0.0.1:20380/secret/hello)"
[[ "$code" == "401" ]] && pass "未提供账号密码访问 /secret/hello 返回 401" \
  || fail "期望 401，实际 HTTP 状态码为 $code"

info "断言 3：locations + Basic Auth 授权后命中 secret-area"
resp="$(curl -fsS --max-time 5 -u admin:secret -H "Host: app.example.test" http://127.0.0.1:20380/secret/hello)"
assert_contains "$resp" "backend=secret-area" "Basic Auth 认证通过并命中 secret-area"
assert_contains "$resp" "path=/secret/hello" "请求路径完整转发到后端"

info "断言 4：subdomain + subDomainHost 路由 (Host: docs.lab.local)"
resp="$(curl -fsS --max-time 5 -H "Host: docs.lab.local" http://127.0.0.1:20380/)"
assert_contains "$resp" "backend=docs-subdomain" "subdomain 命中 docs-subdomain"

info "断言 5：hostHeaderRewrite 改写请求头 Host"
resp="$(curl -fsS --max-time 5 -H "Host: rewrite.example.test" http://127.0.0.1:20380/)"
assert_contains "$resp" "backend=rewrite-target" "rewrite.example.test 命中 rewrite-target"
assert_contains "$resp" "host=internal.service.local" "后端收到改写后的 Host: internal.service.local"

info "Lab03 全部验证通过"
