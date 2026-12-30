# 第 3 章 代理类型全景

> **学习目标**：掌握 frp 支持的全部 8 种代理类型（`tcp` / `udp` / `http` / `https` / `tcpmux` / `stcp` / `sudp` / `xtcp`），能根据业务需求快速选型，并动手完成 HTTP 虚拟主机与 `stcp`/`xtcp` 实验
> **预计用时**：2 小时
> **前置**：[第 2 章 第一次穿透](02-first-tunnel.md)

## 1. 为什么需要它

如果所有服务都用 `type = "tcp"`：

- 10 个 Web 站点要占 10 个公网端口，访问地址全带着 `:6001`、`:6002`，既难记又难配防火墙；
- 内部数据库或管理后台直接开 `remotePort`，相当于把门敞开给全网扫描器；
- DNS、游戏联机、WireGuard 这类 UDP 服务根本跑不通；
- 大文件传输若全走 VPS 中转，会很快打满 VPS 的小带宽。

为此，frp 提供了 **8 种代理类型**（定义见 [pkg/config/v1/proxy.go](../../pkg/config/v1/proxy.go#L230-L239)），分别解决端口复用、协议感知、隐私访问和点对点直连问题。

## 2. 概念讲解

### 2.1 八种代理类型选型对照表

| 类型 | 传输层/协议 | 适用场景 | 需要公网业务端口吗？ | 需要 `visitor` 吗？ | 关键特征 |
|---|---|---|---|---|---|
| **`tcp`** | 任意 TCP | SSH、数据库、自定义 TCP、单端口 HTTP | **需要**（每个代理一个 `remotePort`） | 不需要 | 最简单通用，frp 不解析应用层协议 |
| **`udp`** | 任意 UDP | DNS、游戏、NTP、UDP 测试工具 | **需要**（每个代理一个 `remotePort`） | 不需要 | 受 `udpPacketSize`（默认 `1500`）影响，两端需一致 |
| **`http`** | HTTP/1.x | 多个 Web 站点共享同一个公网 HTTP 端口 | **共享**（`frps` 的 `vhostHTTPPort`） | 不需要 | 按 `Host` 和 `locations` 路由，支持 Basic Auth、改写请求/响应头 |
| **`https`** | TLS (HTTPS) | 多个 HTTPS 站点共享 `443`，VPS 不持私钥 | **共享**（`frps` 的 `vhostHTTPSPort`） | 不需要 | 只读取 TLS ClientHello 的 **SNI** 做路由并透传密文 |
| **`tcpmux`** | HTTP `CONNECT` | 在单个端口上复用多个 TCP 隧道（如 SSH 经 HTTP 代理穿透） | **共享**（`frps` 的 `tcpmuxHTTPConnectPort`） | 不需要 | 目前 `multiplexer` 仅支持 `"httpconnect"` |
| **`stcp`** | 加密 TCP（经 `frps` 中转） | SSH、DB、管理后台等**不愿暴露公网端口**的私密服务 | **不需要** | **需要** | 凭 `secretKey` 与 `allowUsers` 授权，流量经 `frps` 转发 |
| **`sudp`** | UDP（经 `frps` 中转） | 不愿暴露公网端口的私密 UDP 服务 | **不需要** | **需要** | 与 `stcp` 对称，只是底层换成 UDP |
| **`xtcp`** | P2P UDP（QUIC/KCP） | 大文件/远程桌面/内网同步等希望**不占 VPS 流量**的私密连接 | **不需要**（仅需 STUN + `frps` 信令） | **需要** | 尝试 NAT 打洞直连；失败率受 NAT 类型影响，建议配 `fallbackTo` |

> **记忆捷径**：按“谁来访问”分成三组：
> - **公开按端口**：`tcp`、`udp`
> - **公开按域名复用端口**：`http`、`https`、`tcpmux`
> - **私密仅授权方访问（Secret / P2P）**：`stcp`、`sudp`、`xtcp`

### 2.2 `http` 虚拟主机路由示意图

```mermaid
flowchart LR
  U1["Host: app.example.test<br/>Path: /"] --> V["frps<br/>vhostHTTPPort: 20380"]
  U2["Host: app.example.test<br/>Path: /secret/hello"] --> V
  U3["Host: docs.lab.local<br/>Path: /"] --> V
  V -->|"web-main"| B1["127.0.0.1:20350"]
  V -->|"web-secret (Basic Auth)"| B2["127.0.0.1:20351"]
  V -->|"web-docs (subDomainHost)"| B3["127.0.0.1:20352"]
```

核心字段一览（对应 [pkg/config/v1/proxy.go](../../pkg/config/v1/proxy.go#L316-L327)）：

- `customDomains = ["app.example.test"]`：完整域名匹配。
- `subdomain = "docs"`：配合 `frps.toml` 中的 `subDomainHost = "lab.local"`，实际匹配 `docs.lab.local`。
- `locations = ["/secret"]`：URL 前缀匹配，转发给后端时**保留原路径**，不会自动剥离前缀。
- `httpUser` / `httpPassword`：在 `frps` 侧做 HTTP Basic Auth，未带或错误时返回 `401 Unauthorized`（见 [pkg/util/vhost/http.go](../../pkg/util/vhost/http.go#L212-L231) 和 [L336](../../pkg/util/vhost/http.go#L336)）。
- `hostHeaderRewrite`：把转发到后端的 `Host` 头改写为目标值（适合只接受 `localhost` 或特定域名的后端应用）。
- `requestHeaders.set.*` / `responseHeaders.set.*`：增改请求头或响应头。

### 2.3 `stcp` vs `xtcp`（带 `fallbackTo` 回退）

```mermaid
flowchart LR
  App["本地 SSH/curl<br/>访问 127.0.0.1:20411"] --> XV["frpc-visitor<br/>xtcp visitor"]
  XV -->|"1. 尝试 P2P 打洞 (STUN + UDP)"| C["frpc-server<br/>p2p-web"]
  XV -.->|"2. 超时 (fallbackTimeoutMs)<br/>转接 fallbackTo"| SV["secret-web-fallback<br/>stcp visitor (bindPort = -1)"]
  SV -->|"3. 经 frps 中转"| S["frps"]
  S --> C2["frpc-server<br/>secret-web"]
  C --> L["127.0.0.1:20450"]
  C2 --> L
```

这里有两个非常实用的配置技巧：

- **`bindPort = -1`**：专用于接收其他 visitor 转接连接的“无端口” visitor，不占用本地监听端口。
- **`fallbackTo` + `fallbackTimeoutMs`**：`xtcp` 尝试打洞超过指定毫秒数（默认 `1000`）仍未连通时，自动把连接转交给指定的 `stcp` visitor 走 `frps` 中转（第 8 章会深入讲解 STUN 与 NAT 打洞原理）。

## 3. 动手实验

### 实验 A：[Lab03 HTTP 虚拟主机](../labs/lab03-http-vhost/)

```bash
cd tutorial/labs/lab03-http-vhost
./run.sh
./cleanup.sh
```

这个实验用单个 `vhostHTTPPort = 20380` 端口验证 `customDomains`、`subdomain` + `subDomainHost`、`locations`、Basic Auth（含 `401` 断言）和 `hostHeaderRewrite`，不需要购买域名或改 `/etc/hosts`，直接用 `curl -H "Host: ..."` 即可体验。

### 实验 B：[Lab04 私密访问 `stcp` 与 `xtcp`](../labs/lab04-stcp-xtcp/)

```bash
cd tutorial/labs/lab04-stcp-xtcp
./run.sh
./cleanup.sh
```

`run.sh` 会分别验证：
- 直接访问 `stcp` visitor（`127.0.0.1:20410`）成功返回 `hello-private-lab04`；
- 访问 `xtcp` visitor（`127.0.0.1:20411`）在本机/无公网 STUN 条件下超时（日志打印 `open tunnel timeout`），随后自动通过 `fallbackTo = "secret-web-fallback"` 回退到 `stcp` 并成功返回内容。

## 4. 深入一步

### 4.1 `allowUsers`：跨用户的私密代理访问控制

如果两台 `frpc` 配置了不同的全局 `user`（例如 `user = "alice"` 和 `user = "bob"`）：

- `stcp` / `sudp` / `xtcp` 代理默认**只允许同 `user` 的 visitor 访问**（见 [server/proxy/proxy.go](../../server/proxy/proxy.go#L210-L215)）。
- 如需跨用户授权，被访问端要显式配置 `allowUsers = ["bob"]`（或 `["*"]` 允许任意用户，前提是持有正确 `secretKey`）。
- 访问端 visitor 要配置 `serverUser = "alice"`。

### 4.2 `tcpmux` 的 `httpconnect` 模式

当你只有 1 个公网端口、又想穿透多条非 HTTP 的 TCP 协议（比如多台内网 SSH）时，可以在 `frps.toml` 开启 `tcpmuxHTTPConnectPort = 1337`，客户端配 `type = "tcpmux"`、`multiplexer = "httpconnect"`、`customDomains = ["host1"]`。客户端工具只需把目标代理设为 `frps:1337`（例如 SSH 的 `ProxyCommand` 配合 HTTP CONNECT）即可按域名分流到不同内网机器。

## 5. 常见坑 & 排错

- **`custom domain [...] should not belong to subdomain host [...]`**：当 `frps` 配置了 `subDomainHost = "lab.local"` 后，代理的 `customDomains` 不能填写 `*.lab.local`（见 [pkg/config/v1/validation/proxy.go](../../pkg/config/v1/validation/proxy.go#L73-L82)），否则注册失败。属于 `subDomainHost` 下的域名请改用 `subdomain = "xxx"`。
- **直接访问 `http://VPS_IP:20380/` 返回 404**：`vhostHTTPPort` 依赖 HTTP 请求头中的 `Host` 匹配路由，直接用 IP 访问不会命中域名规则。
- **以为 `https` 代理也能用 `locations` 或 Basic Auth**：不能。`frps` 对 `https` 代理不解密 TLS，只读 ClientHello 里的 SNI 做域名分流，看不到 HTTP 路径与请求头。需要在服务端或客户端终结 TLS（见第 4 章）。
- **把 `xtcp` 当成 100% 可靠的直连方案**：遇到对称型 NAT 或无公网 STUN 的环境（如本机回环、部分公司网络、Docker bridge），打洞必然超时；务必配 `fallbackTo` 兜底。
- **`udp` / `sudp` 丢包或截断**：确认两端 `udpPacketSize` 一致（默认 `1500`）。

## 6. 自测题

1. 想在不暴露公网业务端口的前提下给同事开放家里一台 Redis（TCP），但对方电脑上不能装任何软件（包括 `frpc`），能用 `stcp` 吗？
<details><summary>答案</summary>
不能。`stcp` 必须依赖访问端运行 `frpc` 的 `[[visitors]]` 角色在本地监听端口。如果对方不能装任何客户端，只能用 `tcp`（配强认证/firewall IP 白名单）或把服务改成 Web 界面并用 `https` + 鉴权暴露。
</details>

2. `http` 代理配置 `customDomains = ["a.example.com"]`、`locations = ["/api"]`，而后端服务监听的是 `/` 而不是 `/api`。访问 `http://a.example.com/api/users` 时，后端会收到 `/users` 还是 `/api/users`？
<details><summary>答案</summary>
后端会收到 `/api/users`。`locations` 仅用于前缀路由匹配，frp 不会自动剥离匹配的前缀。
</details>

3. 为什么 `https` 代理不能像 `http` 代理那样配置 `hostHeaderRewrite` 和 `httpUser`？
<details><summary>答案</summary>
因为 `https` 代理在 `frps` 上是纯 TLS 透传模式，`frps` 只读取 TLS 握手阶段明文的 SNI 字段用来选路由，不持有站点私钥、不解密 HTTP 报文，因此无法读取或修改 HTTP 请求头、路径和 Basic Auth。
</details>

---

**下一章**：[第 4 章 VPS 真机部署](04-deploy-on-vps.md)
