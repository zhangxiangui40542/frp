#!/usr/bin/env bash
source "$(dirname "$0")/../common/lib.sh"

COMPOSE=(docker compose -p frp-lab05 -f "$LAB_DIR/docker-compose.yml")

cleanup() {
  "${COMPOSE[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
  stop_all
}
trap cleanup EXIT

ensure_built

info "校验原始 VPS 部署模板"
"$FRPS" verify -c "$LAB_DIR/frps.toml"
"$FRPC" verify -c "$LAB_DIR/frpc.toml"

TOKEN="$(openssl rand -hex 16)"
DASH_PWD="$(openssl rand -hex 8)"
mkdir -p "$RUN_DIR/certs"

info "生成实验用自签 TLS 证书（CN=app.lab05.test）"
openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$RUN_DIR/certs/privkey.pem" \
  -out "$RUN_DIR/certs/fullchain.pem" \
  -days 1 -subj "/CN=app.lab05.test" \
  -addext "subjectAltName=DNS:app.lab05.test" >/dev/null 2>&1

info "由模板渲染模拟环境配置（端口映射到 205xx 段）"
sed \
  -e "s/YOUR_STRONG_TOKEN/${TOKEN}/g" \
  -e "s/YOUR_DASHBOARD_PASSWORD/${DASH_PWD}/g" \
  -e "s/^bindPort = 7000$/bindPort = 20500/" \
  -e "s/start = 6000, end = 6010/start = 20510, end = 20519/" \
  -e "s/^vhostHTTPSPort = 443$/vhostHTTPSPort = 20543/" \
  -e "s/^webServer.port = 7500$/webServer.port = 20501/" \
  "$LAB_DIR/frps.toml" >"$RUN_DIR/frps.toml"

sed \
  -e "s/YOUR_VPS_IP/frps/g" \
  -e "s/YOUR_STRONG_TOKEN/${TOKEN}/g" \
  -e "s/YOUR_DOMAIN/app.lab05.test/g" \
  -e "s/^serverPort = 7000$/serverPort = 20500/" \
  -e "s/^localIP = \"127.0.0.1\"$/localIP = \"home-web\"/" \
  -e "s/^localPort = 8080$/localPort = 20550/" \
  -e "s/^remotePort = 6000$/remotePort = 20510/" \
  -e "s/localAddr = \"127.0.0.1:8080\"/localAddr = \"home-web:20550\"/" \
  "$LAB_DIR/frpc.toml" >"$RUN_DIR/frpc.toml"

info "校验渲染后的模拟环境配置"
"$FRPS" verify -c "$RUN_DIR/frps.toml"
"$FRPC" verify -c "$RUN_DIR/frpc.toml"

info "启动 Docker 模拟拓扑（VPS=frps, 家里=home-web+frpc, 访客=visitor）"
"${COMPOSE[@]}" up -d

info "等待 frpc 启动 TCP 与 HTTPS 代理"
for ((i = 0; i < 150; i++)); do
  logs="$("${COMPOSE[@]}" logs frpc 2>/dev/null || true)"
  if [[ "$logs" == *"[home-web-tcp] start proxy success"* && "$logs" == *"[home-web-https] start proxy success"* ]]; then
    break
  fi
  sleep 0.1
done
logs="$("${COMPOSE[@]}" logs frpc 2>/dev/null || true)"
[[ "$logs" == *"[home-web-tcp] start proxy success"* && "$logs" == *"[home-web-https] start proxy success"* ]] \
  || fail "等待 frpc 注册 home-web-tcp / home-web-https 超时"

info "断言 1：visitor 无法访问绑定在 127.0.0.1 的 Dashboard (frps:20501)"
if "${COMPOSE[@]}" exec -T visitor wget -qO- -T 2 http://frps:20501/healthz >/dev/null 2>&1; then
  fail "Dashboard 不应该暴露给公网 visitor"
else
  pass "Dashboard 仅监听 127.0.0.1，visitor 无法直连"
fi

info "断言 2：visitor 经 TCP 穿透端口 frps:20510 访问成功"
tcp_resp="$("${COMPOSE[@]}" exec -T visitor wget -qO- -T 5 http://frps:20510/)"
assert_contains "$tcp_resp" "hello-from-home-lab05" "TCP 穿透访问成功"

info "断言 3：宿主机经 HTTPS 虚拟主机 (https2http 插件) 访问成功"
https_resp="$(curl -fsSk --max-time 5 --resolve app.lab05.test:20543:127.0.0.1 https://app.lab05.test:20543/)"
assert_contains "$https_resp" "hello-from-home-lab05" "HTTPS (https2http) 穿透访问成功"

info "Lab05 模拟部署验证通过"
