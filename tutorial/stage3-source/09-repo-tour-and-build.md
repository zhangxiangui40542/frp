# 第 9 章 仓库导览与构建

> **学习目标**：摸清 frp 仓库的目录分工、包依赖方向、Makefile 构建目标、build tags 裁剪机制和关键第三方依赖，建立阅读源码的"全局地图"
> **预计用时**：30 分钟
> **前置**：[第 0 章 环境准备](../00-environment.md)、[阶段二 · 原理篇](../stage2-principles/06-architecture.md)

## 1. 为什么需要它

frp v0.73.0 有上百个 `.go` 文件。如果直接从 `server/service.go` 扎进去，很容易迷失在 `pkg/util/`、`pkg/proto/`、`server/group/`、`client/proxy/` 这些目录之间，也不清楚：

- 同一份代码怎么同时编译出 `frps` 和 `frpc` 两个二进制？
- `make build` 里的 `-tags "frps,noweb"` 到底排除了哪些文件？
- 想查某个功能（比如 HTTP vhost 路由、NAT 打洞、配置校验）该去哪个包？

这一章给你一张**核实过的仓库地图**，后面 4 章读源码时可以随时回来查。

## 2. 概念讲解

### 2.1 整体依赖方向

frp 遵守经典的分层结构：**入口层（`cmd/`）→ 运行时层（`client/`、`server/`）→ 公共基础层（`pkg/`）**。`client/` 和 `server/` 互不依赖，只共同依赖 `pkg/`（极少数桥接包如 `pkg/virtual`、`pkg/sdk/client` 会反向引用 `client/`）。

```mermaid
flowchart TD
  CMDS["cmd/frps"] --> SRV["server/"]
  CMDC["cmd/frpc"] --> CLI["client/"]
  CMDS --> ASSETS["assets/ & web/frps"]
  CMDC --> WEBC["web/frpc"]
  CMDS --> CFG["pkg/config"]
  CMDC --> CFG
  SRV --> SRVP["server/proxy, group, ports,<br/>controller, registry, visitor, http, metrics"]
  CLI --> CLIP["client/proxy, visitor, health,<br/>event, http, configmgmt"]
  SRV --> PKG["pkg/ 公共包<br/>(msg, proto, auth, transport, nathole, plugin, util...)"]
  CLI --> PKG
  SRVP --> PKG
  CLIP --> PKG
  TEST["test/e2e & test/bench"] -.启动二进制/调用框架.-> CMDS
  TEST -.启动二进制/调用框架.-> CMDC
```

### 2.2 顶层目录地图

| 目录 | 职责 |
|---|---|
| `cmd/` | 可执行程序入口：`cmd/frps/`（服务端）、`cmd/frpc/`（客户端，子命令集中在 `cmd/frpc/sub/`） |
| `client/` | `frpc` 客户端核心逻辑：`service.go`（登录与重连）、`control.go`（控制会话与工作连接请求）、`control_session.go`（拨号与协议握手）、`connector.go`（TCP/WS/WSS/QUIC 连接器）、`config_manager.go`（热重载与配置管理）、`api_router.go`（管理 API 路由） |
| `client/configmgmt/` | 客户端配置管理 API 的共享数据结构 |
| `client/event/` | 客户端内部事件定义（如 `StartProxyPayload`、`CloseProxyPayload`） |
| `client/health/` | 本地服务健康检查（TCP / HTTP 探测） |
| `client/http/` | `frpc` 管理界面后端控制器与 `model/` 请求/响应模型 |
| `client/proxy/` | 客户端代理实现（`general_tcp.go`、`udp.go`、`sudp.go`、`xtcp.go`、`proxy_wrapper.go`、`proxy_manager.go`） |
| `client/visitor/` | 客户端 visitor 实现（`stcp.go`、`sudp.go`、`xtcp.go`、`visitor_manager.go`） |
| `server/` | `frps` 服务端核心逻辑：`service.go`（多协议监听与端口复用）、`control.go`（`ControlManager`、`Control`、工作连接池）、`prelogin_gate.go`（登录前的流准入控制）、`api_router.go`（Dashboard API 路由） |
| `server/controller/` | `ResourceController`，聚合端口管理器、vhost 路由器、插件管理器、NAT 打洞控制器等共享资源 |
| `server/group/` | 负载均衡分组监听控制器（`tcp.go`、`http.go`、`https.go`、`tcpmux.go`） |
| `server/http/` | `frps` Dashboard API（含 v1 `controller.go` 与 v2 `controller_v2.go`）及 `model/` |
| `server/metrics/` | 服务端指标接口与全局实例 `metrics.Server` |
| `server/ports/` | TCP/UDP 远程端口分配、回收与 `allowPorts` 范围校验 |
| `server/proxy/` | 服务端代理实现（`tcp.go`、`udp.go`、`http.go`、`https.go`、`tcpmux.go`、`stcp.go`、`sudp.go`、`xtcp.go`） |
| `server/registry/` | 在线逻辑客户端注册表（按 `user` + `clientID` / `runID` 追踪） |
| `server/visitor/` | 服务端 visitor 连接管理（`stcp`/`sudp` 供方与访客撮合） |
| `test/` | `test/e2e/`（Ginkgo E2E 测试、框架、mock server）与 `test/bench/`（L2 端到端基准测试） |
| `web/` | Vue/TypeScript 前端工程：`web/frps/`、`web/frpc/`、`web/shared/`，含 Go `embed.go` / `embed_stub.go` |
| `hack/` | 运维/测试脚本：`run-e2e.sh`、`run-e2e-compatibility.sh`、`run-bench.sh`、`run-bench-e2e.sh`、`download.sh` |
| `conf/` | 示例配置文件：`frps.toml`、`frpc.toml`、`frps_full_example.toml`、`frpc_full_example.toml` 与 `conf/legacy/*.ini` |
| `doc/` | 补充文档：`server_plugin.md`、`ssh_tunnel_gateway.md`、`virtual_net.md`、`deprecations.md`、`agents/`（`benchmark.md`、`release.md`） |
| `assets/` | 静态资源注册中心，承接 `web/*/embed.go` 注册的 `embed.FS` 或磁盘 `assetsDir` |

### 2.3 `pkg/*` 子包一览

| 子包 | 一句话职责 |
|---|---|
| `pkg/auth` | 客户端/服务端鉴权接口与实现（`token.go`、`oidc.go`、`pass.go`）；`legacy/` 放旧鉴权辅助 |
| `pkg/config` | 配置加载入口（`load.go`）、CLI flag 注册（`flags.go`）、模板函数（`template.go`） |
| `pkg/config/legacy` | 旧版 INI 格式解析与向 v1 结构体的转换（已弃用，见 `doc/deprecations.md`） |
| `pkg/config/source` | 多配置源抽象（`Source`、`ConfigSource`、`StoreSource`、`Aggregator`） |
| `pkg/config/types` | 配置通用值类型（如 `BandwidthQuantity`、`PortsRange`） |
| `pkg/config/v1` | v1 配置结构体定义、多态 JSON 解码（`decode.go`）、默认值 `Complete()` |
| `pkg/config/v1/validation` | 服务端、客户端、代理、visitor、鉴权、插件、TLS 等全部配置校验逻辑 |
| `pkg/errors` | 少量共享哨兵错误（如 `ErrCtlClosed`） |
| `pkg/metrics` | 指标开关入口；子包 `aggregate/` 聚合转发，`mem/` 内存统计（供 Dashboard），`prometheus/` Prometheus 指标，`text/` 轻量文本指标（供 `frpc` 避免引入 protobuf） |
| `pkg/msg` | 协议消息结构体（`msg.go`）、Dispatcher（`handler.go`）、v2 编解码（`wire_v2.go`）、UDP 二进制编码（`udp_binary.go`） |
| `pkg/naming` | 代理/visitor 名称的 `user.` 前缀拼接与剥离 |
| `pkg/nathole` | NAT 类型分类（`classify.go`）、STUN 探测（`discovery.go`）、打洞策略与服务端协调器（`controller.go`、`analysis.go`） |
| `pkg/plugin/client` | 客户端代理插件接口与内置实现（`http_proxy`、`socks5`、`static_file`、`http2https`、`https2http`、`https2https`、`http2http`、`unix_domain_socket`、`tls2raw`、`virtual_net`） |
| `pkg/plugin/server` | 服务端 HTTP 管理插件接口、管理器与 hook 调用（`Login`/`NewProxy`/`CloseProxy`/`Ping`/`NewWorkConn`/`NewUserConn`） |
| `pkg/plugin/visitor` | Visitor 插件接口与 `virtual_net` 插件实现 |
| `pkg/policy/featuregate` | 实验性特性开关（如 `VirtualNet`） |
| `pkg/policy/security` | 不安全特性白名单检查（配合 `--allow-unsafe`） |
| `pkg/proto/udp` | UDP 数据包队列、合包与转发辅助 |
| `pkg/proto/wire` | wire v2 魔数校验、帧读写与 AEAD 加密上下文协商 |
| `pkg/sdk/client` | 访问 `frpc` 管理 HTTP API 的 Go SDK |
| `pkg/ssh` | `frps` 内置的 SSH Tunnel Gateway（免装 `frpc` 通过 `ssh -R` 穿透） |
| `pkg/transport` | `MessageTransporter`（请求-响应关联路由）与 TLS 配置构造 |
| `pkg/util/http` | 通用 HTTP 服务器、中间件、`metricsServer` 封装与错误处理 |
| `pkg/util/jsonx` | JSON 编解码封装（支持严格拒收未知字段 `RejectUnknownMembers`） |
| `pkg/util/limit` | 令牌桶限速连接 `LimitedConn` |
| `pkg/util/log` | 全局日志初始化与分级输出 |
| `pkg/util/metric` | 按日期滚动的流量计数器（`DateCounter`） |
| `pkg/util/net` | 连接工具集：TLS 首字节嗅探、yamux 配置、加密/压缩流包装、KCP/WebSocket 监听与拨号、Proxy Protocol、自定义 DNS、`InternalListener` |
| `pkg/util/system` | 系统兼容性初始化（如 `EnableCompatibilityMode()`） |
| `pkg/util/tcpmux` | HTTP CONNECT TCP 多路复用器 |
| `pkg/util/util` | 小工具函数（如 `EmptyOr`、`RandID`、`ParseRangeNumbers`） |
| `pkg/util/validation` | 注解 key 等通用格式校验（`IsQualifiedName`） |
| `pkg/util/version` | 版本号定义与 `version.Full()` |
| `pkg/util/vhost` | HTTP 反向代理与 HTTPS SNI 多路复用器、域名/路径路由器 |
| `pkg/util/wait` | 指数退避与快速重试调度器（`BackoffUntil`、`NewFastBackoffManager`） |
| `pkg/util/xlog` | 带前缀上下文的请求级日志器（`runID`、proxy 名） |
| `pkg/virtual` | `VirtualClient` 封装（通过内存管道直连 `frps`，供 SSH Gateway 等复用） |
| `pkg/vnet` | VirtualNet 虚拟网卡与路由控制器 |

### 2.4 Makefile 目标与构建方式

查看 [Makefile](../../Makefile)：

| 目标 | 作用 |
|---|---|
| `make all` | 依次执行 `env` → `fmt` → `web` → `build` |
| `make build` | 并行/依次构建 `frps` 与 `frpc` 到 `bin/` |
| `make frps` / `make frpc` | `CGO_ENABLED=0 go build -trimpath -ldflags "-s -w" -tags "frps$(NOWEB_TAG)" -o bin/frps ./cmd/frps`（`frpc` 同理） |
| `make web` | 在 `web/frps` 与 `web/frpc` 下执行 `npm run build` 生成 `dist/` |
| `make web-ci` | CI 前端检查：`npm ci`、lint、单测、构建 |
| `make fmt` / `fmt-more` / `gci` | `go fmt ./...`、`gofumpt`、按标准库/第三方/本仓库分组整理 import |
| `make vet` | `go vet -tags "$(NOWEB_TAG)" ./...` |
| `make test`（即 `gotest`） | 跑 `./assets/...`、`./cmd/...`、`./client/...`、`./server/...`、`./pkg/...` 以及 E2E 框架/工具/mock 单测和兼容性基线单测 |
| `make bench` / `bench-compare` | 执行 `hack/run-bench.sh` L1 微基准，并用 `benchstat` 对比结果 |
| `make bench-e2e-quick` / `bench-e2e` | 执行 `hack/run-bench-e2e.sh`（本机快速模式或 Docker 七场景模式） |
| `make e2e` / `e2e-trace` | 执行 `hack/run-e2e.sh`（`e2e-trace` 开启 `DEBUG=true LOG_LEVEL=trace`） |
| `make e2e-compatibility*` | 通过 `hack/run-e2e-compatibility.sh` 与历史版本二进制做兼容性测试 |
| `make alltest` | 依次跑 `vet`、`gotest`、`e2e` |
| `make clean` | 删除 `bin/frpc`、`bin/frps`、`lastversion`、`.cache`、`.compat` |

`Makefile` 第 6 行会自动探测前端产物是否存在：

```makefile
NOWEB_TAG = $(shell [ ! -d web/frps/dist ] || [ ! -d web/frpc/dist ] && echo ',noweb')
```

> **细节提示**：注意上面 `NOWEB_TAG` 的值前面带了一个逗号（`,noweb`），拼接到 `-tags "frps$(NOWEB_TAG)"` 时正好变成 `-tags "frps,noweb"`。在 `go vet` / `go test` 里传 `-tags ",noweb"` 也能被 Go 工具链忽略空 tag 正常解析。

### 2.5 Build tags 裁剪机制（`frps` / `frpc` / `noweb`）

很多初学者会以为源码里同时存在 `//go:build frps` 和 `//go:build frpc`，但实际在本仓库 v0.73.0 中，情况是这样的：

| Tag | 出现的条件表达式 | 文件数量与分布 | 作用 |
|---|---|---|---|
| `frps` | `//go:build !frps` | **32 个文件**：`client/proxy/`（`udp.go`、`sudp.go`、`xtcp.go` 及测试）、`client/config_manager_certificate_test.go`、`client/control_udp_test.go`、`pkg/plugin/client/`（18 个文件）、`pkg/plugin/visitor/virtual_net*.go` | 编译 `frps`（`-tags frps`）时剔除客户端独有插件与代理实现，缩小服务端二进制体积（尤其防止服务端引入 `socks5`、`static_file`、`httpsserver` 等依赖） |
| `frpc` | **无** | 0 个文件 | Makefile 与 `Makefile.cross-compiles` 保留了 `-tags frpc`，但当前代码里没有文件用 `frpc` 或 `!frpc` 做条件编译 |
| `noweb` | `//go:build !noweb` / `//go:build noweb` | **4 个文件**：[web/frps/embed.go](../../web/frps/embed.go)、[web/frps/embed_stub.go](../../web/frps/embed_stub.go)、[web/frpc/embed.go](../../web/frpc/embed.go)、[web/frpc/embed_stub.go](../../web/frpc/embed_stub.go) | 不带 `noweb` 时通过 `//go:embed dist` 把前端静态文件打进二进制并调用 `assets.Register(EmbedFS)`；带 `noweb` 时编入空 stub 文件，跳过 `dist` 目录 |

除了上述 3 个业务 tag，仓库里还有平台相关的 tag：`!android`（`pkg/util/system/system.go`）、`unix` / `!unix` / `linux` / `!darwin && !linux`（`pkg/vnet/`、`client/connector_unix_test.go`、`test/bench/`、`test/e2e/pkg/process/`）。

### 2.6 关键第三方依赖（摘自 [go.mod](../../go.mod)）

| 依赖 | 版本 | 在 frp 中的用途 |
|---|---|---|
| `github.com/fatedier/golib` | `v0.8.5` | 作者自研通用库。本仓库实际引入了 9 个子包：`crypto`、`errors`、`io`（如 `libio.Join` 双向拷贝与加密/压缩流包装）、`log`、`msg/json`、`net`（`DialContext`、`NewSharedConnSize`）、`net/mux`（`frps` 单端口协议复用）、`net/stun`（STUN 探测）、`pool`（字节缓冲池） |
| `github.com/fatedier/yamux` | `v0.4.2` | `tcpMux` 的底层 TCP 多路复用库（frp 维护的 yamux 分支），在单条 TCP 连接上承载控制流和多条工作流 |
| `github.com/quic-go/quic-go` | `v0.65.0` | QUIC 传输协议实现（用于 `transport.protocol = "quic"` 与 `xtcp` 打洞传输） |
| `github.com/xtaci/kcp-go/v5` | `v5.6.73` | KCP 可靠 UDP 传输实现（用于 `pkg/util/net/kcp.go` 及 `xtcp`） |
| `github.com/spf13/cobra` | `v1.10.2` | CLI 框架，定义 `frps`、`frpc` 根命令及 `verify`、`reload`、`status`、`stop`、`tcp`/`http` 等子命令（也在 `pkg/ssh/server.go` 中解析 SSH 命令参数） |
| `github.com/pelletier/go-toml/v2` | `v2.4.3` | TOML 配置文件解析（仅在 [pkg/config/load.go](../../pkg/config/load.go) 中使用，负责把 TOML 先解析为通用对象再转 JSON 校验） |

其他常见依赖：`github.com/stretchr/testify`（单测断言）、`github.com/onsi/ginkgo/v2` 与 `gomega`（E2E 测试）、`github.com/prometheus/client_golang`（仅 `frps` Prometheus 指标）、`gopkg.in/ini.v1`（旧 INI 兼容）。

## 3. 源码走读：推荐阅读顺序

按"先主干、后枝叶"的顺序读，最不容易劝退：

1. **入口与启动（第 10 章）**：`cmd/frps/main.go` → `cmd/frps/root.go` → `server/service.go`；对照读 `cmd/frpc/main.go` → `cmd/frpc/sub/root.go` → `client/service.go` → `client/control.go`。
2. **核心数据流（第 11 章 + Lab08）**：`server/proxy/tcp.go` → `server/proxy/proxy.go` → `server/control.go` → `client/control.go` → `client/proxy/proxy_wrapper.go` → `client/proxy/proxy.go`。
3. **协议与连接包装**：`pkg/msg/msg.go` → `pkg/msg/handler.go` → `pkg/util/net/stream.go` → `pkg/util/net/tls.go`。
4. **配置与扩展点（第 12 章 + 阶段四）**：`pkg/config/load.go` → `pkg/config/v1/proxy.go` → `pkg/config/v1/decode.go` → `pkg/config/v1/validation/` → `pkg/plugin/server/` 与 `pkg/plugin/client/`。
5. **测试体系（第 13 章）**：`test/e2e/framework/framework.go` → `test/e2e/v1/basic/basic.go`。

## 4. 深入一步：为什么 `web/frps/embed.go` 要放在 `web/` 下？

看 [cmd/frps/main.go](../../cmd/frps/main.go#L17-L21)：

```go
import (
	_ "github.com/fatedier/frp/pkg/metrics"
	"github.com/fatedier/frp/pkg/util/system"
	_ "github.com/fatedier/frp/web/frps"
)
```

使用空白导入 `_` 触发 [web/frps/embed.go](../../web/frps/embed.go#L14-L16) 的 `init()`，把 `//go:embed dist` 打包的 `fs.FS` 注册进 [assets/assets.go](../../assets/assets.go#L52-L57) 的全局变量 `content`。因为 `//go:embed` 只能嵌入同目录或其子目录的文件，所以 `embed.go` 紧挨着 `web/frps/dist/` 放置，而 `assets/` 作为无前端依赖的轻包负责统一读取。

同理，`_ "github.com/fatedier/frp/pkg/metrics"` 让服务端在启动时引入 Prometheus 与内存收集器注册逻辑，而 `frpc` 没有导入它——[client/service.go](../../client/service.go#L213-L214) 的注释专门解释了原因：`frpc` 用轻量的 `pkg/metrics/text` 输出 Go 运行时指标，避免把 `client_golang` 和 `protobuf` 编进客户端二进制。

## 5. 常见坑 & 排错

- **直接运行 `go build ./cmd/frps` 报错 `pattern dist: no matching files found`**：因为没先跑 `make web`，也没传 `-tags noweb`。本地源码阅读/调试请加 `-tags "frps,noweb"` 或直接用 `make build`。
- **误以为 `frps` 二进制里包含客户端插件**：编译 `frps` 时传了 `-tags frps`，所有 `//go:build !frps` 的文件都会被排除。写跨端功能或跑单测时，注意不要在没有 `!frps` 的文件里引用带 `!frps` 的包/符号。
- **跨平台编译**：参见仓库根目录 [Makefile.cross-compiles](../../Makefile.cross-compiles)，它遍历 `os-archs` 列表用 `CGO_ENABLED=0` 批量产出 `release/` 下的二进制。

## 6. 自测题

1. 为什么在没有 `web/frps/dist` 目录时，`go build ./cmd/frps` 会失败，而 `make build` 能成功？
   <details><summary>答案</summary>因为 [web/frps/embed.go](../../web/frps/embed.go#L1) 使用 <code>//go:build !noweb</code> 并执行 <code>//go:embed dist</code>，直接编译要求 <code>dist</code> 目录存在；而 [Makefile](../../Makefile#L6) 检测到 <code>dist</code> 不存在时会自动追加 <code>,noweb</code>，改用空的 [web/frps/embed_stub.go](../../web/frps/embed_stub.go)。</details>

2. 在当前仓库中，给 `go build` 传入 `-tags frps` 和 `-tags frpc` 分别会过滤哪些源码文件？
   <details><summary>答案</summary><code>-tags frps</code> 会排除 32 个标有 <code>//go:build !frps</code> 的客户端独有文件（<code>client/proxy/udp.go</code>、<code>sudp.go</code>、<code>xtcp.go</code>、<code>pkg/plugin/client/*</code> 等）；当前代码中没有任何文件使用 <code>frpc</code> 或 <code>!frpc</code> build tag，因此 <code>-tags frpc</code> 本身不过滤任何文件。</details>

3. 如果你想排查 `frps` 给客户端分配的 `remotePort` 为什么提示端口不可用，应该去哪个目录看代码？
   <details><summary>答案</summary>去 <code>server/ports/</code>（<code>ports.go</code>），它负责 TCP/UDP 远程端口的 <code>Acquire</code>、<code>Release</code> 和 <code>allowPorts</code> 检查。</details>

4. `frps` 的 `muxer`（单端口协议复用）和 `tcpMux`（控制连接与工作连接复用）分别由哪两个第三方库实现？
   <details><summary>答案</summary>单端口协议复用由 <code>github.com/fatedier/golib/net/mux</code> 实现；<code>tcpMux</code> 多路复用由 <code>github.com/fatedier/yamux</code> 实现。</details>

---

**下一章**：[第 10 章 启动流程](10-startup-flow.md)
