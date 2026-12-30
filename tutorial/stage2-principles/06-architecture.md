# 第 6 章 架构与连接模型

> **学习目标**：理解 frp 为什么区分控制连接与工作连接、预建连接池如何降低首包延迟、`transport.tcpMux`（yamux）与传输协议选项如何工作、心跳与断线重连机制
> **预计用时**：1 小时
> **前置**：[第 5 章 运维与安全](../stage1-usage/05-ops-and-security.md)

## 1. 为什么需要它（问题驱动）

如果你自己设计一个内网穿透工具，最直觉的做法是：在公网服务器 `frps` 和内网客户端 `frpc` 之间**只建一条 TCP 长连接**，所有外部用户的请求都塞进这条连接里来回传。很快你会撞上三个难题：

1. **队头阻塞与协议混杂**：如果管理指令（注册代理、心跳、通知）和几十 MB 的文件下载混在同一条无边界字节流上，你得自己设计分帧、流控和优先级，否则一条大流量传输就会把心跳和新的建连请求堵死。
2. **公网无法主动拨入内网**：外部用户连上 `frps` 的 `remotePort` 时，`frps` 不能反过来对内网发起 TCP 握手——必须**由 `frpc` 主动向 `frps` 建连**。
3. **首包延迟（RTT 叠加）**：如果等用户连上 `remotePort` 以后，`frps` 才通知 `frpc`“快来建一条新连接”，用户至少要白白多等 1 个 RTT（外加 TLS 握手可能再多 1~2 个 RTT）才能开始发数据。

frp 的解法非常经典：**控制连接（Control Connection）** 负责信令，**工作连接（Work Connection）** 负责转发用户数据；再加上**预建工作连接池**（`poolCount`）和**流多路复用**（`transport.tcpMux` / `yamux` 或 `quic`），既解耦了信令与数据，又避免了反复建立物理 TCP 连接的开销。

## 2. 概念讲解

### 2.1 控制连接 vs 工作连接

打个比方：**控制连接**像餐厅前台与后厨之间的**对讲机**，始终保持通畅，只传简短指令（“我上线了”“帮我开个 20710 窗口”“再来一个传菜员”）；**工作连接**像一个个**传菜员**，专门端走每位客人的菜（转发一位用户的原始字节流），一条工作连接一次只服务一个外部用户连接，用完即关闭。

| 维度 | 控制连接（Control Conn） | 工作连接（Work Conn） |
|---|---|---|
| 数量 | 每个 `frpc` 实例 **1 条** | 按需建立；空闲池里最多保持 `min(poolCount, maxPoolCount)` 条 |
| 生命周期 | 随客户端在线一直保持 | 从池里取出并绑定给一个用户连接；数据转发结束即关闭 |
| 承载内容 | `Login`/`LoginResp`、`NewProxy`/`NewProxyResp`、`CloseProxy`、`ReqWorkConn`、`Ping`/`Pong`、`NatHole*` | 开头发送 `NewWorkConn` 与 `StartWorkConn`，之后直接透传用户字节流 |
| 加密时机 | 交换完 `Login`/`LoginResp` 后**立刻加密**（v1: AES-128-CFB，v2: AEAD） | 若代理配置了 `useEncryption`/`useCompression`，在 `StartWorkConn` 后包装；否则靠外层 TLS 保护 |
| 服务端/客户端入口 | [`RegisterControl`](../../server/service.go#L993) | [`RegisterWorkConn`](../../server/service.go#L1082) / [`handleReqWorkConn`](../../client/control.go#L140) |

### 2.2 完整连接时序

下面这张时序图涵盖一次 TCP 代理从启动到完成一次用户请求的完整过程：

```mermaid
sequenceDiagram
  participant U as 外部用户
  participant S as frps(公网)
  participant C as frpc(内网)
  participant L as 本地服务

  Note over C,S: 阶段 1：建立控制连接与登录
  C->>S: 建立连接/打开 Stream 1，发送 Login
  S-->>C: 返回 LoginResp(run_id)
  Note over C,S: 此后控制连接切入应用层加密信道

  Note over C,S: 阶段 2：注册代理与预建工作连接池
  par 注册代理
    C->>S: NewProxy(name, type, remotePort)
    Note over S: 监听 remotePort
    S-->>C: NewProxyResp(remote_addr)
  and 预建连接池 (worker 启动即触发)
    S->>C: ReqWorkConn × min(poolCount, maxPoolCount)
    C->>S: 新建连接/Stream + NewWorkConn(run_id)
    Note over S: 放入 Control.workConnCh
  end

  Note over U,L: 阶段 3：用户连接到达与数据转发
  U->>S: TCP 连接 remotePort
  S->>S: GetWorkConnFromPool -> GetWorkConn()
  Note over S: 若池剩余 < poolCount，再发 1 个 ReqWorkConn 补池
  S->>C: 在工作连接上发送 StartWorkConn(proxy_name, src, dst)
  C->>L: 连接 localIP:localPort
  U<<->>L: 双向拷贝 (joinUserConnection / libio.Join)
  Note over C,S: 用户断开后关闭该工作连接
```

### 2.3 预建连接池（`poolCount` / `transport.maxPoolCount`）与按需补池

- **默认值与上限**：
  - `frpc` 侧 `transport.poolCount` 默认值为 `1`（[`ClientTransportConfig.Complete`](../../pkg/config/v1/client.go#L149)）。
  - `frps` 侧 `transport.maxPoolCount` 默认值为 `5`（[`ServerTransportConfig.Complete`](../../pkg/config/v1/server.go#L187)）。
  - `frps` 在 [`NewControl`](../../server/control.go#L450) 中取两者最小值作为实际池大小：

    ```go
    effectivePoolCount := min(int64(sessionCtx.LoginMsg.PoolCount), sessionCtx.ServerCfg.Transport.MaxPoolCount)
    ```

    缓冲 channel 容量在此基础上额外加了 `workConnPoolCapacityOffset = 10`（[`server/control.go#L50`](../../server/control.go#L50)），用来容纳网络抖动导致的“迟到”工作连接而不至于立刻丢弃。
- **启动预建**：`frps` 的 [`Control.worker`](../../server/control.go#L814) 一启动就会发送 `poolCount` 条 `ReqWorkConn`（所以 `poolCount = 3` 时，`frpc` 会立即预建 3 条工作连接并注册进 `workConnCh`）。
- **命中 vs 未命中（[`GetWorkConn`](../../server/control.go#L641)）**：
  - **命中池（pool hit）**：立刻从 `workConnCh` 取出一条就绪连接；若剩余数量 `< ctl.poolCount`，立即补发 **1** 条 `ReqWorkConn`。
  - **池为空（pool miss）**：先发送 1 条 `ReqWorkConn`，然后阻塞等待 `workConnCh` 或 `userConnTimeout`（默认 `10` 秒，[`pkg/config/v1/server.go#L127`](../../pkg/config/v1/server.go#L127)）超时。注意：未命中成功拿到连接后**不会**再多发一次 `ReqWorkConn`，避免高并发下池子雪崩膨胀。
- **补池兜底**：如果 `frpc` 建连失败，`frps` 不会收到回复。因此 [`finishWorkConnRequest`](../../server/control.go#L696) 会在空闲 `userConnTimeout` 后触发一次 [`checkWorkConnPool`](../../server/control.go#L717)，检查并按缺口补发 `ReqWorkConn`（单次上限同样为 `workConnPoolCapacityOffset`）。

> 提示：想亲眼看到 `GetWorkConnFromPool` 和 `StartWorkConn` 的真实日志？可以在下一章的 [Lab07 协议追踪](../labs/lab07-protocol-trace/) 中观察 `poolCount = 3` 时的预建与补池计数。

### 2.4 `transport.tcpMux`（yamux）：工作连接是 stream，不是新 TCP 连接

这是新手最容易误解的一点：**默认情况下（`transport.tcpMux = true`），工作连接和 `poolCount` 预建池并不会额外建立新的 TCP 连接！**

frp 引入了 [`github.com/fatedier/yamux`](../../client/connector.go#L28)（在单个 TCP 连接上多路复用多个逻辑流 `stream`）：

```mermaid
flowchart LR
  subgraph frpc
    CC["Control (Stream 1)"]
    W1["WorkConn (Stream 3)"]
    W2["WorkConn (Stream 5)"]
    W3["WorkConn (Stream 7)"]
  end
  subgraph frps
    SC["Control (Stream 1)"]
    SW1["WorkConn (Stream 3)"]
    SW2["WorkConn (Stream 5)"]
    SW3["WorkConn (Stream 7)"]
  end
  CC --- MUX["1 条底层 TCP 连接<br/>(yamux.Session)"]
  W1 --- MUX
  W2 --- MUX
  W3 --- MUX
  MUX --- SC
  MUX --- SW1
  MUX --- SW2
  MUX --- SW3
```

核实源码可以看到两条路径的差异：

- **客户端 [`defaultConnectorImpl`](../../client/connector.go#L122)**：
  - `Open()`：如果 `tcpMux` 为 `true`，只拨号 **1 次** `realConnect()`，再用 `fmux.Client(conn, c.yamuxConfig())` 创建共享的 `muxSession`。
  - `Connect()`：当 `c.muxSession != nil` 时，调用 `c.muxSession.OpenStream()` 打开一个新的 yamux 逻辑流；否则才调用 `c.realConnect()` 建立新的底层连接。
- **服务端 [`HandleListener`](../../server/service.go#L862)**：
  - 当 `tcpMux` 为 `true`（且非内部连接）时，调用 `fmux.Server(frpConn, svr.yamuxConfig(ctx))` 包装底层连接，然后循环 `session.AcceptStream()`，把每个 stream 交给 `svr.handleConnection` 处理（就像对待一条独立连接一样）。
  - 注意：`frps` 和 `frpc` 的 `transport.tcpMux` 开关必须**保持一致**！
- **yamux 窗口与保活调优**：在 [`NewYamuxConfig`](../../pkg/util/net/stream.go#L30) 中，frp 将初始流窗口调大为 `512 KiB`，最大可动态增长到 `6 MiB`，防止高带宽长延迟（高 BDP）链路上吞吐受限。

### 2.5 传输协议选项（`transport.protocol`）

`frpc` 的 `transport.protocol` 支持 5 种传输协议（[`pkg/config/v1/validation/validation.go#L25`](../../pkg/config/v1/validation/validation.go#L25)），不同协议在 `frps` 侧的监听方式与 `tcpMux` 关系如下：

| `transport.protocol` | 底层传输 | `frps` 监听配置 | 特点与适用场景 |
|---|---|---|---|
| `tcp`（默认） | TCP | `bindPort` | 最稳定、兼容性最好，支持 `proxyURL` 走 HTTP/SOCKS5/NTLM 代理 |
| `kcp` | UDP（`kcp-go`） | `kcpBindPort` | 以带宽换低延迟，适合丢包较高的弱网环境；内部参数见 [`ListenKcp`](../../pkg/util/net/kcp.go#L35) |
| `quic` | UDP（`quic-go`） | `quicBindPort` | **原生内置 TLS 1.3 与流多路复用**，[`quicConnector.Connect`](../../client/connector.go#L398) 直接调用 `OpenStreamSync`，无需再套 yamux |
| `websocket` | TCP + HTTP Upgrade（`/~!frp`） | 复用 `bindPort` | 通过 `muxer` 匹配 `"GET /~!frp"` 前缀分流（[`server/service.go#L319`](../../server/service.go#L319)），适合穿过只允许 HTTP/WebSocket 的网关 |
| `wss` | TCP + TLS + WebSocket | 复用 `bindPort` | 客户端先做标准 TLS 握手再做 WebSocket 升级（[`client/connector.go#L199`](../../client/connector.go#L199)），常见于前置 Nginx/Caddy 反代 |

### 2.6 心跳机制与 `tcpMux` 下的行为

frp 有**两层**保活机制，初学者经常混淆：

1. **应用层心跳（`Ping` / `Pong`）**：
   - 客户端在 [`heartbeatWorker`](../../client/control.go#L289) 里每隔 `heartbeatInterval` 秒发一次 `Ping`，并每秒检查距上次收到 `Pong` 是否超过 `heartbeatTimeout` 秒。
   - 服务端在 [`startLocked`](../../server/control.go#L535) 中启动定时器，调用 [`checkHeartbeat`](../../server/control.go#L764) 判断是否超过 `heartbeatTimeout` 秒未收到 `Ping`。
2. **多路复用层心跳（yamux `KeepAlive` / QUIC `KeepAlivePeriod`）**：
   - yamux 使用 [`transport.tcpMuxKeepaliveInterval`](../../pkg/config/v1/client.go#L157)（两端默认均为 `30` 秒）周期性发送 yamux `Ping` 帧（Type=2）。
   - QUIC 使用 `transport.quic.keepalivePeriod`（默认 `10` 秒）与 `maxIdleTimeout`（默认 `30` 秒，[`pkg/config/v1/common.go#L44`](../../pkg/config/v1/common.go#L44)）。

**关键结论（已在源码中核实）**：当 `transport.tcpMux = true`（默认）时，**frp 默认关闭应用层心跳**，改用 yamux 的心跳保活！

| 配置项 | `tcpMux = true`（默认） | `tcpMux = false` | 源码位置 |
|---|---|---|---|
| `frpc` `heartbeatInterval` | **`-1`**（关闭） | **`30`** 秒 | [`pkg/config/v1/client.go#L158-L165`](../../pkg/config/v1/client.go#L158-L165) |
| `frpc` `heartbeatTimeout` | **`-1`**（关闭） | **`90`** 秒 | [`pkg/config/v1/client.go#L158-L165`](../../pkg/config/v1/client.go#L158-L165) |
| `frps` `heartbeatTimeout` | **`-1`**（关闭） | **`90`** 秒 | [`pkg/config/v1/server.go#L192-L197`](../../pkg/config/v1/server.go#L192-L197) |
| `tcpMuxKeepaliveInterval` | **`30`** 秒 | 不生效 | [`pkg/config/v1/client.go#L157`](../../pkg/config/v1/client.go#L157) / [`server.go#L189`](../../pkg/config/v1/server.go#L189) |

> 注：`conf/frpc_full_example.toml` 第 160 行的注释里还写着“default value of heartbeatInterval is 10”，但实际 v0.73.0 代码里的默认值是：开启 `tcpMux` 时 `-1`，关闭 `tcpMux` 时 `30`。阅读代码比只看注释更可靠。另外，如果你显式开启了 `auth.additionalScopes = ["HeartBeats"]` 并手动设置了正的 `heartbeatInterval`，应用层心跳仍会按配置工作。

### 2.7 断线重连（`loopLoginUntilSuccess`）

当控制连接因网络抖动或 `frps` 重启断开后，`frpc` 的恢复流程位于 [`client/service.go`](../../client/service.go)：

1. 首次启动在 [`Service.Run`](../../client/service.go#L258) 中调用 [`loopLoginUntilSuccess`](../../client/service.go#L387)（`maxInterval = 10s`，受 `loginFailExit` 控制——默认为 `true`，首次登录失败就退出）。
2. 登录成功后，`Service.Run` 启动后台协程 [`keepControllerWorking`](../../client/service.go#L337) 阻塞等待 `<-ctl.Done()`。
3. 一旦控制连接关闭，`keepControllerWorking` 使用 `wait.NewFastBackoffManager` 外层循环重新调用 `loopLoginUntilSuccess(20s, false)`（不再因失败退出）：
   - **快速重试**：1 分钟内前 `3` 次退出按约 `200ms`（带 `0.5` 抖动）快速重连。
   - **指数退避**：此后按 `1s × 2^n`（带 `0.1` 抖动）增长，上限 `20s`。
   - **复用 `runID`**：重连时携带之前的 `svr.runID` 发给 `frps`，服务端在 [`RegisterControl`](../../server/service.go#L993) 中发现相同 `runID` 后会调用 `oldCtl.Replaced(ctl)` 优雅替换旧的 controller，清理旧代理并接管。

## 3. 源码走读（核心代码对照）

如果你现在想快速把原理和代码对上号，可以按以下顺序点开 4 个片段（第 11 章会做更细的逐行追踪）：

1. **客户端复用逻辑**：[`client/connector.go#L122-L152`](../../client/connector.go#L122-L152) —— `Open()` 建 yamux session，`Connect()` 返回 `OpenStream()` 或新 TCP 连接。
2. **服务端池大小与取连接**：[`server/control.go#L460`](../../server/control.go#L460) 计算 `effectivePoolCount`；[`server/control.go#L641-L691`](../../server/control.go#L641-L691) 实现 `GetWorkConn`。
3. **代理侧绑定工作连接**：[`server/proxy/proxy.go#L154-L207`](../../server/proxy/proxy.go#L154-L207) 在取出 `WorkConn` 后立刻发 `StartWorkConn`；[`client/proxy/proxy.go#L207-L291`](../../client/proxy/proxy.go#L207-L291) 拨号本地服务并调用 `libio.Join`。
4. **验证实验**：下一章配套的 [Lab07 协议追踪](../labs/lab07-protocol-trace/) 会分别在 `tcpMux = true` 与 `tcpMux = false`（均为 `poolCount = 3`）下统计 `frps` 上的 TCP 连接数——你会亲眼看到 **`1` 条 vs `4` 条（1 控制 + 3 预建工作连接）**。

## 4. 深入一步（可选）

### 4.1 预登录门控（`preLoginGate`）

在 `tcpMux`（yamux）和 `quic` 等多路复用传输下，一个恶意的 TCP/UDP 客户端可能只建连不登录，然后疯狂打开上万个 stream 耗尽内存。frps 在 [`server/prelogin_gate.go`](../../server/prelogin_gate.go#L25) 中加了保护：

- 登录成功前，单个复用会话最多只允许打开 **`maxPreLoginStreams = 2`** 个 stream；
- 若创建会话后 **`preLoginTimeout = 30s`** 内未完成 `Login`，直接关闭整个 session；
- 登录成功后调用 `markLoggedIn()`（[`server/service.go#L619`](../../server/service.go#L619)），之后不再限制 stream 数量。

### 4.2 `websocket` 与 `wss` 到底差在哪里？

在 [`defaultConnectorImpl.realConnect`](../../client/connector.go#L179) 中可以看到两者的 hook 顺序正好相反：
- `protocol = "websocket"`：先做 HTTP WebSocket 升级（`GET /~!frp`），如果 `tls.enable = true`，TLS 握手跑在 WebSocket **内部**（适合直连 `frps`）。
- `protocol = "wss"`：强制先做标准 TLS 握手（Priority 100），再在 TLS 隧道内做 WebSocket 升级（Priority 110），这样前置 Nginx/Caddy 就能终结 HTTPS 并把 `/~!frp` 反代给后端的 `frps`。

## 5. 常见坑 & 排错

- **`tcpMux` 两端不一致**：如果 `frpc` 开了 `tcpMux = true` 而 `frps` 设成 `tcpMux = false`（或反过来），`frps` 会把 yamux 的 12 字节帧头误认为 frp 协议消息，直接断开连接。报错常见 `read wire protocol magic` 或 `EOF`。
- **误以为 `poolCount` 越大越好**：`frps` 还会用 `transport.maxPoolCount`（默认 `5`）截断上限；而且即使开启了 `tcpMux`，每条预建工作连接也会在服务端占用一个 goroutine 和一个 `WorkConn` 槽位。一般 Web/SSH 场景保持 `1~5` 即可。
- **使用 `nc`/端口探活导致连接池抖动**：只要外部有监控程序每秒 TCP connect 一次 `remotePort` 探活，`frps` 都会认为来了新用户连接，取走 1 条工作连接并向 `frpc` 发 `ReqWorkConn` 补池，同时在 `frpc` 日志里刷 `connect to local service` 或 `join connections closed`。
- **旧 `frps` 不支持 `kcp`/`quic`**：使用 `transport.protocol = "kcp"` 或 `"quic"` 时，别忘了在 `frps.toml` 里配置对应的 `kcpBindPort` / `quicBindPort`（UDP 端口），并放行防火墙 UDP 规则。

## 6. 自测题

1. **为什么 `frps` 收到用户连接时不能直接对 `frpc` 发起 TCP 连接，而要通过 `ReqWorkConn` 让 `frpc` 反向连上来？**
   <details><summary>答案</summary>
   因为 `frpc` 通常位于家庭宽带、公司内网的 NAT 或防火墙之后，没有可被公网直接路由的 IP 和入站端口；只能由 `frpc` 主动向拥有公网 IP 的 `frps` 发起出站连接。
   </details>

2. **默认配置下（`tcpMux = true`），如果 `frpc` 设置 `transport.poolCount = 3`、`frps` 保持默认 `transport.maxPoolCount = 5`，在没有外部用户访问时，`frps:7000` 上能看到几条来自该 `frpc` 的 `ESTABLISHED` TCP 连接？如果 `tcpMux = false` 呢？**
   <details><summary>答案</summary>
   - `tcpMux = true`：**1 条**（控制连接与 3 条预建工作连接都是这条 TCP 连接上的 yamux stream）。
   - `tcpMux = false`：**4 条**（1 条控制连接 + 3 条预建工作连接）。
   </details>

3. **默认配置（`tcpMux = true`）下，frp 还会每 30 秒发送应用层的 `Ping` / `Pong` 消息吗？**
   <details><summary>答案</summary>
   不会。当 `tcpMux = true` 时，[`ClientTransportConfig.Complete`](../../pkg/config/v1/client.go#L158) 和 [`ServerTransportConfig.Complete`](../../pkg/config/v1/server.go#L192) 会把应用层的 `heartbeatInterval` / `heartbeatTimeout` 默认设为 `-1`（关闭），改为依赖 yamux 的 `KeepAlive`（默认 `tcpMuxKeepaliveInterval = 30` 秒）。
   </details>

4. **`frpc` 首次启动时 `frps` 还没起来，它会一直重试直到连上吗？**
   <details><summary>答案</summary>
   默认不会。`loginFailExit` 默认为 `true`（[`pkg/config/v1/client.go#L89`](../../pkg/config/v1/client.go#L89)），首次登录失败 `frpc` 会直接退出。如果希望一直重试，需要显式设置 `loginFailExit = false`。但一旦首次登录成功，后续断线会由 `keepControllerWorking` 自动无限重连。
   </details>

---

下一章：[第 7 章 通信协议](07-protocol.md)
