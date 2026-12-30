# 第 15 章 客户端插件

> **学习目标**：掌握 `pkg/plugin/client` 的 `Plugin` 接口、注册机制与 `ConnectionInfo` 所有权约定，读懂内置插件的实现套路，并能按完整注册清单在源码里新增一个客户端插件
> **预计用时**：2.5 小时
> **前置**：[第 12 章 配置系统](../stage3-source/12-config-system.md)、[第 14 章 服务端管理插件](14-server-plugin.md)

## 1. 为什么需要它

默认情况下，`frpc` 收到 `StartWorkConn` 后会做一件很简单的事：`net.Dial("tcp", localIP:localPort)`，然后把工作连接和本地连接双向拷贝（`libio.Join`）。

但现实需求往往不止“原样转发到一个 TCP 端口”：

- 想把一个本地目录直接作为 HTTP 文件服务暴露出去（`static_file`），不想再额外起 nginx；
- 想对接 Docker 的 `/var/run/docker.sock`（`unix_domain_socket`），它不是 TCP 端口；
- 想在 `frpc` 端做 TLS 终止再转成明文 TCP（`tls2raw`）；
- 想直接拦截连接，自定义协议响应（例如本章实验的 `echo_banner`）。

客户端插件就是把 `frpc` 的“连接后端”抽象成一个可插拔的 Go 接口：**当代理配置了 `[proxies.plugin]` 时，`frpc` 不再直连 `localIP:localPort`，而是把整条连接交给插件处理。**

## 2. 概念讲解

### 2.1 类比：转接头 vs 自己处理

默认转发像一根直通网线，把远端来的数据直接插到本地端口；客户端插件则是一个“多功能转接盒”——你可以把它做成直通 Unix Socket 的转接头（`unix_domain_socket`），也可以在盒子里直接内置一台迷你服务器（`static_file` 或 `echo_banner`）。

```mermaid
flowchart LR
  U["外部用户"] --> S["frps"]
  S -->|"StartWorkConn + 数据"| P["client/proxy<br/>HandleTCPWorkConnection"]
  P -->|"无 plugin"| L["net.Dial(localIP:localPort)<br/>libio.Join"]
  P -->|"有 plugin"| PL["proxyPlugin.Handle(ctx, &connInfo)"]
  PL --> A["方式 A：拨号本地目标后 Join<br/>(unix_domain_socket / tls2raw)"]
  PL --> B["方式 B：塞进 ProxyListener 给 http.Server<br/>(static_file)"]
  PL --> C["方式 C：直接在 conn 上读写<br/>(echo_banner)"]
```

### 2.2 核心接口与注册方式（[`pkg/plugin/client/plugin.go`](../../pkg/plugin/client/plugin.go#L29-L69)）

`Plugin` 接口只有 3 个方法：

```go
type Plugin interface {
    Name() string
    Handle(ctx context.Context, connInfo *ConnectionInfo)
    Close() error
}
```

配套的上下文与连接元信息：

- [`PluginContext`](../../pkg/plugin/client/plugin.go#L29-L32)：传入代理名 `Name` 与可选的 `VnetController`。
- [`ConnectionInfo`](../../pkg/plugin/client/plugin.go#L55-L62)：
  - `Conn net.Conn`：**注意注释！“The plugin is responsible for closing Conn.”** 插件拿到连接后**必须**负责关闭它（同步 `defer conn.Close()` 或交给 `http.Server` 等异步组件管理）。
  - `ProxyProtocolHeader *pp.Header`：当配置了 `transport.proxyProtocolVersion = "v1" | "v2"` 时由框架构建，插件转发给后端前可调用 `WriteTo(localConn)` 写入。
  - `SrcAddr` / `DstAddr`：外部用户和目标地址。
- 注册与创建：[`Register(name, fn)`](../../pkg/plugin/client/plugin.go#L39-L44) 把工厂函数写入包级 map `creators`（重复注册直接 panic），[`Create(pluginName, pluginCtx, options)`](../../pkg/plugin/client/plugin.go#L46-L53) 在运行时按名称实例化。

### 2.3 三种内置插件的实现套路

所有客户端插件文件顶部都带有 build tag `//go:build !frps`，确保 `make frps` 时不会把客户端代码编进去：

| 插件 | 源码 | 套路特点 |
|---|---|---|
| `unix_domain_socket` | [`unix_domain_socket.go`](../../pkg/plugin/client/unix_domain_socket.go#L15)（[`L29-L77`](../../pkg/plugin/client/unix_domain_socket.go#L29-L77)） | **最简转发型**：`net.DialUnix` 连接本地 socket → 如有 `ProxyProtocolHeader` 先 `WriteTo` → `libio.Join(localConn, connInfo.Conn)`；`Close()` 为空操作 |
| `static_file` | [`static_file.go`](../../pkg/plugin/client/static_file.go#L15)（[`L30-L86`](../../pkg/plugin/client/static_file.go#L30-L86)） | **内置服务型**：用 [`NewProxyListener()`](../../pkg/plugin/client/plugin.go#L71-L147) 创建内存 `net.Listener`，在构造时起 `go s.Serve(listener)`；`Handle` 只调用 `l.PutConn(connInfo.Conn)`（失败则自行 `Close()`）；`Close()` 必须同时关闭 `http.Server` 和 `Listener` |
| `tls2raw` | [`tls2raw.go`](../../pkg/plugin/client/tls2raw.go#L15)（[`L32-L97`](../../pkg/plugin/client/tls2raw.go#L32-L97)） | **协议转换型**：用 `tls.Server(connInfo.Conn, p.tlsConfig)` 做带超时的 `HandshakeContext` → `dialer.DialContext` 连接明文后端 → 写入 `ProxyProtocolHeader` → `libio.Join(tlsConn, rawConn)` |

### 2.4 配置侧注册与校验

配置反序列化走的是严格多态机制：

1. [`pkg/config/v1/proxy_plugin.go`](../../pkg/config/v1/proxy_plugin.go#L24-L48)：定义 `Plugin*` 字符串常量，并登记到 `clientPluginOptionsTypeMap`（`map[string]reflect.Type`）。
2. [`ClientPluginOptions`](../../pkg/config/v1/proxy_plugin.go#L50-L79)：每个插件选项结构体都要实现 `Complete()` 和 `Clone() ClientPluginOptions`。
3. [`DecodeClientPluginOptionsJSON`](../../pkg/config/v1/decode.go#L90-L127)：先解析 `type` 字段，再从 `clientPluginOptionsTypeMap` 反射创建对应结构体，并支持 `DisallowUnknownFields` 严格模式（拼错字段名会直接报错）。
4. [`ValidateClientPluginOptions`](../../pkg/config/v1/validation/plugin.go#L23-L81)：通过 `type switch` 校验必填字段（例如 `localAddr`、`localPath`、`unixPath`）。
5. [`validateProxyBaseConfigForClient`](../../pkg/config/v1/validation/proxy.go#L42-L62)：当 `c.Plugin.Type != ""` 时**跳过 `localPort` 校验**，转而调用 `ValidateClientPluginOptions`。

### 2.5 `client/proxy` 如何调用插件

看 [`client/proxy/proxy.go`](../../client/proxy/proxy.go#L138-L162) 与 [`L253-L260`](../../client/proxy/proxy.go#L253-L260)：

- `BaseProxy.Run()`（`L142-L151`）：当 `Plugin.Type != ""` 且 `pxy.proxyPlugin == nil` 时，调用 `plugin.Create(...)` 并保存到 `pxy.proxyPlugin`。
- `BaseProxy.HandleTCPWorkConnection()`（`L253-L260`）：如果 `pxy.proxyPlugin != nil`，就把 `connInfo.Conn = remote` 交给 `pxy.proxyPlugin.Handle(pxy.ctx, &connInfo)`，**然后直接 `return`**，不再执行后续的 `defer remote.Close()` 和 `libnet.Dial`。
- `BaseProxy.Close()`（`L158-L162`）：代理停止时调用 `pxy.proxyPlugin.Close()`。
- 生命周期复用：在 [`client/proxy/proxy_wrapper.go`](../../client/proxy/proxy_wrapper.go#L139-L165) 中，`pxy.proxyPlugin` 只在 `SetRunningStatus` 时创建一次，健康检查恢复时会被复用，避免泄漏 goroutine。

### 2.6 新增一个客户端插件到底要改哪些文件？（grep 核实清单）

我们在仓库中全局搜索 `tls2raw` 与 `unix_domain_socket`，得到精确的改动点如下：

| 类别 | 文件 | 改动内容 | 必需？ |
|---|---|---|---|
| 配置类型与注册 | `pkg/config/v1/proxy_plugin.go` | 新增 `PluginXxx` 常量、加入 `clientPluginOptionsTypeMap`、新增 `XxxPluginOptions` 结构体并实现 `Complete()` / `Clone()` | **必需** |
| 配置校验 | `pkg/config/v1/validation/plugin.go` | 在 `ValidateClientPluginOptions` 增加 `case *v1.XxxPluginOptions:` 与校验函数 | **必需** |
| 插件实现 | `pkg/plugin/client/<name>.go` | 加 `//go:build !frps`，在 `init()` 调用 `Register(...)`，实现 `Plugin` 接口 | **必需** |
| 单元测试 | `pkg/plugin/client/<name>_test.go`、`pkg/config/v1/validation/plugin_test.go` | 测试配置校验与连接处理 | **强烈推荐** |
| E2E 测试 | `test/e2e/v1/plugin/<name>.go` | 新增 Ginkgo 用例（见第 16 章） | 推荐 |
| 示例配置 | `conf/frpc_full_example.toml` | 增加 TOML 配置示例 | 可选 |
| frpc Web UI | `web/frpc/src/types/constants.ts`、`web/frpc/src/components/proxy-form/ProxyBackendSection.vue` | 增加插件下拉项与表单字段 | 可选 |
| 旧版 INI 转换 | `pkg/config/legacy/conversion.go` | 如 [`L250-L251`](../../pkg/config/legacy/conversion.go#L250-L251)（仅兼容旧 INI 时需要） | 可选 |

> 注意：**不需要**修改 `client/proxy/proxy.go` 或维护单独的插件注册文件，因为 [`client/proxy/proxy.go`](../../client/proxy/proxy.go#L36) 已经导入了 `github.com/fatedier/frp/pkg/plugin/client`，包内任何带 `!frps` 的文件的 `init()` 都会自动执行。

## 3. 动手实验

进入 [Lab10：新增客户端插件 `echo_banner`](../labs/lab10-client-plugin/)：

- 尝试不看答案，按 2.6 的清单亲手实现 `echo_banner`（连接建立后先发送 `banner + "\n"`，再回显所有数据）；
- 用 [`solution.patch`](../labs/lab10-client-plugin/solution.patch) 对照参考实现；
- 运行 `./run.sh`，它会在临时 `git worktree` 中打补丁、编译 `.run/frps` 与 `.run/frpc`、跑单测、验证非法配置报错并断言实际 TCP 回显顺序。

```bash
cd tutorial/labs/lab10-client-plugin
./run.sh
./cleanup.sh
```

## 4. 深入一步：`NewProxyListener` 的所有权细节

如果你打算写类似 `static_file` 的“内置 server”插件，一定要注意 [`Listener.PutConn`](../../pkg/plugin/client/plugin.go#L103-L121) 的契约：

- 当 `PutConn(conn)` 返回 `nil` 时，连接所有权转移给 `Listener`（`Accept()` 取走，或在 `Close()` 时统一排空并关闭）。
- 当 `PutConn(conn)` 返回 `net.ErrClosed` 时，**调用方仍保有连接所有权，必须自己 `_ = conn.Close()`**。
- `Listener.Close()` 用 `sync.Once` 和 `putWg` 保证所有已入队和飞行中的 `PutConn` 要么被关闭要么返回错误，没有并发泄漏。

## 5. 常见坑 & 排错

| 现象 | 原因 | 修复 |
|---|---|---|
| `unknown plugin type: echo_banner` | 忘了把 `PluginEchoBanner` 加进 `clientPluginOptionsTypeMap` | 检查 `pkg/config/v1/proxy_plugin.go` |
| `plugin [echo_banner] is not registered` | 配置层已认识，但插件文件忘了 `init()` 调用 `Register`，或构建 tag 写反了 | 检查 `pkg/plugin/client/echo_banner.go` 顶部是否为 `//go:build !frps` |
| 连接处理完后 goroutine 或 fd 泄漏 | `Handle` 忘记关闭 `connInfo.Conn` | 在 `Handle` 入口 `defer conn.Close()`，或确保异步路径也会关闭 |
| `unmarshal ClientPluginOptions error` | `TOML` 字段名与 `json:"..."` tag 不一致（v1 配置统一按 json tag 解码） | 给字段加上正确的 `json:"banner,omitempty"` |
| `make frps` 编译报错引用了客户端依赖 | 忘记加 `//go:build !frps` | 在插件文件和对应测试文件顶部加上 `//go:build !frps` |

## 6. 自测题

1. 为什么在 `pkg/config/v1/proxy_plugin.go` 中给 `EchoBannerPluginOptions` 定义的是 `json` tag 而不是 `toml` tag？

<details><summary>答案</summary>

frp v1 的配置加载器会先把 TOML/YAML/JSON 统一转成 JSON，再调用 `DecodeClientPluginOptionsJSON`（见 `pkg/config/v1/decode.go`）反序列化，因此结构体字段只声明 `json` tag。

</details>

2. `BaseProxy.HandleTCPWorkConnection` 为什么在调用 `pxy.proxyPlugin.Handle(...)` 之前没有 `defer remote.Close()`？

<details><summary>答案</summary>

因为像 `static_file` 这样的插件会在 `Handle` 把连接投递给 `Listener` 后立刻返回，真正的读写由另一个 goroutine（`http.Server`）异步完成。如果框架提前 `defer remote.Close()`，连接还没被 HTTP server 处理就会被关闭。因此连接所有权必须在进入 `Handle` 时交给插件。

</details>

3. 如果你的插件需要支持 `transport.proxyProtocolVersion = "v2"`，需要在 `Handle` 里做什么？

<details><summary>答案</summary>

检查 `connInfo.ProxyProtocolHeader != nil`，在向本地后端连接发送任何业务数据之前，先调用 `connInfo.ProxyProtocolHeader.WriteTo(localConn)`（参考 `unix_domain_socket.go` 与 `tls2raw.go`）。

</details>

---
下一章：[第 16 章 编写 E2E 测试](16-write-e2e.md)
