# 第 8 章 P2P 与 xtcp

> **学习目标**：理解四种经典 NAT 类型与 frp 的 `EasyNAT`/`HardNAT` 分类、STUN 探测原理、`xtcp` 完整打洞时序图、打洞失败场景与 `fallbackTo` 回退策略，以及 `stcp` 与 `xtcp` 的选型对比
> **预计用时**：1 小时
> **前置**：[第 7 章 通信协议](07-protocol.md)

## 1. 为什么需要它（问题驱动）

在前面的代理类型（`tcp`、`http`、`stcp`）里，**所有业务流量都要经过 `frps` 中转**。如果 `frps` 只是你自己买的一台 1C1G、带宽只有 5 Mbps 的小 VPS，而你想在家里和办公室两台百兆宽带机器之间同步几十 GB 的文件或者看远程桌面，中转就会立刻成为瓶颈——不仅慢，还要白白烧掉 VPS 的流量包。

**P2P（点对点直连）** 的思路是：让 `frps` 只当“媒人”（信令服务器），帮两边互相交换各自的公网地址和端口特征；一旦两边通过 **UDP 打洞（NAT Hole Punching）** 直接建立起通路，后续数据就走 `visitor ↔ frpc` 直连，不再经过 `frps`。在 frp 里，这就是 **`xtcp`**。

## 2. 概念讲解

### 2.1 四种经典 NAT 类型 vs frp 的分类

传统 RFC 3489 将 NAT 分为四类（按外部 IP:Port 映射是否随目标变化、允许哪些外部主机入站）：

| NAT 类型 | 同一内网端口发往不同公网目标时，映射的公网 IP:Port | 允许哪些外部地址发包进来 | 打洞难度 |
|---|---|---|---|
| **完全锥形（Full Cone）** | 相同 | 任意外部 IP:Port | 最容易 |
| **地址受限锥形（Restricted Cone）** | 相同 | 只有之前发过包的目标 IP | 容易 |
| **端口受限锥形（Port Restricted Cone）** | 相同 | 只有之前发过包的目标 IP:Port | 较容易（双方同时发包即可） |
| **对称型（Symmetric NAT）** | **不同**（通常每次换目标就分配新端口） | 仅之前发过包的目标 IP:Port | 很难（需预测端口变化） |

在代码实现里，frp 并没有强行区分前三种锥形 NAT，而是从**端口/IP 映射行为**出发，在 [`pkg/nathole/classify.go#L24-L104`](../../pkg/nathole/classify.go#L24-L104) 中把 NAT 简化为两大类、四种行为：

- **`EasyNAT`**（对应锥形 NAT 或公网）：`BehaviorNoChange` —— 对不同 STUN 目标地址探测到的公网 IP 和端口都相同。
- **`HardNAT`**（对应对称型 NAT）：
  - `BehaviorIPChanged`：IP 变了、端口没变；
  - `BehaviorPortChanged`：IP 没变、端口变了。如果 `PortsDifference` 在 `1~5` 之间，还会标记 `RegularPortsChange = true`（端口递增/变化有规律，适合做**端口范围猜测**！）；
  - `BehaviorBothChanged`：IP 和端口都变了。
- 此外，如果本地网卡 IP 直接出现在 STUN 返回的外网地址列表中，会标记 `PublicNetwork = true`（直连公网，打洞时固定作 `receiver`）。

### 2.2 STUN 探测与 `natHoleStunServer`

打洞前，双方都必须先问一个位于公网的 **STUN 服务器**：“从你那儿看，我刚发来的 UDP 包的源 IP 和端口是多少？”

- `frpc` 配置项 `natHoleStunServer` 的**默认值**是 `"stun.easyvoip.com:3478"`（[`pkg/config/v1/client.go#L90`](../../pkg/config/v1/client.go#L90)）。
- [`nathole.Discover`](../../pkg/nathole/discovery.go#L29) 的做法是：在同一个本地 UDP socket 上向 STUN 服务器发 Binding 请求拿到 `MappedAddr` 和 `OtherAddr`，紧接着向 `OtherAddr`（STUN 服务器的另一个 IP/端口）再发一次请求。拿到至少 2 个外部地址后，就能对比判断是 `EasyNAT` 还是 `HardNAT`（以及端口差值）。
- **快速自测命令**：frpc 内置了 [`nathole discover`](../../cmd/frpc/sub/nathole.go#L46) 子命令，不需要启动 `frps` 就能直接探测当前机器的 NAT 类型：

  ```bash
  ./bin/frpc nathole discover
  # 或指定自己的 STUN 服务器和本地地址
  ./bin/frpc nathole discover --nat_hole_stun_server stun.easyvoip.com:3478 -l 0.0.0.0:0
  ```

  输出包含 `Your NAT type is`、`Behavior is`、`External address is`、`Local address is`、`Public Network`。

> 提醒：某些公共 STUN 服务器不支持双地址响应（`OtherAddr` 为空），会导致 `can not get enough addresses, need 2`，换一个支持 RFC 5780/3489 双 IP 探测的 STUN 服务器（或自建 coturn）即可。

### 2.3 `xtcp` 完整打洞时序图

注意一个很巧妙的源码细节：`frps` **不是**直接在控制连接上通知提供方 `frpc` 的，而是从工作连接池里取出一条工作连接，发送 `NatHoleSid` 给提供方（[`server/proxy/xtcp.go#L77-L87`](../../server/proxy/xtcp.go#L77-L87)）！完整时序如下：

```mermaid
sequenceDiagram
  participant V as Visitor (frpc)
  participant S as frps (NatHoleController)
  participant STUN as STUN Server
  participant C as Provider (frpc)

  Note over V,S: 0. PreCheck 预检（确认代理存在且允许该用户）
  V->>S: NatHoleVisitor(PreCheck=true, proxy_name)
  S-->>V: NatHoleResp(error="" 或拒绝原因)

  Note over V,STUN: 1. Prepare：STUN 探测并保留 UDP socket
  V->>STUN: UDP Binding (主地址 & OtherAddr)
  STUN-->>V: MappedAddrs + 收集 AssistedAddrs(内网IP)

  Note over V,C: 2. ExchangeInfo：通过 frps 交换候选地址
  V->>S: NatHoleVisitor(sid="", sign_key, mapped_addrs, assisted_addrs)
  Note over S: 校验 sk 签名与 allowUsers，生成 sid
  S->>C: 在工作连接上发送 NatHoleSid(sid)
  C->>STUN: Prepare (UDP Binding)
  STUN-->>C: MappedAddrs + AssistedAddrs
  C->>S: NatHoleClient(sid, mapped_addrs, assisted_addrs)

  Note over S: analysis()：分类双方 NAT，选定 Mode 0~4 与 DetectBehavior
  par 下发探测策略（sender 侧延迟 1s 发送）
    S-->>C: NatHoleResp(sid, candidate_addrs, DetectBehavior)
  and
    S-->>V: NatHoleResp(sid, candidate_addrs, DetectBehavior)
  end

  Note over V,C: 3. MakeHole：双方复用原 UDP socket 双向打洞
  C->>V: UDP 加密 NatHoleSid(Response=false, 可设低 TTL)
  V->>C: UDP 加密 NatHoleSid(Response=false)
  Note over C,V: receiver 收到后回复 NatHoleSid(Response=true)
  C->>S: NatHoleReport(sid, success=true/false)

  Note over V,C: 4. 复用打通的 UDP socket 建立多路复用隧道
  V<<->>C: QUIC (默认，TLS1.3+ALPN "frp") 或 KCP+yamux
```

### 2.4 五种打洞策略（Mode 0~4）

[`pkg/nathole/analysis.go`](../../pkg/nathole/analysis.go#L27-L121) 与 [`pkg/nathole/nathole.go#L38-L60`](../../pkg/nathole/nathole.go#L38-L60) 内置了 5 种探测模式，`Analyzer` 会按成功上报（`NatHoleReport`）给每种 `(mode, index)` 加分（成功 `+2`，上限 `10`），下次遇到相同 NAT 组合直接优先复用历史最优方案：

| 模式 | 适用 NAT 组合 | 核心思路 |
|---|---|---|
| **Mode 0** | 双方都是 `EasyNAT`（或一方公网） | `receiver` 先发低 TTL（7 或 4）的探测包在自家 NAT 上“开孔”而不惊动对端防火墙，`sender` 随后正常发探测包穿过洞口 |
| **Mode 1** | 一方 `HardNAT`（端口规律变化）+ 一方 `EasyNAT` | `HardNAT` 作 `sender`，`EasyNAT` 作 `receiver` 向猜测的连续端口区间（最多 10 个）发低 TTL 探测包 |
| **Mode 2** | 一方 `HardNAT`（端口无规律）+ 一方 `EasyNAT` | 生日攻击思路：`HardNAT` 开 `256` 个随机 UDP 端口并发低 TTL 包；`EasyNAT` 向 `1000` 个随机端口发包碰运气 |
| **Mode 3** | 双方都是 `HardNAT`（均规律变化） | 双方都向对方预测的端口区间（`PortsRangeNumber = 10`）发探测包 |
| **Mode 4** | 双方都是 `HardNAT`（仅一方规律变化） | `receiver` 监听 `256` 个端口并向对方预测区间发包；`sender` 向对方 `1000` 个随机端口发包 |

> 为什么探测包有时要设**低 TTL（如 4 或 7）**？为了让数据包**足够走出自己这侧的 NAT 设备并留下会话表项**，但又在到达对端路由器之前过期丢弃，避免触发对端 NAT 的 ICMP Port Unreachable 或污染对端状态。

### 2.5 打洞成功后的隧道与 `fallbackTo` 回退

- **直连隧道协议**：打洞成功后，双方复用获胜的 UDP socket 建立多路复用隧道（`visitor` 配置中的 `protocol` 字段）：
  - **`quic`**（默认，[`pkg/config/v1/visitor.go#L160`](../../pkg/config/v1/visitor.go#L160)）：在 [`listenByQUIC`](../../client/proxy/xtcp.go#L204) 中用随机自签名证书启动 QUIC（ALPN `"frp"`），并校验对端地址必须是打洞成功的 `raddr`（[`client/proxy/xtcp.go#L236`](../../client/proxy/xtcp.go#L236)）。
  - **`kcp`**：在 [`listenByKCP`](../../client/proxy/xtcp.go#L169) 中套上 KCP + yamux（保活间隔 10s）。
- **数据加密**：UDP 打洞探测包 `NatHoleSid` 使用 `secretKey` 经 `AES-128-CFB` 加密（[`EncodeMessage`](../../pkg/nathole/utils.go#L27)）；直连后的业务流若开启 `useEncryption = true`，两端同样使用 `secretKey`。
- **回退机制 `fallbackTo`**：既然打洞不能保证 100% 成功，你可以在 `xtcp` visitor 上配置一个同名的 `stcp` visitor 作为兜底（[`pkg/config/v1/visitor.go#L150-L163`](../../pkg/config/v1/visitor.go#L150-L163)）：
  ```toml
  [[visitors]]
  name = "p2p_tcp_visitor"
  type = "xtcp"
  serverName = "p2p_tcp"
  secretKey = "abcdefg"
  bindPort = 9001
  fallbackTo = "stcp_visitor"     # 打洞失败时自动转交给这个 stcp visitor
  fallbackTimeoutMs = 1000        # 默认 1000ms
  ```
  源码见 [`XTCPVisitor.handleConn`](../../client/visitor/xtcp.go#L183-L206)：如果 `openTunnel` 在 `fallbackTimeoutMs` 内没有拿到 P2P 连接，就调用 `sv.helper.TransferConn(sv.cfg.FallbackTo, userConn)` 无缝切换回 `frps` 中转。

### 2.6 `stcp` vs `xtcp` 对比

| 对比项 | `stcp` | `xtcp` |
|---|---|---|
| 数据路径 | `visitor → frps → frpc`（全中转） | `visitor ↔ frpc`（UDP P2P 直连，仅信令走 `frps`） |
| 带宽/延迟上限 | 受限于 `frps` 带宽与中转 RTT | 取决于双方宽带直连质量 |
| 网络兼容性 | 极高（只要两边能连上 `frps` 就通） | 受 NAT 类型、运营商 UDP 限制影响 |
| 底层数据协议 | 复用与 `frps` 的连接（TCP/KCP/QUIC/WS/WSS） | 直连 UDP 上的 **QUIC（默认）** 或 **KCP + yamux** |
| 适用场景 | 远程 SSH、管理后台、低流量或严格网络环境 | 大文件传输、远程桌面、高带宽/低延迟需求 |
| 推荐组合 | 单独使用，或作为 `xtcp` 的 `fallbackTo` | **生产环境强烈建议配合 `stcp` 做 `fallbackTo`** |

## 3. 源码走读（核心代码对照）

> 本章配套的动手环境在阶段一的 [Lab04 私密访问 stcp/xtcp](../labs/lab04-stcp-xtcp/)（容器 NAT 环境下可验证打洞日志与回退）。这里给出核心源码阅读路径：

1. **服务端协调器**：[`pkg/nathole/controller.go#L168-L271`](../../pkg/nathole/controller.go#L168-L271)（`HandleVisitor`）→ [`HandleClient`](../../pkg/nathole/controller.go#L273) → [`analysis`](../../pkg/nathole/controller.go#L318) → [`HandleReport`](../../pkg/nathole/controller.go#L289)。
2. **服务端如何唤醒提供方**：[`server/proxy/xtcp.go#L60-L98`](../../server/proxy/xtcp.go#L60-L98) —— `sidCh` 收到 `sid` 后从池里取工作连接写 `NatHoleSid` 并立即关闭该工作连接。
3. **提供方打洞与建隧道**：[`client/proxy/xtcp.go#L80-L154`](../../client/proxy/xtcp.go#L80-L154)（`InWorkConn`），完成后按协议进入 `listenByQUIC` / `listenByKCP`。
4. **访客侧打洞与回退**：[`client/visitor/xtcp.go#L162-L222`](../../client/visitor/xtcp.go#L162-L222)（`handleConn`）与 [`makeNatHole`](../../client/visitor/xtcp.go#L292-L358)。
5. **UDP 探测实现**：[`pkg/nathole/nathole.go#L198-L467`](../../pkg/nathole/nathole.go#L198-L467)（`MakeHole` / `waitDetectMessage` / `sendSidMessage` / `withConnTTL`）。

## 4. 深入一步（可选）

### 4.1 为什么 `xtcp` 还需要 `assistedAddrs`（辅助地址）？

在 [`nathole.Prepare`](../../pkg/nathole/nathole.go#L145-L151) 中，除了 STUN 返回的公网映射地址，双方默认还会把本机局域网 IP + 同一个 UDP 端口放进 `assistedAddrs`。如果 `visitor` 和 `frpc` 恰好在同一个局域网（或同一个多层 NAT 的大内网），`sender` 会同时向 `assistedAddrs` 和 `candidateAddrs` 发包，直接走内网完成连接而不用绕道公网回环。如果遇到多网卡干扰或不想暴露内网 IP，可以在 `[proxies.natTraversal]` / `[visitors.natTraversal]` 中设置 `disableAssistedAddrs = true`。

### 4.2 `keepTunnelOpen` 与重试限流

默认情况下 `xtcp` 是“有用户连接才触发打洞”。如果想让隧道保持常连、减少首个用户连接的等待时间，可在 visitor 中设置 `keepTunnelOpen = true`。[`XTCPVisitor.Run`](../../client/visitor/xtcp.go#L76-L79) 会用令牌桶限制每小时打洞次数（`maxRetriesAnHour` 默认 `8`，`minRetryInterval` 默认 `90` 秒），并且两次打洞尝试之间至少间隔 `10` 秒（[`client/visitor/xtcp.go#L119`](../../client/visitor/xtcp.go#L119)）。

## 5. 常见坑 & 排错

以下情况几乎**必然导致打洞失败**：

1. **双侧 `HardNAT` 且端口分配完全随机**：超出 Mode 3/4 假设的预测窗口，无法命中对方端口。
2. **运营商/云防火墙封锁或严控 UDP（或激进 QoS 丢包）**：`xtcp` 的探测和 QUIC/KCP 全走 UDP，不通就直接超时。
3. **STUN 服务器不可达或不支持双地址探测**：报 `wait response from stun server timeout` 或 `not enough addresses`。国内环境可以自建 coturn 或换用可用 STUN 服务器，通过 `natHoleStunServer` 配置。
4. **Docker bridge NAT / 云主机多级 NAT  hairpin 限制**：容器默认 bridge 的 NAT 映射往往对低 TTL 或随机端口探测不友好；另外 `disableAssistedAddrs = false` 时若两边误把容器网桥 IP 当直连目标也可能失败。
5. **忘记配置 `allowUsers`**：和 `stcp` 一样，如果 `xtcp` proxy 未填 `allowUsers`，默认只允许同一个 `user`（[`server/proxy/xtcp.go#L53-L58`](../../server/proxy/xtcp.go#L53-L58)）访问；跨用户访问需要显式配置 `allowUsers = ["*"]` 或目标用户名。

## 6. 自测题

1. **STUN 服务器在 `xtcp` 里承担数据转发吗？`frps` 呢？**
   <details><summary>答案</summary>
   都不承担。STUN 服务器只负责在 `Prepare` 阶段告诉双方各自的公网 IP:Port；`frps` 只负责信令协调（`NatHoleVisitor`/`NatHoleClient`/`NatHoleResp`/`NatHoleSid`/`NatHoleReport`）。打洞成功后业务流量直接在 `visitor` 与 `frpc` 之间通过 UDP（QUIC/KCP）传输。
   </details>

2. **`frps` 是通过控制连接还是工作连接把 `sid` 发给提供方 `frpc` 的？**
   <details><summary>答案</summary>
   **工作连接**。[`server/proxy/xtcp.go#L77-L86`](../../server/proxy/xtcp.go#L77-L86) 从 `GetWorkConnFromPool` 取出一条工作连接，写入 `NatHoleSid{Sid: sid}` 后立即关闭它；提供方在 [`client/proxy/xtcp.go#L80-L83`](../../client/proxy/xtcp.go#L80-L83) 读取后再通过**控制连接**向 `frps` 发送 `NatHoleClient`。
   </details>

3. **为什么 `EasyNAT` + `HardNAT`（端口规律变化）在 Mode 1 里，要把 `EasyNAT` 固定设为 `receiver` 而不是 `sender`？**
   <details><summary>答案</summary>
   因为 `EasyNAT` 的公网映射端口固定不变，`HardNAT` 只需往这个已知地址发 1 个包就能命中；而 `HardNAT` 的端口会随目标变化，因此需要由 `EasyNAT`（`receiver`）向 `HardNAT` 预测的端口区间发低 TTL 探测包“放行入站规则”，再等 `HardNAT`（`sender`）把真正的探测包发回来。
   </details>

4. **为什么 `NatHoleReport` 只有提供方 `frpc` 上报？如果打洞失败，`xtcp` 默认会等待多久回退到 `fallbackTo`？**
   <details><summary>答案</summary>
   在当前代码中只有 [`client/proxy/xtcp.go#L133-L145`](../../client/proxy/xtcp.go#L133-L145) 发送 `NatHoleReport`，`frps` 据此更新 `Analyzer` 得分。当配置了 `fallbackTo` 时，`fallbackTimeoutMs` 默认为 **`1000` 毫秒**（[`pkg/config/v1/visitor.go#L163`](../../pkg/config/v1/visitor.go#L163)），超时后立即将用户连接转移给指定的 `stcp` visitor。
   </details>

---

下一章：[第 9 章 仓库导览与构建](../stage3-source/09-repo-tour-and-build.md)
