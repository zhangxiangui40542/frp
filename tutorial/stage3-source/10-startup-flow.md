# 第 10 章 启动流程

> **学习目标**：完整串起 `frps` 和 `frpc` 从 `main()` 到服务就绪的调用链，并看懂 `frps` 如何在一个 `bindPort` 上复用多种协议
> **预计用时**：1 小时
> **前置**：[第 9 章 仓库导览与构建](09-repo-tour-and-build.md)

## 1. 为什么需要它

无论是排错（比如"为什么 `frpc` 启动就退出"、"为什么 HTTP vhost 和 `bindPort` 能配成同一个端口"）还是二次开发（决定把新初始化逻辑挂在哪里），都必须先看清两个进程各自经历了哪些步骤才进入稳定运行态。

## 2. 概念讲解

把启动过程类比成开一家驿站：

- **`frps`（总驿站）**：先读章程（加载配置 + 校验）→ 搭好门面（在 `bindPort` 上装好"分拣台" `mux.Mux`，按首字节把 HTTP、HTTPS、WebSocket、TLS 和普通 frp 流量分给不同窗口）→ 打开各条通道的接待循环（`HandleListener` / `HandleQUICListener`）。
- **`frpc`（分驿站）**：先读章程（`LoadClientConfigResult` → 多配置源聚合 → 过滤/补全 → 校验）→ 准备连接器（`NewConnector`）→ 不断拨号登录直到拿到 `runID`（`loopLoginUntilSuccess`）→ 组建大管家（`NewControl`），开始发心跳并把所有本地代理注册到总驿站。

### 2.1 `frps` 启动时序图

```mermaid
sequenceDiagram
  participant Main as cmd/frps/main.go
  participant Root as cmd/frps/root.go
  participant Cfg as pkg/config/load.go
  participant Val as v1/validation
  participant Svr as server/service.go
  participant Mux as golib/net/mux

  Main->>Root: system.EnableCompatibilityMode() → Execute()
  Root->>Cfg: LoadServerConfig(cfgFile, strictConfigMode)
  Cfg-->>Root: *v1.ServerConfig (已执行 Complete())
  Root->>Val: ValidateServerConfig(svrCfg)
  Root->>Svr: NewService(cfg)
  Svr->>Mux: mux.NewMux(ln) + go muxer.Serve()
  Svr->>Mux: 注册 websocket / HTTP / HTTPS / TLS 监听分支
  Root->>Svr: svr.Run(context.Background())
  Svr-->>Svr: 启动 dashboard / metrics / kcp / quic / ws / tls 等 goroutine
  Svr->>Svr: HandleListener(svr.listener, false) (阻塞接受连接)
  Note over Svr: 每个连接先探测 TLS，再按 tcpMux 决定走 yamux AcceptStream，最后 go handleConnection(...)
```

### 2.2 `frpc` 启动时序图

```mermaid
sequenceDiagram
  participant Main as cmd/frpc/main.go
  participant Sub as cmd/frpc/sub/root.go
  participant Cfg as pkg/config & source
  participant Cli as client/service.go
  participant Dial as client/control_session.go
  participant Conn as client/connector.go
  participant Ctl as client/control.go
  participant PM as client/proxy/proxy_manager.go

  Main->>Sub: system.EnableCompatibilityMode() → sub.Execute()
  Sub->>Cfg: LoadClientConfigResult() → NewAggregator() → Load()
  Sub->>Cfg: Filter / Complete / ValidateAllClientConfig()
  Sub->>Cli: NewService(ServiceOptions)
  Sub->>Cli: svr.Run(context.Background())
  Cli->>Cli: loopLoginUntilSuccess()
  Cli->>Dial: dialer.Dial(svr.runID)
  Dial->>Conn: connector.Open() (TCPMux 时建立 yamux session)
  Dial->>Conn: connector.Connect() (打开控制流)
  Dial->>Dial: buildLoginMsg() → exchangeLogin() (v2 会先交换 Hello)
  Dial-->>Cli: *SessionContext (含 RunID、加密读写器)
  Cli->>Ctl: NewControl(ctx, sessionCtx)
  Cli->>Ctl: ctl.Run(proxyCfgs, visitorCfgs)
  Ctl-->>Ctl: go ctl.worker() (心跳 + msgDispatcher)
  Ctl->>PM: pm.UpdateAll(proxyCfgs) → NewWrapper → pxy.Start()
  Cli-->>Cli: go keepControllerWorking() (断线重连)
```

## 3. 源码走读

### 3.1 `frps` 启动链路逐步核对

1. **入口**：[cmd/frps/main.go](../../cmd/frps/main.go#L23-L26) 调用 `system.EnableCompatibilityMode()` 和 `Execute()`；同时第 18、20 行空白导入了 `pkg/metrics` 和 `web/frps`，完成指标收集器与前端资源的注册。
2. **命令行与配置加载**：[cmd/frps/root.go](../../cmd/frps/root.go#L53-L102) 的 `rootCmd.RunE` 根据是否指定 `-c` 走两条分支：
   - 指定了 `cfgFile`：调用 [`config.LoadServerConfig(cfgFile, strictConfigMode)`](../../pkg/config/load.go#L293-L322)（会自动检测旧版 INI，否则按 TOML/YAML/JSON 加载，并调用 `svrCfg.Complete()`）。
   - 未指定 `cfgFile`：直接使用 Cobra flags 绑定的 `serverCfg`，调用 `serverCfg.Complete()`（[root.go](../../cmd/frps/root.go#L78)）。
3. **配置校验**：[cmd/frps/root.go](../../cmd/frps/root.go#L85-L94) 构造 `security.NewUnsafeFeatures(allowUnsafe)` 与 `validation.NewConfigValidator(unsafeFeatures)`，调用 `ValidateServerConfig(svrCfg)`。有 warning 只打印警告，有 err 则 `os.Exit(1)`。
4. **初始化日志与服务**：[`runServer`](../../cmd/frps/root.go#L111-L127) 先调用 `log.InitLogger(...)`，再调用 [`server.NewService(cfg)`](../../server/service.go#L159-L435)。`NewService` 里完成了几乎所有重资源初始化：
   - 构造 TLS 配置（L160）、鉴权运行时 `auth.BuildServerAuth` 与对称加密块 `encBlock`（L168-L175）。
   - 初始化 `ControlManager`、`ClientRegistry`、`proxy.Manager`、`plugin.Manager`、`ResourceController`、`httpVhostRouter`（L177-L196）。
   - 若配置了 `tcpmuxHTTPConnectPort` / `httpPlugins` / `kcpBindPort` / `quicBindPort` / `sshTunnelGateway` / `vhostHTTPPort` / `vhostHTTPSPort` / `webServer` / `metricsServer`，逐一创建监听器或子服务。
   - **重要顺序细节**：第 426-428 行把会启动后台清理协程的 `ports.NewManager` 放在所有可能失败的步骤之后，避免中途出错泄漏 goroutine；失败时依赖第 198-202 行的 `defer svr.Close()` 回收资源。
5. **启动监听循环**：[`svr.Run(context.Background())`](../../server/service.go#L447-L519) 把各个子服务和监听器（`sshTunnelListener`、`kcpListener`、`quicListener`、`websocketListener`、`tlsListener`）放到后台 goroutine，最后在当前 goroutine 同步调用 `svr.HandleListener(svr.listener, false)`（L516）。
6. **接受连接与协议分流**：[`HandleListener`](../../server/service.go#L862-L929) 对每个 TCP/WS/TLS/KCP 连接开一个 goroutine：
   - 非内部连接先调用 [`netpkg.CheckAndEnableTLSServerConnWithTimeout`](../../pkg/util/net/tls.go#L31-L76)（[service.go](../../server/service.go#L891)）探测首字节（`0x17` 自定义 TLS 头字节或 `0x16` 标准 TLS ClientHello）。
   - 若开启 `transport.tcpMux`（默认 `true`），用 `fmux.Server(frpConn, svr.yamuxConfig(ctx))` 建立 yamux 会话（L901），然后循环 `session.AcceptStream()`（L912）。在登录完成前，由 `preLoginGate`（L907、L919）限制未认证流。
   - 每条流（或非复用时的原始连接）交给 `go svr.handleConnection(ctx, stream, internal, session, gate)`（L922）。
7. **按首条消息分发**：[`handleConnection`](../../server/service.go#L583-L714) 先调用 [`acceptConnection`](../../server/service.go#L736-L765) 检查 wire v2 魔数并读取首条消息，然后 `switch` 三类连接：
   - `*msg.Login`（L595）→ 调用 `pluginManager.Login` → [`RegisterControl`](../../server/service.go#L993-L1079) → `completeControlLogin` 回写 `LoginResp` 并启动服务端 `Control.worker()`（[server/control.go](../../server/control.go#L547)）。
   - `*msg.NewWorkConn`（L665）→ [`RegisterWorkConn`](../../server/service.go#L1082-L1118)（第 11 章的主角）。
   - `*msg.NewVisitorConn`（L682）→ `prepareVisitorConn` 并回写 `NewVisitorConnResp`。

### 3.2 `frps` 单端口复用（`mux.Mux`）实现

如果 `vhostHTTPPort` 或 `vhostHTTPSPort` 配成和 `bindPort` 一样，且 `bindAddr == proxyBindAddr`，`frps` 并不会报错"address already in use"。秘诀在 [server/service.go](../../server/service.go#L239-L266)：

```go
	var (
		httpMuxOn  bool
		httpsMuxOn bool
	)
	if cfg.BindAddr == cfg.ProxyBindAddr {
		if cfg.BindPort == cfg.VhostHTTPPort {
			httpMuxOn = true
		}
		if cfg.BindPort == cfg.VhostHTTPSPort {
			httpsMuxOn = true
		}
	}

	// Listen for accepting connections from client.
	address := net.JoinHostPort(cfg.BindAddr, strconv.Itoa(cfg.BindPort))
	ln, err := net.Listen("tcp", address)
	if err != nil {
		return nil, fmt.Errorf("create server listener error, %v", err)
	}

	svr.muxer = mux.NewMux(ln)
	svr.muxer.SetKeepAlive(time.Duration(cfg.Transport.TCPKeepAlive) * time.Second)
	go func() {
		_ = svr.muxer.Serve()
	}()
	ln = svr.muxer.DefaultListener()
```

`svr.muxer` 会先偷窥每个新 TCP 连接的前几个字节，按**优先级**匹配并派发给对应的虚拟 `net.Listener`：

| 监听分支 | 注册位置 | 匹配规则与优先级 |
|---|---|---|
| `websocketListener` | [server/service.go](../../server/service.go#L319-L323) | 优先级 `0`，前导字节匹配 `"GET " + netpkg.FrpWebsocketPath` |
| `httpVhostListener` | [server/service.go](../../server/service.go#L345-L347) | 仅当 `httpMuxOn == true` 时调用 `svr.muxer.ListenHTTP(1)`，优先级 `1` |
| `VhostHTTPSMuxer` | [server/service.go](../../server/service.go#L364-L366) | 仅当 `httpsMuxOn == true` 时调用 `svr.muxer.ListenHTTPS(1)`，优先级 `1` |
| `tlsListener` | [server/service.go](../../server/service.go#L386-L389) | 优先级 `2`，首字节为 `FRPTLSHeadByte`（`0x17`）或 `0x16` |
| `svr.listener` | [server/service.go](../../server/service.go#L264-L266) | `DefaultListener()`，以上都没命中时兜底（例如关闭 TLS 的纯 TCP frpc 连接） |

> **关键细节**：注释（[server/service.go](../../server/service.go#L387)）解释得很清楚——当 `vhostHTTPSPort == bindPort` 时，标准的 TLS `0x16` 会先被优先级 `1` 的 `ListenHTTPS(1)` 接走，而优先级 `2` 的 `tlsListener` 只会收到带 `0x17` 自定义头字节的 frp TLS 连接。这就是为什么当两者同端口时，frpc 的 `transport.tls.disableCustomTLSFirstByte` 必须设成 `false`！

### 3.3 `frpc` 启动链路逐步核对

1. **入口**：[cmd/frpc/main.go](../../cmd/frpc/main.go#L23-L26) 同样调用 `system.EnableCompatibilityMode()` 和 `sub.Execute()`，并空白导入 `web/frpc`。
2. **命令行与多配置源聚合**：[cmd/frpc/sub/root.go](../../cmd/frpc/sub/root.go#L122-L183)：
   - `runClient` 调用 [`config.LoadClientConfigResult(cfgFilePath, strictConfigMode)`](../../pkg/config/load.go#L344-L400)（此时 proxy 和 visitor 尚未执行 `Complete()`）。
   - `runClientWithAggregator` 把文件里的配置装入 `source.NewConfigSource()`（L138）；如果启用了 `store.path`，还会创建 `source.NewStoreSource`（L151），一起放进 `source.NewAggregator`（L160）。
   - 执行 `aggregator.Load()`（L165）→ `FilterClientConfigurers`（按 `start` 和 `enabled` 过滤，L170）→ `CompleteProxyConfigurers` / `CompleteVisitorConfigurers`（L171-L172）→ `validation.ValidateAllClientConfig`（L174）。
3. **构造客户端服务**：[`startServiceWithAggregator`](../../cmd/frpc/sub/root.go#L185-L212) 初始化日志，调用 [`client.NewService`](../../client/service.go#L174-L256)。若协议是 `kcp` 或 `quic`，还会额外起 goroutine 监听 `SIGINT`/`SIGTERM` 做 `GracefulClose(500ms)`（L207-L210）。
4. **首次登录与重连守护**：[`Service.Run`](../../client/service.go#L258-L335)：
   - 若配了自定义 `dnsServer`、`virtualNet`、`webServer`、`metricsServer`，依次初始化并启动（L276-L318）。
   - 调用 [`svr.loopLoginUntilSuccess(10*time.Second, lo.FromPtr(svr.common.LoginFailExit))`](../../client/service.go#L321)（实现在 L387-L458）。`loginFailExit` 默认是 `true`，所以首次登录失败会直接 cancel 并返回错误；若设为 `false` 则按指数退避持续重试（上限 10s）。
   - 首次登录成功后，`go svr.keepControllerWorking()`（L331，实现在 L337-L385）监听 `ctl.Done()`，一旦控制会话断开就自动进入重连退避循环（前 1 分钟内允许 3 次 200ms 左右的快速重试，随后指数退避到上限 20s）。
5. **建立连接与握手**：`loopLoginUntilSuccess` 里调用 [`dialer.Dial(svr.runID)`](../../client/control_session.go#L51-L108)：
   - [`NewConnector`](../../client/connector.go#L95-L103) 根据 `protocol` 返回 `quicConnector` 或 `defaultConnectorImpl`（TCP/KCP/WebSocket/WSS）。
   - `connector.Open()`（[connector.go](../../client/connector.go#L122-L139)）：在 TCPMux 模式下拨号并创建 `fmux.Client` 会话。
   - `connector.Connect()`（[connector.go](../../client/connector.go#L142-L152)）：打开一条 yamux stream（或无复用时直接新建连接）。
   - `buildLoginMsg` + `exchangeLogin`（[control_session.go](../../client/control_session.go#L110-L216)）：wire v2 会先写魔数并交换 `ClientHello`/`ServerHello`，随后发送 `msg.Login` 并读取 `msg.LoginResp` 拿到 `RunID`。
   - `newControlReadWriter`（L218-L232）给控制连接包上加密层（v1 用共享 `encBlock` 的对称加密读写器，v2 用基于协商结果的 AEAD 读写器）。
6. **启动客户端 `Control` 与代理**：[`NewControl`](../../client/control.go#L90-L124) 注册 4 个控制消息处理器（`ReqWorkConn`、`NewProxyResp`、`NatHoleResp`、`Pong`），创建 `proxy.Manager` 和 `visitor.Manager`。随后 [`ctl.Run(proxyCfgs, visitorCfgs)`](../../client/control.go#L126-L134)：
   - 启动 `go ctl.worker()`（L329-L341），内部同时起 `heartbeatWorker()` 与 `msgDispatcher.Run()`。
   - 调用 [`ctl.pm.UpdateAll(proxyCfgs)`](../../client/proxy/proxy_manager.go#L182-L229)，为每个代理创建 `Wrapper` 并调用 [`pxy.Start()`](../../client/proxy/proxy_wrapper.go#L167-L172)。
   - `Wrapper.checkWorker()`（[proxy_wrapper.go](../../client/proxy/proxy_wrapper.go#L194-L239)）通过 `MarshalToMsg` 构造 `msg.NewProxy`，交给 `msgTransporter.Send` 发给 `frps`，等 `frps` 返回 `NewProxyResp` 后把状态切到 `running`。

## 4. 深入一步：`frps` 收到登录后的两步初始化

回到 [server/control.go](../../server/control.go#L535-L549) 和 [server/control.go](../../server/control.go#L814-L822)：

```go
	ctl.state = controlStateRunning
	...
	ctl.activeWorkConnRequests++ // initial pool fill
	go ctl.worker()
```

`worker()` 启动后立刻在后台并发执行两件事：`go ctl.msgDispatcher.Run()` 和 `go func() { defer ctl.finishWorkConnRequest(true); ctl.requestWorkConns(ctl.poolCount) }()`。也就是说，**不等代理注册完，连接池就已经开始预建了**！`ctl.poolCount` 的值取 `min(loginMsg.PoolCount, serverCfg.Transport.MaxPoolCount)`（[server/control.go](../../server/control.go#L460)）。

## 5. 常见坑 & 排错

- **把 `bindPort` 和 `vhostHTTPSPort` 设成同一个端口后 `frpc` 报连接失败**：因为 `vhostHTTPSPort` 以优先级 `1` 抢走了所有 `0x16` 首字节的 TLS 连接；需要确认 `transport.tls.disableCustomTLSFirstByte = false` 让 `frpc` 发 `0x17` 头字节。
- **`frpc` 刚启动找不到 `frps` 就直接退出**：默认 `loginFailExit = true`，在 Docker Compose 或 systemd 开机自启场景下如果 `frps` 还没就绪，`frpc` 会立即退出；可显式配置 `loginFailExit = false` 开启自动重试。
- **`frpc` 看到默认配置文件名 `./frpc.ini`**：[cmd/frpc/sub/root.go](../../cmd/frpc/sub/root.go#L50) 的 `-c` flag 默认值仍是历史遗留的 `"./frpc.ini"`，使用 TOML 配置时务必显式传 `-c frpc.toml`。
- **排查 `frps` 为何关闭连接**：在 `HandleListener` 里 `CheckAndEnableTLSServerConnWithTimeout` 共享 10 秒（`connReadTimeout`）超时读取首字节和完成 TLS 握手，错误只打在 `debug` 级别日志里。

## 6. 自测题

1. `frps` 在 `NewService` 中同时支持 TCP、WebSocket、HTTP vhost、HTTPS vhost 复用同一个 `bindPort`，优先级从高到低怎么排？
   <details><summary>答案</summary>0：<code>websocketListener</code>（匹配 <code>GET &lt;FrpWebsocketPath&gt;</code>）→ 1：<code>httpVhostListener</code> 与 <code>VhostHTTPSMuxer</code> → 2：<code>tlsListener</code>（首字节 <code>0x17</code> 或 <code>0x16</code>）→ 兜底：<code>DefaultListener()</code>。</details>

2. `frpc` 默认 `transport.tcpMux = true` 时，应用层的 `Ping`/`Pong` 心跳默认开启吗？
   <details><summary>答案</summary>默认不开启。在 [pkg/config/v1/client.go](../../pkg/config/v1/client.go#L158-L165) 与 [pkg/config/v1/server.go](../../pkg/config/v1/server.go#L192-L197) 中，当 <code>TCPMux</code> 为 <code>true</code> 时，<code>HeartbeatInterval</code> / <code>HeartbeatTimeout</code> 默认会被补全为 <code>-1</code>，由 yamux 自带的 keepalive 接管。</details>

3. `frps` 是在 `handleConnection` 里的哪个时机才启动 `Control.worker()` 并发送首批 `ReqWorkConn` 的？
   <details><summary>答案</summary>在 <code>RegisterControl</code> 完成并调用 <code>completeControlLogin</code> 成功写回 <code>LoginResp</code> 之后（调用链：<code>completeLogin</code> → <code>startLocked</code> → <code>go ctl.worker()</code> → <code>ctl.requestWorkConns(ctl.poolCount)</code>）。</details>

4. 为什么 `frpc` 要先执行 `LoadClientConfigResult`，再通过 `Aggregator` 加载后再执行 `CompleteProxyConfigurers`？
   <details><summary>答案</summary>因为客户端支持多配置源（配置文件 <code>ConfigSource</code> + 本地存储 <code>StoreSource</code>）合并与覆盖，必须先把各源原始配置聚合、去重覆盖，再统一按 <code>start</code>/<code>enabled</code> 过滤、补全默认值和做全局校验（见 [cmd/frpc/sub/root.go](../../cmd/frpc/sub/root.go#L137-L180)）。</details>

---

**下一章**：[第 11 章 一次请求的源码之旅](11-request-journey.md)
