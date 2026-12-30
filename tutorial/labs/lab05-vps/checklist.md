# VPS 部署排错清单

当 `frpc` 连不上 VPS 或外网访问不通穿透端口时，按以下顺序逐项排查。

## 1. 端口不通（最常见）

- [ ] **云厂商安全组 / 防火墙**：阿里云、腾讯云、AWS、Oracle Cloud 等都有独立于系统防火墙的“安全组”，必须同时放行 `bindPort`（默认 `7000/tcp`）及业务端口（如 `443/tcp` 或 `allowPorts` 范围）。
- [ ] **系统防火墙（ufw / firewalld / nftables）**：
  ```bash
  sudo ufw status verbose
  sudo ss -ltnp | grep frps
  ```
  如果 `ss` 看到 `127.0.0.1:6000` 而非 `0.0.0.0:6000` / `[::]:6000`，检查 `proxyBindAddr` 是否被误设为了 `127.0.0.1`。
- [ ] **allowPorts 限制**：若 `frpc` 日志出现 `port not allowed`，核对 `frps.toml` 中的 `allowPorts` 与 `maxPortsPerClient`。
- [ ] **本机连通性测试**：从内网机器测试 VPS 的 `bindPort`：
  ```bash
  timeout 3 bash -c '</dev/tcp/YOUR_VPS_IP/7000' && echo "reachable" || echo "blocked"
  ```

## 2. Token 不一致 / 鉴权失败

- [ ] 典型日志：`token in login doesn't match token from configuration`（见 [pkg/auth/token.go](../../../pkg/auth/token.go#L72-L74)）。
- [ ] 核对两端 `auth.method` 是否一致（默认 `"token"`），`auth.token` 是否有隐藏空格、换行或引号问题。
- [ ] 如果使用 `auth.tokenSource.type = "file"`，注意它与 `auth.token` 互斥，且运行时用户 `frp` 需要有读取该文件的权限（`chmod 600` + `chown frp:frp`）。

## 3. 系统时间偏差

- [ ] **对 `auth.token` 的影响（重要勘误）**：部分旧文章称“时间差超过 15 分钟会鉴权失败”，但在 **frp v0.73.0** 中，`auth.token` 校验直接使用客户端上报的 `Timestamp` 计算签名（[pkg/auth/token.go](../../../pkg/auth/token.go#L71-L76)），**不再强制校验时间戳偏差**。
- [ ] **真正会受时间偏差影响的地方**：
  - **TLS 证书校验**：启用 `trustedCaFile` 或 `useSystemCa` 时，证书 `NotBefore`/`NotAfter` 校验失败会断开连接。
  - **OIDC 认证**：JWT 的 `exp` 过期检查（除非 `auth.oidc.skipExpiryCheck = true`）。
  - **日志排查**：两端日志时间对不上会增加排错成本。
- [ ] 检查并启用 NTP：
  ```bash
  timedatectl status
  ```

## 4. TLS 配置错误

- [ ] **frp v0.50+ 默认开启 TLS**：`frpc` 默认 `transport.tls.enable = true`。如果 `frps` 配了 `transport.tls.force = true`，而 `frpc` 显式设了 `false`，握手会被服务端拒绝。
- [ ] **证书校验行为**：如果 `frpc` 既未配置 `trustedCaFile` 也未启用 `useSystemCa = true`，客户端默认跳过服务端证书校验（见 [pkg/transport/tls.go](../../../pkg/transport/tls.go#L169-L202)）。一旦配置了任一信任源，就会严格校验证书链与域名（`serverName` 默认等于 `serverAddr`，用 IP 连接但证书签给域名时需显式设置 `transport.tls.serverName`）。
- [ ] **双向 TLS**：只要 `frps` 设置了 `transport.tls.trustedCaFile`，就会强制开启 `force = true` 并要求客户端提供受信任的证书（`certFile` + `keyFile`）。

## 5. 防火墙与特权端口

- [ ] 使用非 root 用户 `User=frp` 监听 `80`/`443` 时，若 systemd 单元缺少 `AmbientCapabilities=CAP_NET_BIND_SERVICE`，`frps` 会报 `bind: permission denied`。
- [ ] Dashboard（`webServer.addr`）必须保持 `"127.0.0.1"`，**不要**在 ufw / 安全组中放行 `7500`，改用 SSH 隧道访问：
  ```bash
  ssh -N -L 7500:127.0.0.1:7500 user@YOUR_VPS_IP
  ```
- [ ] `frpc.toml` 中的 `loginFailExit = false` 可避免开机网络未就绪时 `frpc` 直接退出触发 systemd 反复重启。

## 6. 版本与配置格式差异

- [ ] 核对两端版本：`frps --version` 与 `frpc --version` 建议保持一致（本教程为 `0.73.0`）。
- [ ] **TOML v1 vs 旧版 INI**：本仓库默认严格模式（`--strict-config=true`），旧版 INI 字段（如 `server_addr`、`dashboard_port`）在 TOML 中会报错，启动前先跑：
  ```bash
  frps verify -c /etc/frp/frps.toml
  frpc verify -c /etc/frp/frpc.toml
  ```
- [ ] **Prometheus 配置变化**：`enablePrometheus = true` 在 v0.73.0 已废弃（仅在 `webServer` 暴露 `/metrics`）；新部署请改用独立的 `metricsServer.port`。
- [ ] 查看实时日志：
  ```bash
  sudo journalctl -u frps -f
  sudo journalctl -u frpc -f
  ```
