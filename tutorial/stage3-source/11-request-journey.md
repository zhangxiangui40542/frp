# 第 11 章 一次请求的源码之旅

> **学习目标**：沿着 Lab01 的一次 TCP 代理请求，逐站走完 `frps` 与 `frpc` 之间从 Accept 到双向拷贝的 12 个核心源码停靠站，彻底看懂"内网穿透数据到底怎么流"
> **预计用时**：2 小时（含 [Lab08 断点调试](../labs/lab08-debug-source/)）
> **前置**：[第 10 章 启动流程](10-startup-flow.md)、[第 6 章 架构与连接模型](../stage2-principles/06-architecture.md)

## 1. 为什么需要它

很多教程讲完原理图就结束了，真到排查延迟抖动、连接池打满、限速位置不对，或者想自己改转发逻辑时，还是不知道代码落在哪一行。

这一章是整套教程的核心：我们拿 **Lab01 的 `web-http` TCP 代理**（`bindPort = 20100`、`remotePort = 20110`、`localIP = "127.0.0.1"`、`localPort = 20150`，见 [lab01-local-tcp/frpc.toml](../labs/lab01-local-tcp/frpc.toml)）做标本，追踪一次 `curl http://127.0.0.1:20110/` 经过的 **12 个源码停靠站**。

## 2. 概念讲解：全景时序图

先把整条路线记在脑子里，下面每一站都对应图里的一步：

```mermaid
sequenceDiagram
  autonumber
  participant U as 外部用户 (curl)
  participant SP as frps TCPProxy / BaseProxy
  participant SC as frps Control / ControlManager
  participant CC as frpc Control
  participant CP as frpc Wrapper / BaseProxy
  participant L as 本地服务 (127.0.0.1:20150)

  Note over SP: 站1: 监听 :20110
  U->>SP: TCP 连接 :20110
  Note over SP: 站2-3: Accept → handleUserTCPConnection
  SP->>SC: 站4: GetWorkConnFromPool() → GetWorkConn()
  alt 池空（或消费备连接后低于 poolCount）
    SC->>CC: 站5: ReqWorkConn (经控制连接)
    CC->>SC: 站6: 新建流 + NewWorkConn(runID)
    Note over SC: 站7-8: Service.RegisterWorkConn → workConnCh
  end
  SC-->>SP: 返回 *proxy.WorkConn
  SP->>CC: 站9: StartWorkConn(proxyName, src, dst) (经工作连接)
  CC->>CP: 站10: HandleWorkConn → InWorkConn → HandleTCPWorkConnection
  Note over SP,CP: 站11: wrapWorkConn (加密 / 压缩 / 限速)
  CP->>L: 站12: libnet.Dial("127.0.0.1:20150")
  U<<->>L: 站12: libio.Join 双向拷贝
```

## 3. 动手实验与 12 个源码停靠站

> 建议一边对照本节代码，一边打开 [Lab08 断点调试](../labs/lab08-debug-source/) 用 Delve 把流程亲手单步跑一遍。

### 第 1 站：`TCPProxy.Run()` 申请并监听远程端口

位置：[server/proxy/tcp.go#L66-L88](../../server/proxy/tcp.go#L66-L88)

```go
	} else {
		pxy.realBindPort, err = pxy.rc.TCPPortManager.Acquire(pxy.name, pxy.cfg.RemotePort)
		if err != nil {
			return
		}
		defer func() {
			if err != nil {
				pxy.rc.TCPPortManager.Release(pxy.realBindPort)
			}
		}()
		listener, errRet := net.Listen("tcp", net.JoinHostPort(pxy.serverCfg.ProxyBindAddr, strconv.Itoa(pxy.realBindPort)))
		if errRet != nil {
			err = errRet
			return
		}
		pxy.listeners = append(pxy.listeners, listener)
		xl.Infof("tcp proxy listen port [%d]", pxy.cfg.RemotePort)
	}

	pxy.cfg.RemotePort = pxy.realBindPort
	remoteAddr = fmt.Sprintf(":%d", pxy.realBindPort)
	pxy.startCommonTCPListenersHandler()
	return
```

**一句话解释**：`frps` 收到 `NewProxy` 后，先通过 `TCPPortManager.Acquire` 确认端口 `20110` 可用且符合 `allowPorts`，再真正 `net.Listen("tcp", ":20110")`，最后把监听器交给公共接收循环。

**想一想**：如果 `frpc.toml` 里写的是 `remotePort = 0`，`pxy.realBindPort` 会怎么来？（提示：去 `server/ports/ports.go` 查 `Acquire`。）

---

### 第 2 站：`startCommonTCPListenersHandler()` 接受用户连接

位置：[server/proxy/proxy.go#L244-L262](../../server/proxy/proxy.go#L244-L262)

```go
	for _, listener := range pxy.listeners {
		go func(l net.Listener) {
			for {
				c, err := netpkg.AcceptWithRetry(l, func(err error, delay time.Duration) {
					xl.Infof("met temporary error: %s, sleep for %s ...", err, delay)
				})
				if err != nil {
					if errors.Is(err, net.ErrClosed) || errors.Is(err, group.ErrListenerClosed) {
						xl.Debugf("listener is closed: %v", err)
					} else {
						xl.Warnf("listener accept error: %v", err)
					}
					return
				}
				xl.Infof("get a user connection [%s]", c.RemoteAddr().String())
				go pxy.handleUserTCPConnection(ctx, c)
			}
		}(listener)
	}
```

**一句话解释**：每个监听器独立起一个 accept goroutine，每进来一个 `curl` 连接就打印 `get a user connection` 并派生一个 goroutine 执行 `handleUserTCPConnection`。

**想一想**：为什么第 247 行要用 `AcceptWithRetry` 而不是直接调 `l.Accept()`？

---

### 第 3 站：`handleUserTCPConnection()` 执行插件钩子并准备取连接

位置：[server/proxy/proxy.go#L307-L330](../../server/proxy/proxy.go#L307-L330)

```go
func (pxy *BaseProxy) handleUserTCPConnection(ctx context.Context, userConn net.Conn) {
	xl := xlog.FromContextSafe(pxy.Context())
	defer userConn.Close()

	cfg := pxy.configurer.GetBaseConfig()
	// server plugin hook
	rc := pxy.GetResourceController()
	content := &plugin.NewUserConnContent{
		User:       pxy.GetUserInfo(),
		ProxyName:  pxy.GetName(),
		ProxyType:  cfg.Type,
		RemoteAddr: userConn.RemoteAddr().String(),
	}
	_, err := rc.PluginManager.NewUserConn(ctx, content)
	if err != nil {
		xl.Warnf("the user conn [%s] was rejected, err:%v", content.RemoteAddr, err)
		return
	}

	// try all connections from the pool
	workConn, err := pxy.GetWorkConnFromPool(userConn.RemoteAddr(), userConn.LocalAddr())
	if err != nil {
		return
	}
```

**一句话解释**：先触发服务端管理插件的 `NewUserConn` 钩子（可用于 IP 黑名单、访问审计），放行后立即去工作连接池申请一条通往 `frpc` 的工作连接。

**想一想**：如果服务端插件在这里返回了拒绝错误，`frpc` 和本地 `127.0.0.1:20150` 会收到任何连接或字节吗？

---

### 第 4 站：`GetWorkConnFromPool()` 带重试地借出工作连接

位置：[server/proxy/proxy.go#L154-L166](../../server/proxy/proxy.go#L154-L166)

```go
func (pxy *BaseProxy) GetWorkConnFromPool(src, dst net.Addr) (workConn net.Conn, err error) {
	xl := xlog.FromContextSafe(pxy.ctx)
	// try all connections from the pool
	for i := 0; i < pxy.poolCount+1; i++ {
		var pxyWorkConn *WorkConn
		if pxyWorkConn, err = pxy.getWorkConnFn(); err != nil {
			xl.Warnf("failed to get work connection: %v", err)
			return
		}
		if xl.IsDebugEnabled() {
			xl.Debugf("get a new work connection: [%s]", pxyWorkConn.conn.RemoteAddr().String())
		}
```

**一句话解释**：`pxy.getWorkConnFn` 就是 `server/control.go` 的 `ctl.GetWorkConn`（在 [server/control.go#L980](../../server/control.go#L980) 注入），循环 `poolCount+1` 次是为了在池里拿到一条"已经死掉的陈旧连接"时能够丢弃重试（写 `StartWorkConn` 见第 9 站）。

**想一想**：为什么循环次数上限是 `pxy.poolCount + 1` 而不是 `1`？

---

### 第 5 站：`Control.GetWorkConn()` 出池与池空补货（`ReqWorkConn`）

位置：[server/control.go#L658-L688](../../server/control.go#L658-L688)

```go
	select {
	case workConn, ok = <-ctl.workConnCh:
		if !ok {
			err = pkgerr.ErrCtlClosed
			return
		}
		xl.Debugf("get work connection from pool")
		// Replace a consumed spare, but let surplus late arrivals drain.
		if len(ctl.workConnCh) < ctl.poolCount {
			replace = true
			_ = ctl.msgDispatcher.Send(&msg.ReqWorkConn{})
		}
	default:
		// A miss already requests its own connection. Asking again on success
		// would create one extra spare per concurrent miss.
		if err := ctl.msgDispatcher.Send(&msg.ReqWorkConn{}); err != nil {
			return nil, fmt.Errorf("control is already closed")
		}

		select {
		case workConn, ok = <-ctl.workConnCh:
			if !ok {
				err = pkgerr.ErrCtlClosed
				return
			}

		case <-time.After(time.Duration(ctl.sessionCtx.ServerCfg.UserConnTimeout) * time.Second):
			err = fmt.Errorf("timeout trying to get work connection")
			return
		}
	}
```

**一句话解释**：如果 `ctl.workConnCh` 里有现成工作连接就立刻拿走（顺便检查剩余数量低于 `poolCount` 时异步补发一个 `ReqWorkConn`）；如果池空了，就通过控制连接发 `ReqWorkConn` 并最多阻塞等待 `userConnTimeout`（默认 10s）。

**想一想**：池空分支（`default`）在等到 `workConn` 之后为什么**没有**像命中分支那样再发一次 `ReqWorkConn`？

---

### 第 6 站：`client/control.go` `handleReqWorkConn()` 主动回连服务端

位置：[client/control.go#L140-L164](../../client/control.go#L140-L164)

```go
func (ctl *Control) handleReqWorkConn(_ msg.Message) {
	xl := ctl.xl
	workConn, err := ctl.connectServer()
	if err != nil {
		xl.Warnf("start new connection to server error: %v", err)
		return
	}

	m := &msg.NewWorkConn{
		RunID: ctl.sessionCtx.RunID,
	}
	if err = ctl.sessionCtx.Auth.Setter.SetNewWorkConn(m); err != nil {
		xl.Warnf("error during NewWorkConn authentication: %v", err)
		workConn.Close()
		return
	}
	timeout := time.Duration(ctl.sessionCtx.Common.Transport.DialServerTimeout) * time.Second
	err = withWriteDeadline(workConn, timeout, func() error {
		return workConn.WriteMsg(m)
	})
	if err != nil {
		xl.Warnf("work connection write to server error: %v", err)
		workConn.Close()
		return
	}
```

**一句话解释**：`frpc` 在 [registerMsgHandlers](../../client/control.go#L282) 里把 `ReqWorkConn` 注册成了 `msg.AsyncHandler`（每条消息独立开 goroutine），这里向 `frps` 打开一条新连接/新 yamux 流，附上 `RunID`（和可选鉴权信息）发送 `NewWorkConn`。

**想一想**：为什么 `ReqWorkConn` 要包一层 `msg.AsyncHandler`，而 `Pong` 不需要？

---

### 第 7 站：`Service.RegisterWorkConn()` 校验并执行插件 hook

位置：[server/service.go#L1095-L1118](../../server/service.go#L1095-L1118)

```go
	if workWireProtocol != ctl.sessionCtx.WireProtocol {
		return fmt.Errorf("work connection wire protocol mismatch: got %s want %s", workWireProtocol, ctl.sessionCtx.WireProtocol)
	}

	// server plugin hook
	content := &plugin.NewWorkConnContent{
		User: plugin.UserInfo{
			User:  ctl.sessionCtx.LoginMsg.User,
			Metas: ctl.sessionCtx.LoginMsg.Metas,
			RunID: ctl.sessionCtx.LoginMsg.RunID,
		},
		NewWorkConn: *newMsg,
	}
	retContent, err := svr.pluginManager.NewWorkConn(ctl.ctx, content)
	if err == nil {
		newMsg = &retContent.NewWorkConn
		// Check auth.
		err = ctl.sessionCtx.AuthVerifier.VerifyNewWorkConn(ctl.ctx, newMsg)
	}
	if err != nil {
		return err
	}
	return svr.ctlManager.RegisterWorkConn(ctl, proxy.NewWorkConn(workConn))
}
```

**一句话解释**：`frps` 在 `handleConnection` 的 `case *msg.NewWorkConn:`（[server/service.go#L665](../../server/service.go#L665)）里调用本函数，按 `RunID` 找到对应 `Control`，核对 wire 协议版本、执行 `NewWorkConn` 插件 hook 与鉴权，再把连接包成 `*proxy.WorkConn` 交给 `ControlManager`。

**想一想**：为什么工作连接在注册阶段就要带上 `RunID` 并校验 `workWireProtocol`？

---

### 第 8 站：`ControlManager.RegisterWorkConn()` 存入 `workConnCh` 连接池

位置：[server/control.go#L325-L339](../../server/control.go#L325-L339)

```go
	ctl.lifecycleMu.Lock()
	defer ctl.lifecycleMu.Unlock()
	if ctl.state != controlStateRunning {
		return fmt.Errorf("client control for run id [%s] is not running", ctl.runID)
	}

	select {
	case ctl.workConnCh <- conn:
		ctl.xl.Debugf("new work connection registered")
		return nil
	default:
		ctl.xl.Debugf("work connection pool is full, discarding")
		return fmt.Errorf("work connection pool is full, discarding")
	}
}
```

**一句话解释**：确认 `ctl` 仍是当前代际且处于 `controlStateRunning` 后，以**非阻塞** `select` 把工作连接塞进 `ctl.workConnCh`（容量为 `poolCount + 10`，见 [server/control.go#L50](../../server/control.go#L50) 与 [L471](../../server/control.go#L471)）；一旦放进去，第 5 站里正在阻塞等待的 `<-ctl.workConnCh` 就会立刻被唤醒！

**想一想**：如果 `select` 没有 `default` 分支，当客户端多发了一批工作连接把通道填满时会发生什么？

---

### 第 9 站：`BaseProxy.GetWorkConnFromPool()` 发送 `StartWorkConn`

位置：[server/proxy/proxy.go#L184-L200](../../server/proxy/proxy.go#L184-L200)

```go
		workConn, err = pxyWorkConn.Start(&msg.StartWorkConn{
			ProxyName: pxy.GetName(),
			SrcAddr:   srcAddr,
			SrcPort:   uint16(srcPort),
			DstAddr:   dstAddr,
			DstPort:   uint16(dstPort),
			Error:     "",
		})
		if err != nil {
			xl.Warnf("failed to send message to work connection from pool: %v, times: %d", err, i)
			pxyWorkConn.Close()
			workConn = nil
		} else {
			workConn = netpkg.NewContextConn(pxy.ctx, workConn)
			break
		}
	}
```

**一句话解释**：从池里刚拿出的工作连接是"通用匿名通道"（属于某个 `frpc`，还不属于某个具体代理），这里调用 [`WorkConn.Start`](../../server/proxy/proxy.go#L60-L65) 在**这条工作连接本身**上发送 `StartWorkConn`，把目标代理名 `web-http` 和用户源/目的地址通知给 `frpc`；从下一字节起，这条连接就正式变为数据通道。

**想一想**：为什么 `StartWorkConn` 要走**工作连接本身**发送，而不是走控制连接？

---

### 第 10 站：`frpc` 收到 `StartWorkConn` 并分派给目标代理

位置：[client/control.go#L166-L182](../../client/control.go#L166-L182)

```go
	var startMsg msg.StartWorkConn
	if err = workConn.ReadMsgInto(&startMsg); err != nil {
		xl.Tracef("work connection closed before response StartWorkConn message: %v", err)
		workConn.Close()
		return
	}
	if startMsg.Error != "" {
		xl.Errorf("StartWorkConn contains error: %s", startMsg.Error)
		workConn.Close()
		return
	}

	startMsg.ProxyName = naming.StripUserPrefix(ctl.sessionCtx.Common.User, startMsg.ProxyName)

	// dispatch this work connection to related proxy
	ctl.pm.HandleWorkConn(startMsg.ProxyName, workConn, &startMsg)
}
```

**一句话解释**：第 6 站发完 `NewWorkConn` 后，同一 goroutine 就一直阻塞在 `workConn.ReadMsgInto(&startMsg)` 等着 `frps` 分配任务；收到 `StartWorkConn` 后剥离 `user.` 前缀，依次经过 [`proxy.Manager.HandleWorkConn`](../../client/proxy/proxy_manager.go#L103-L112) → [`Wrapper.InWorkConn`](../../client/proxy/proxy_wrapper.go#L257-L271)（新起 goroutine）→ [`BaseProxy.InWorkConn`](../../client/proxy/proxy.go#L185-L192) → `HandleTCPWorkConnection`。

**想一想**：工作连接在池里空闲等待时，客户端对应的 goroutine 停在代码哪一行？

---

### 第 11 站：`wrapWorkConn()` 加密、压缩与限速包装

位置：[client/proxy/proxy.go#L164-L179](../../client/proxy/proxy.go#L164-L179)

```go
// The client limits bytes on the wire, below encryption and compression.
func (pxy *BaseProxy) wrapWorkConn(conn net.Conn, block cipher.Block) (net.Conn, error) {
	wrapped := limit.NewConn(conn, pxy.limiter)
	if pxy.baseCfg.Transport.UseEncryption {
		encrypted, err := netpkg.WithEncryptionBlockConn(wrapped, block)
		if err != nil {
			_ = wrapped.Close()
			return nil, fmt.Errorf("create encryption stream error: %w", err)
		}
		wrapped = encrypted
	}
	if pxy.baseCfg.Transport.UseCompression {
		wrapped = netpkg.WithCompressionConn(wrapped)
	}
	return wrapped, nil
}
```

**一句话解释**：按"加密 → 压缩"顺序把原始 `workConn` 包装成流（`WithEncryptionBlockConn` 与 `WithCompressionConn` 实现在 [pkg/util/net/stream.go](../../pkg/util/net/stream.go#L53-L89)）；对照服务端 [`BaseProxy.wrapWorkConn`](../../server/proxy/proxy.go#L265-L280)，两者对称，唯一差异是**限速器位置**——客户端在最底层限制线上字节，服务端在最顶层限制未压缩的应用载荷。

**想一想**：如果同时开启 `useEncryption = true` 和 `useCompression = true`，写入数据时是先压缩还是先加密？为什么不能反过来？

---

### 第 12 站：拨号本地服务 `127.0.0.1:20150` 并双向拷贝

位置：[client/proxy/proxy.go#L264-L287](../../client/proxy/proxy.go#L264-L287)

```go
	localConn, err := libnet.Dial(
		net.JoinHostPort(baseCfg.LocalIP, strconv.Itoa(baseCfg.LocalPort)),
		libnet.WithTimeout(10*time.Second),
	)
	if err != nil {
		xl.Warnf("connect to local service [%s:%d] error: %v", baseCfg.LocalIP, baseCfg.LocalPort, err)
		return
	}

	if xl.IsDebugEnabled() {
		xl.Debugf("join connections, localConn(l[%s] r[%s]) workConn(l[%s] r[%s])", localConn.LocalAddr().String(),
			localConn.RemoteAddr().String(), workConn.LocalAddr().String(), workConn.RemoteAddr().String())
	}

	if connInfo.ProxyProtocolHeader != nil {
		if _, err := connInfo.ProxyProtocolHeader.WriteTo(localConn); err != nil {
			localConn.Close()
			xl.Warnf("write proxy protocol header to local conn error: %v", err)
			return
		}
	}

	_, _, errs := libio.Join(localConn, remote)
	xl.Debugf("join connections closed")
```

**一句话解释**：`frpc` 拨通内网 `127.0.0.1:20150`（若配置了 Proxy Protocol 会先写入头），最后调用 `libio.Join(localConn, remote)` 开两个 goroutine 各借一块 32 KiB 缓冲全双工拷贝字节；与此同时，`frps` 侧也在 [`joinUserConnection`](../../server/proxy/proxy.go#L351-L373) 里执行同样的 `libio.Join(local, userConn)`，整条端到端隧道正式贯通！

**想一想**：如果 `libio.Join` 的其中一侧先收到 `EOF`（例如本地 HTTP 服务写完响应主动关闭），另一侧的拷贝 goroutine 会怎么退出？

## 4. 深入一步：从静态阅读到 Delve 实操

建议立刻进入 [Lab08 Delve 断点调试](../labs/lab08-debug-source/)，在 `BaseProxy.handleUserTCPConnection` 和 `Control.handleReqWorkConn` 同时打断点，亲眼观察 `curl` 卡住、调用栈停在 `server/proxy/proxy.go:307`、变量 `pxy.name == "web-http"`，以及单步恢复后 HTTP 响应返回的全过程。

## 5. 常见坑 & 排错

- **为什么在 `frps` 日志里看到 `get a user connection`，但 `curl` 10 秒后才断开？**：通常是工作连接池为空且 `frpc` 没能及时回连（检查 `frps` `userConnTimeout` 默认 10 秒，以及 `frpc` 日志里是否有 `start new connection to server error`）。
- **为什么开了 `useCompression = true` 但限速值和抓包看到的带宽对不上？**：正如第 11 站所示，`bandwidthLimitMode = "client"` 限的是底层压缩后的线上字节，`"server"` 限的是顶层明文载荷。
- **为什么 `client/control.go` 里找不到 `TCPProxy`？**：因为 `tcp`、`http`、`https`、`stcp`、`tcpmux` 在客户端都共用 [`GeneralTCPProxy`](../../client/proxy/general_tcp.go#L23-L47)，它的核心行为全部继承自 `BaseProxy`。

## 6. 读完之后你应该能回答的 5 个问题

1. **这条承载 `curl` 流量的工作连接（work conn）究竟是谁发起的？为什么要反过来设计？**
   <details><summary>答案</summary>是由 <code>frpc</code>（内网侧）主动向 <code>frps</code> 发起的（见第 6 站 <code>handleReqWorkConn</code>）。因为 <code>frpc</code> 藏在 NAT / 防火墙之后，公网 <code>frps</code> 无法主动拨通它；让内网提前主动建好连接放进池子，用户连接一到直接复用即可。</details>

2. **如果 `transport.poolCount = 0` 会怎样？实际默认值是多少？**
   <details><summary>答案</summary>默认值为 <code>1</code>（见 [pkg/config/v1/client.go#L155](../../pkg/config/v1/client.go#L155)，<code>0</code> 会被 <code>util.EmptyOr</code> 补全为 <code>1</code>）。即便设为无预建连接，每次用户连接进来也会走第 5 站的 <code>default</code> 分支现场发 <code>ReqWorkConn</code>，多出一次 RTT（tcpMux 下是开 stream 的往返，非复用下还要加 TCP/TLS 握手）。</details>

3. **`StartWorkConn` 为什么一定要走"工作连接本身"，而不是复用控制连接？**
   <details><summary>答案</summary>因为从池里取出的工作连接还没有和任何代理绑定，如果把 <code>StartWorkConn</code> 走控制连接发送，无法保证它和工作连接上后续业务字节的严格先后顺序；直接在工作连接上发完 <code>StartWorkConn</code> 再紧跟数据字节，客户端只需在同一个读循环里先 <code>ReadMsgInto(&amp;startMsg)</code> 再 <code>libio.Join</code>，天然无竞态。</details>

4. **双端都开启 `useEncryption` 和 `useCompression` 时，数据从用户到内网服务的变换顺序是什么？**
   <details><summary>答案</summary>因为 <code>wrapWorkConn</code> 的外层是压缩、内层是加密（包住底层 TCP/yamux 流），所以：<strong>frps 写入方向</strong> = <code>用户明文 → 压缩 → 加密 → 线上</code>；<strong>frpc 读取方向</strong> = <code>线上 → 解密 → 解压 → 本地服务明文</code>。先压缩再加密才能真正减小体积（密文是高熵随机字节，几乎不可压缩）。</details>

5. **当 `curl` 连接 `20110` 后本地 `127.0.0.1:20150` 根本没启动，连接会在哪一站、哪一行断掉？**
   <details><summary>答案</summary>会一直走到第 12 站 [client/proxy/proxy.go#L264-L271](../../client/proxy/proxy.go#L264-L271)：<code>libnet.Dial</code> 失败，<code>frpc</code> 打印 <code>connect to local service [127.0.0.1:20150] error: ...</code> 并 <code>defer remote.Close()</code> 关闭工作连接；<code>frps</code> 侧的 <code>libio.Join</code> 读到 EOF 后也随之关闭用户连接。</details>

---

**下一章**：[第 12 章 配置系统](12-config-system.md)
