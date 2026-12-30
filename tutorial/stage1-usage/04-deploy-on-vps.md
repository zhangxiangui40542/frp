# 第 4 章 VPS 真机部署

> **学习目标**：掌握把 `frps` 部署到公网 VPS、把 `frpc` 部署到内网机器的完整生产实践（强 token、systemd、防火墙、Dashboard SSH 隧道、HTTPS 方案），并能用 Docker 模拟验证整套模板
> **预计用时**：1.5 小时
> **前置**：[第 3 章 代理类型全景](03-proxy-types.md)

## 1. 为什么需要它

在本机跑通实验只需要几行配置，但把 `frps` 真正挂到公网 VPS 上以后，环境立刻变复杂了：

- 公网上有全天候的端口扫描器和爆破脚本，弱 token 或裸露的 Dashboard 很容易被滥用；
- SSH 断开后前台进程会被杀掉，VPS 重启后需要自动拉起；
- 云服务器既有系统防火墙（`ufw`），又有控制台上的**安全组**，漏放一边就会“玄学不通”；
- 浏览器访问管理后台和 Web 服务普遍要求 HTTPS。

本章提供一套可以直接落地的部署模板（[Lab05](../labs/lab05-vps/)），并在本机用 Docker 模拟完整验证一次。

## 2. 概念讲解

### 2.1 生产部署拓扑与安全边界

```mermaid
flowchart LR
  subgraph INTERNET["公网"]
    User["外部用户"]
    Admin["运维 SSH 隧道<br/>ssh -L 7500:127.0.0.1:7500"]
  end
  subgraph VPS["公网 VPS（ufw + 云安全组）"]
    FW["放行: 7000/tcp, 443/tcp, 6000-6010/tcp<br/>禁止放行: 7500"]
    FRPS["frps (User=frp)<br/>tls.force = true"]
    DASH["Dashboard<br/>127.0.0.1:7500"]
  end
  subgraph HOME["家里 / 内网"]
    FRPC["frpc (User=frp)<br/>loginFailExit = false"]
    WEB["本地 Web :8080"]
  end

  User --> FW --> FRPS
  Admin -.->|"经 SSH 端口转发"| DASH
  FRPC -->|"TLS + 强 token"| FW
  FRPC --> WEB
```

### 2.2 关键部署要素

1. **获取二进制**：优先从 GitHub Releases 下载与 VPS CPU 架构匹配的包（`uname -m` 看 `x86_64`→`amd64` 或 `aarch64`→`arm64`），也可按[第 0 章](../00-environment.md)交叉编译。
2. **强随机 Token**：用 `openssl rand -hex 16` 生成 32 位十六进制字符串，填入两端的 `auth.token`（模板见 [lab05-vps/frps.toml](../labs/lab05-vps/frps.toml)）。
3. **非 root 运行与 `CAP_NET_BIND_SERVICE`**：创建专用系统用户 `frp` 运行服务。如果 `frps` 需要直接监听 `80`/`443` 等 `<1024` 特权端口，在 `frps.service` 里加上：
   ```ini
   User=frp
   Group=frp
   AmbientCapabilities=CAP_NET_BIND_SERVICE
   CapabilityBoundingSet=CAP_NET_BIND_SERVICE
   NoNewPrivileges=true
   ```
4. **开机自启与容错**：
   - `Restart=on-failure`、`RestartSec=5s`：进程异常退出后自动拉起。
   - `ExecStartPre=/usr/local/bin/frps verify -c /etc/frp/frps.toml`：启动前先校验配置，改错配置立即报错。
   - 内网 `frpc.toml` 设置 `loginFailExit = false`：防止路由器刚重启、外网未就绪时 `frpc` 首次登录失败直接退出。
5. **防火墙双层检查**：`ufw`（系统层）和云厂商安全组（虚拟网络层）都要放行 `bindPort` 和业务端口；Dashboard（`webServer.addr = "127.0.0.1"`）**绝不对外放行**，需要时通过 `ssh -N -L 7500:127.0.0.1:7500 user@YOUR_VPS_IP` 转发到本机浏览器访问。

### 2.3 两种 HTTPS 方案对比

| 维度 | 方案 A：`https` 代理 + `https2http` 插件（Lab05 模板默认） | 方案 B：VPS 上 Caddy/Nginx 反代 `vhostHTTPPort` |
|---|---|---|
| TLS 在哪终结 | 内网 `frpc` | 公网 VPS 的 Caddy/Nginx |
| 私钥存放在哪 | 内网机器（VPS 接触不到私钥） | VPS 上 |
| 证书自动续期 | 需在内网用 DNS-01（如 acme.sh / certbot）申请 | Caddy 原生自动申请/续期最省心 |
| `frps` 需要监听 443？ | 需要（配 `vhostHTTPSPort = 443` + `CAP_NET_BIND_SERVICE`） | 不需要（由 Caddy 占 `443`，反代到本地 `vhostHTTPPort`） |
| 能否用 `http` 级功能（Basic Auth、`locations`） | 不能（`frps` 只做 SNI 透传） | 可以（在 Caddy/Nginx 或 `frps` 的 HTTP 代理上配置） |

如果你有一台个人域名且希望最省事，方案 B（Caddy 监听 `443` 反代到 `frps` 的 `127.0.0.1:8080` `vhostHTTPPort`）体验最好；如果注重端到端保密、不想把私钥放到公网 VPS，就选方案 A（`https` + `https2http` 插件）。

## 3. 动手实验：[Lab05 VPS 部署与本地模拟](../labs/lab05-vps/)

> 由于实验环境无法连接你的真实 VPS，Lab05 同时提供了**可直接上真机的模板/systemd/排错清单**，以及一套用 Docker Compose 套用同一份模板的**本机冒烟验证**。

```bash
cd tutorial/labs/lab05-vps
./run.sh
./cleanup.sh
```

`run.sh` 会自动：
1. 对原始模板 `frps.toml` / `frpc.toml` 执行 `verify`；
2. 生成随机 token 和自签证书，将模板中的占位符（`YOUR_VPS_IP`、`YOUR_STRONG_TOKEN`、`YOUR_DOMAIN`）替换为模拟环境值并再次 `verify`；
3. 启动 Docker 模拟拓扑，断言：
   - 公网 `visitor` 无法访问绑定 `127.0.0.1` 的 Dashboard；
   - `visitor` 经强制 TLS 控制通道后的 TCP 代理访问成功；
   - 宿主机经 `https2http` 插件暴露的 HTTPS 代理访问成功。

真机部署请逐项对照 [lab05-vps/README.md](../labs/lab05-vps/README.md) 与 [lab05-vps/checklist.md](../labs/lab05-vps/checklist.md) 在你的 VPS 和家里机器上执行。

## 4. 深入一步：方案 B 的 Caddy 最小配置示例

如果选择让 VPS 上的 Caddy 负责 HTTPS 证书与反代，`frps.toml` 里只让 `vhostHTTPPort` 监听回环（或配合 `proxyBindAddr = "127.0.0.1"`，注意此时 TCP `remotePort` 也会只绑 `127.0.0.1`；若同时需要公网 TCP 端口，就保持 `proxyBindAddr = "0.0.0.0"` 并用防火墙拦截 `vhostHTTPPort` 直连）。Caddyfile 示例：

```caddyfile
app.example.com {
    reverse_proxy 127.0.0.1:8080
}
```

这里 `8080` 就是 `frps.toml` 的 `vhostHTTPPort`。`frpc` 只需声明 `type = "http"`、`customDomains = ["app.example.com"]`，无需在内网维护任何证书。

## 5. 常见坑 & 排错

完整排错清单见 [lab05-vps/checklist.md](../labs/lab05-vps/checklist.md)，这里列出最高频的 4 条：

- **只开了 `ufw`，忘了开云安全组**（或反过来）：从内网机器用 `timeout 3 bash -c '</dev/tcp/YOUR_VPS_IP/7000'` 测试 TCP 连通性。
- **把 Dashboard 绑成 `0.0.0.0` 并对外开放**：强烈建议保持 `webServer.addr = "127.0.0.1"` 并用 SSH `-L` 隧道访问。
- **误信“时间差超 15 分钟导致 `auth.token` 失败”**：在 frp **v0.73.0** 中，`auth.token` 校验直接使用客户端消息里的 `Timestamp` 计算签名（[pkg/auth/token.go](../../pkg/auth/token.go#L71-L76)），并不强制检查时间差。但 **TLS 证书有效期**与 **OIDC token 过期检查**仍强依赖系统时间，VPS 与内网机器依然应当开启 NTP 同步。
- **非 root 用户绑定 `443` 报错 `permission denied`**：检查 `frps.service` 中是否有 `AmbientCapabilities=CAP_NET_BIND_SERVICE`。

## 6. 自测题

1. 为什么推荐在 `frpc.toml` 中设置 `loginFailExit = false`？
<details><summary>答案</summary>
默认 `loginFailExit = true`，如果内网机器开机时宽带/DNS 尚未就绪，`frpc` 第一次登录失败就会直接退出；配合 systemd 时会不断崩溃重启。设为 `false` 后，`frpc` 会留在进程内按退避策略持续重试直到连上 `frps`。
</details>

2. 如果 `frps` 配置了 `transport.tls.force = true`，而内网 `frpc` 没有写任何 `transport.tls.*` 配置，还能连上吗？
<details><summary>答案</summary>
能。自 v0.50.0 起 `frpc` 默认 `transport.tls.enable = true`（[pkg/config/v1/client.go](../../pkg/config/v1/client.go#L184-L187)）。只有当 `frpc` 显式设置了 `transport.tls.enable = false` 时才会被 `frps` 拒绝。
</details>

3. 不修改 `frps.toml` 中 `webServer.addr = "127.0.0.1"` 的前提下，你如何从自己的笔记本电脑查看 VPS 上的 Dashboard？
<details><summary>答案</summary>
使用 SSH 本地端口转发：`ssh -N -L 7500:127.0.0.1:7500 user@YOUR_VPS_IP`，然后在笔记本浏览器访问 `http://127.0.0.1:7500`。这样管理接口不会直接暴露到公网。
</details>

---

**下一章**：[第 5 章 运维与安全](05-ops-and-security.md)
