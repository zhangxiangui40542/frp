# 第 5 章 运维与安全

> **学习目标**：掌握 frp 的核心安全加固手段（认证、TLS、端口限制、加密压缩）、可观测能力（Dashboard、admin UI、`metricsServer` 与 Prometheus）、日常运维（`status` / `reload`、限速、负载均衡、健康检查）以及内置客户端插件的用法
> **预计用时**：1.5 小时
> **前置**：[第 4 章 VPS 真机部署](04-deploy-on-vps.md)

## 1. 为什么需要它

服务部署上线后，很快就会遇到“第 2 天的问题”：

- 明文把 token 写进配置不够安全，多团队接入需要更好的认证方式；
- 某个代理突然连不上，不知道是本地挂了还是隧道断了；
- 需要接入 Prometheus 监控流量和在线连接数；
- 想新增一条代理，不想因为重启 `frpc` 断掉其他正在使用的 SSH/数据库长连接；
- 只是想临时共享一个目录或开个 SOCKS5 代理，不想额外装 Nginx / Dante。

这一章把这些常用运维与安全能力一次串起来，并用 [Lab06](../labs/lab06-dashboard-metrics/) 验证核心功能。

## 2. 概念讲解

### 2.1 认证与传输安全

#### （1）认证：`token` / `tokenSource` / `oidc`

- **`auth.method = "token"`（默认）**：两端配置相同的 `auth.token`。可用 `auth.additionalScopes = ["HeartBeats", "NewWorkConns"]` 把鉴权扩展到心跳与新建工作连接。
- **`auth.tokenSource`（与 `auth.token` 互斥）**：不想把 token 明文写进主配置时，可从文件或命令动态读取（见 [pkg/config/v1/value_source.go](../../pkg/config/v1/value_source.go#L31-L74)）：
  ```toml
  auth.tokenSource.type = "file"
  auth.tokenSource.file.path = "/etc/frp/token"
  ```
  `type = "exec"` 属于不安全特性，必须额外传 `--allow-unsafe=TokenSourceExec` 才允许启用（见 [pkg/config/v1/validation/auth.go](../../pkg/config/v1/validation/auth.go#L35)）。
- **`auth.method = "oidc"`**：适合企业已有身份提供商（IdP）的场景。`frps` 配置 `auth.oidc.issuer`、`audience` 校验 JWT，`frpc` 配置 `clientID`、`clientSecret`、`tokenEndpointURL` 获取短期令牌（也可通过 `trustedCaFile` / `proxyURL` 访问内网 IdP）。

#### （2）TLS（`transport.tls.*`）

有一个容易被忽略的安全细节（见 [pkg/transport/tls.go](../../pkg/transport/tls.go#L169-L202)）：

- `frpc` 默认 `transport.tls.enable = true`，流量是加密的；
- **但如果既没配 `trustedCaFile` 也没设 `useSystemCa = true`，客户端默认跳过服务端证书校验**（`InsecureSkipVerify = true`），只能防被动窃听，不能防主动中间人攻击！
- 生产加固建议：
  - 自签 CA：`frps` 配置 `certFile`/`keyFile`，`frpc` 配置 `trustedCaFile`（及证书不匹配 `serverAddr` 时的 `serverName`）；
  - 公网 CA 证书：`frpc` 设置 `transport.tls.useSystemCa = true`（仅 `frpc` 的 `transport.tls` 支持，可与 `trustedCaFile` 叠加）；
  - 双向 TLS（mTLS）：`frps` 配置 `transport.tls.trustedCaFile` 后会自动强制 `force = true` 并校验客户端证书（[pkg/config/v1/server.go](../../pkg/config/v1/server.go#L199-L201)）；
  - 服务端加 `transport.tls.force = true` 拒绝明文客户端。

#### （3）端口与客户端配额

```toml
# frps.toml
allowPorts = [
  { start = 6000, end = 6010 },
  { single = 7001 }
]
maxPortsPerClient = 5
```

- `allowPorts` 限制 `frpc` 允许绑定的 TCP/UDP `remotePort`，防止被控客户端随意占用敏感端口。
- `maxPortsPerClient` 限制单个客户端最多占用多少个端口（`0` 表示不限制）。

### 2.2 可观测性：Dashboard、`admin UI` 与 Prometheus

```mermaid
flowchart LR
  S["frps"] --> WS["webServer (:20601)<br/>Dashboard 页面 + /api/*"]
  S --> MS["metricsServer (:20603)<br/>/healthz (免认证)<br/>/metrics (独立认证)"]
  C["frpc"] --> CWS["webServer (:20602)<br/>admin UI + /api/status /api/reload"]
  CLI["frpc status / reload / stop"] -->|"HTTP Basic Auth"| CWS
  PROM["Prometheus"] -->|"抓取 frp_* 指标"| MS
```

> **重要：`enablePrometheus` 与 `metricsServer.*` 的真实关系（v0.73.0）**
> 经核实仓库源码（[server/api_router.go](../../server/api_router.go#L35-L37) 和 [server/service.go](../../server/service.go#L407-L445)）：
> - **`enablePrometheus = true` 已废弃**：它只在 `webServer` 监听端口上挂载 `/metrics`，且必须同时开启 `webServer.port` 才会启用 Prometheus 采集器。
> - **`metricsServer.port` 是新的推荐方式**：配置一个独立的监控端口，它**会自动启用 `frp_` 业务指标**（无需再写 `enablePrometheus`），其中 `/healthz` 免认证供探针使用，`/metrics`（及可选 `metricsServer.pprofEnable = true` 的 `/debug/pprof/*`）使用独立的 `metricsServer.user`/`password` 与 TLS。
> - 在 `frpc` 上同样可以配置 `metricsServer.port`，但它只暴露 Go 运行时指标和 `/healthz`，**不含**业务代理流量指标（见 [conf/frpc_full_example.toml](../../conf/frpc_full_example.toml#L86-L88)）。

常用 `frps` API 路径（见 [server/api_router.go](../../server/api_router.go#L42-L60)）：
- V1：`/api/serverinfo`（[APIServerInfo](../../server/http/controller.go#L60)）、`/api/proxy/{type}`、`/api/proxy/{type}/{name}`、`/api/traffic/{name}`、`/api/clients`
- V2：`/api/v2/system/info`、`/api/v2/clients`、`/api/v2/proxies`、`/api/v2/users`

核心 Prometheus 指标（定义见 [pkg/metrics/prometheus/server.go](../../pkg/metrics/prometheus/server.go#L244-L280)）：`frp_server_client_counts`、`frp_server_proxy_counts`、`frp_server_proxy_counts_detailed`、`frp_server_connection_counts`、`frp_server_traffic_in`、`frp_server_traffic_out`。

> 注：如果编译时带了 `noweb` tag（未先运行 `make web`），Dashboard 的 HTML 页面未内嵌，但所有 HTTP API 与 `metricsServer` 均正常工作。

### 2.3 热重载与客户端管理命令

只要 `frpc.toml` 开启了 `webServer.port`（默认监听 `127.0.0.1`），就能用 CLI 直接管理运行中的 `frpc`（见 [cmd/frpc/sub/admin.go](../../cmd/frpc/sub/admin.go#L35-L146) 与 [client/api_router.go](../../client/api_router.go#L36-L42)）：

- `frpc status -c frpc.toml`：查看所有代理的 `Status`、`LocalAddr`、`Plugin`、`RemoteAddr`、`Error`。
- `frpc reload -c frpc.toml`：调用 `GET /api/reload`，按新配置文件增量增删改代理，**不重启进程**、不影响未变更的长连接。
- `frpc stop -c frpc.toml`：优雅停止运行中的 `frpc`。

### 2.4 内置客户端插件

在 `[[proxies]]` 中定义 `[proxies.plugin]` 后，连接由插件直接处理，`localIP` / `localPort` 会被忽略（见 [pkg/config/v1/validation/proxy.go](../../pkg/config/v1/validation/proxy.go#L42-L46)）。常用插件（完整列表见 [pkg/config/v1/proxy_plugin.go](../../pkg/config/v1/proxy_plugin.go#L24-L35)）：

| 插件 `type` | 用途 | 关键参数 |
|---|---|---|
| `static_file` | 把本地目录直接变成 HTTP 文件服务 | `localPath`、`stripPrefix`、`httpUser`、`httpPassword` |
| `socks5` | 在内网机器上暴露 SOCKS5 代理 | `username`、`password` |
| `http_proxy` | 在内网机器上暴露 HTTP 正向代理 | `httpUser`、`httpPassword` |
| `unix_domain_socket` | 转发本地 Unix Socket（如 Docker socket） | `unixPath` |
| `https2http` / `https2https` | 在 `frpc` 侧终结 HTTPS 并转发到本地 HTTP/HTTPS | `localAddr`、`crtPath`、`keyPath`、`hostHeaderRewrite` |
| `http2https` / `http2http` | HTTP 请求改写头/协议后转给本地服务 | `localAddr`、`hostHeaderRewrite`、`requestHeaders` |
| `tls2raw` | 在 `frpc` 侧剥离 TLS 后转给原始 TCP 服务 | `localAddr`、`crtPath`、`keyPath` |
| `virtual_net` | 实验性虚拟组网插件 | 需配合 `featureGates = { VirtualNet = true }` |

> 安全提示：向公网暴露 `socks5` / `http_proxy` 时**务必**设置强密码，或搭配 `stcp` 使用，防止变成全网开放代理。

### 2.5 常用代理增强特性（按需开启）

以下字段均位于单个 `[[proxies]]` 下：

- **代理级加密与压缩**：
  ```toml
  transport.useEncryption = true   # 按代理额外加密（若控制/工作连接已走 TLS，通常不必重复开启）
  transport.useCompression = true  # 压缩文本类流量（如 JSON/HTML/日志）；图片/视频等已压缩数据效果差且耗 CPU
  ```
- **带宽限制**：
  ```toml
  transport.bandwidthLimit = "1MB"       # 仅支持 KB 或 MB 单位
  transport.bandwidthLimitMode = "client" # "client"（默认）或 "server"
  ```
- **负载均衡组（`loadBalancer`）**：多个 `frpc`（或多个代理）声明相同的 `loadBalancer.group` 与 `loadBalancer.groupKey`，并共享同一个 `remotePort` 或域名，`frps` 会把连接分发到组内在线的代理上。
- **健康检查（`healthCheck`）**：`frpc` 定期探测本地服务，连续失败达到 `maxFailed`（默认 `1`，见 [client/health/health.go](../../client/health/health.go#L70-L81)）就把该代理从 `frps` 下线，恢复后自动重新上线（常与 `loadBalancer` 配合做故障摘除）：
  ```toml
  healthCheck.type = "http"        # "tcp" 或 "http"
  healthCheck.path = "/healthz"    # http 类型必填
  healthCheck.intervalSeconds = 10 # 默认 10
  healthCheck.timeoutSeconds = 3   # 默认 3
  healthCheck.maxFailed = 3        # 默认 1
  ```

## 3. 动手实验：[Lab06 观测、运维与客户端插件](../labs/lab06-dashboard-metrics/)

```bash
cd tutorial/labs/lab06-dashboard-metrics
./run.sh
./cleanup.sh
```

`run.sh` 会一口气断言：
1. `static_file` 插件未认证返回 `401`、带 `-u demo:demo` 成功下载 `hello.txt`；
2. `frps` Dashboard API `/api/serverinfo` 返回 `bindPort:20600` 和 `clientCounts:1`；
3. `metricsServer` `/healthz` 免认证返回 `200`、`/metrics` 未认证返回 `401`、认证后返回 `frp_server_client_counts 1` 与 `frp_server_proxy_counts{type="tcp"} 2`；
4. `frpc status` 列出 `web-main` 和 `static-files`；
5. 动态追加 `web-reloaded` 代理后执行 `frpc reload`，验证 `frpc` PID **未变化**且新端口 `20612` 立即可访问。

## 4. 深入一步：从源码核实默认值

使用 `frps`/`frpc` 时遇到“某个字段不填到底是什么行为”，最可靠的办法不是查网文，而是看 `pkg/config/v1/` 里对应结构体的 `Complete()` 方法（第 12 章会系统导读）。例如：
- `WebServerConfig.Complete()` 默认 `Addr = "127.0.0.1"`；
- `MetricsServerConfig.Complete()` 默认 `Addr = "127.0.0.1"`；
- `ClientTransportConfig.Complete()` 默认 `PoolCount = 1`、`TCPMux = true`、`TLS.Enable = true`。

## 5. 常见坑 & 排错

- **配了 `enablePrometheus = true` 却没看到 `/metrics`**：必须同时设置 `webServer.port > 0`；且新版本推荐直接用 `metricsServer.port`。
- **`frpc reload` 报 `web server port should be set if you want to use this feature`**：必须在 `frpc.toml` 中开启 `webServer.port`，CLI 本质上是调本机 HTTP API。
- **`frpc reload` 改了 `serverAddr` 或 `auth.token` 没生效**：`reload` 主要热更新 `[[proxies]]` 和 `[[visitors]]` 列表，修改全局连接参数仍需重启 `frpc`。
- **误用 `bandwidthLimit = "10Mbps"`**：frp 的 `BandwidthQuantity` 只识别 `"KB"` 和 `"MB"`（每秒字节，见 [pkg/config/types/types.go](../../pkg/config/types/types.go#L74-L78)），单位写错会导致 `verify` 失败。
- **开了 TLS 却以为防住了中间人**：再次强调，未配 `trustedCaFile` 或 `useSystemCa = true` 时，`frpc` 默认跳过证书验证。

## 6. 自测题

1. 在 frp v0.73.0 中，`enablePrometheus = true` 和 `metricsServer.port = 20603` 有什么区别？只配 `metricsServer.port` 还需要再写 `enablePrometheus = true` 吗？
<details><summary>答案</summary>
`enablePrometheus = true` 是已废弃的旧方式，只在 `webServer` 端口挂载 `/metrics`（共享 Dashboard 凭据）。`metricsServer.port` 会起一个独立的监控监听端口（`/healthz` 免认证，`/metrics` 独立认证与 TLS），并且会自动启用 `frp_` 业务指标，不需要再写 `enablePrometheus = true`。
</details>

2. `frpc` 的 `static_file` 插件中设置了 `localPath = "/data/pub"`、`stripPrefix = "files"`，外部用户应请求哪个 URL 路径才能下载 `/data/pub/hello.txt`？
<details><summary>答案</summary>
请求 `/files/hello.txt`。`StaticFilePlugin` 会注册 `/files/` 前缀并在转发给 `http.FileServer` 前剥离 `/files/`（见 [pkg/plugin/client/static_file.go](../../pkg/plugin/client/static_file.go#L51-L60)）。
</details>

3. 如果你的 `frpc` 默认已经开启 `transport.tls.enable = true`，为什么在生产环境下还建议配置 `trustedCaFile` 或 `useSystemCa = true`？
<details><summary>答案</summary>
因为如果两者都未配置，`frpc` 会把 `InsecureSkipVerify` 设为 `true`，不会校验证书签发者与域名，虽然流量加密但无法抵御中间人攻击。配置任一信任源后才会执行严格的证书校验。
</details>

---

**下一章**：[第 6 章 架构与连接模型](../stage2-principles/06-architecture.md)（进入阶段二 · 原理篇）
