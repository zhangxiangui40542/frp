#!/usr/bin/env bash
source "$(dirname "$0")/../common/lib.sh"

COMPOSE=(docker compose -p frp-lab02 -f "$LAB_DIR/docker-compose.yml")

cleanup() {
  "${COMPOSE[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
  stop_all
}
trap cleanup EXIT

ensure_built

info "校验配置文件"
"$FRPS" verify -c "$LAB_DIR/frps.toml"
"$FRPC" verify -c "$LAB_DIR/frpc.toml"

info "启动 Docker 三角色拓扑（public 与 internal lan 网络）"
"${COMPOSE[@]}" up -d

info "等待 frpc 完成代理注册"
for ((i = 0; i < 150; i++)); do
  if "${COMPOSE[@]}" logs frpc 2>/dev/null | grep -q "start proxy success"; then
    break
  fi
  sleep 0.1
done
"${COMPOSE[@]}" logs frpc | grep -q "start proxy success" \
  || fail "等待 frpc 日志出现 start proxy success 超时"

info "断言 1：visitor 直连内网 web:20250 必须失败（网络隔离）"
if "${COMPOSE[@]}" exec -T visitor wget -qO- -T 2 http://web:20250/ >/dev/null 2>&1; then
  fail "visitor 不应该能够直连内网 web:20250"
else
  pass "visitor 无法直连内网 web:20250（隔离生效）"
fi

info "断言 2：visitor 经 frps:20210 穿透访问内网 web 成功"
resp="$("${COMPOSE[@]}" exec -T visitor wget -qO- -T 5 http://frps:20210/)"
assert_contains "$resp" "hello-from-lan-lab02" "visitor 经 frps:20210 访问成功"

info "断言 3：宿主机经映射端口 127.0.0.1:20210 访问内网 web 成功"
host_resp="$(curl -fsS --max-time 5 http://127.0.0.1:20210/)"
assert_contains "$host_resp" "hello-from-lan-lab02" "宿主机经 127.0.0.1:20210 访问成功"

info "Lab02 全部验证通过"
