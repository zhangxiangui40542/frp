# 第 7 章 通信协议

> **学习目标**：掌握 frp 全部 18+1 种消息类型对照表、wire v1 与 v2 的帧格式和协商机制、`privilege_key` 认证生成方式、`useEncryption`/`useCompression` 的包装顺序，以及 TLS 首字节 `0x17` 机制
> **预计用时**：1.5 小时（含 Lab07 实验）
> **前置**：[第 6 章 架构与连接模型](06-architecture.md)

## 1. 为什么需要它（问题驱动）

在上一章里，我们画出了 `Login`、`NewProxy`、`ReqWorkConn`、`StartWorkConn` 这些消息的交互顺序。但是当你真正去抓包、写服务端/客户端调试器，或者排查“为什么两个不同版本的 frpc 和 frps 连不上”时，必须回答下面这些问题：

1. TCP 是无边界的字节流，frp 怎么知道一条消息从哪开始、到哪结束？（**帧格式**）
2. frp 在 `v0.73.0` 里同时支持 `wireProtocol = "v1"` 和 `"v2"`，两者有什么区别，服务端怎么自动识别？（**协议演进与兼容**）
3. 明文关闭 TLS 后，为什么 `Login` 能看见 JSON，后面的 `NewProxy` 却成了乱码？（**控制信道加密**）
4. 开启 `useEncryption = true` 和 `useCompression = true` 后，是先压缩再加密，还是先加密再压缩？（**包装层顺序**）

## 2. 概念讲解

### 2.1 消息类型完整对照表

frp 的消息定义在 [`pkg/msg/msg.go`](../../pkg/msg/msg.go#L22-L41)（v1 单字节类型字符）和 [`pkg/msg/wire_v2.go`](../../pkg/msg/wire_v2.go#L27-L47)（v2 `uint16` 消息编号）中，全部消息如下：

| 消息名 | v1 字节 | v2 编号 | 典型方向 | 所在通道 | 用途 |
|---|---|---|---|---|---|
| `Login` | `'o'` (`0x6f`) | `1` | `frpc` → `frps` | 控制连接（首帧） | 客户端登录，携带版本、系统信息、`user`/`client_id`、`pool_count`、`privilege_key`、`timestamp`、`run_id` |
| `LoginResp` | `'1'` (`0x31`) | `2` | `frps` → `frpc` | 控制连接 | 登录响应，分配或确认 `run_id`，失败时带 `error` |
| `NewProxy` | `'p'` (`0x70`) | `3` | `frpc` → `frps` | 控制连接 | 注册一个代理（名称、类型、端口、域名、加解密/压缩、限速等） |
| `NewProxyResp` | `'2'` (`0x32`) | `4` | `frps` → `frpc` | 控制连接 | 代理注册结果，返回 `remote_addr` 或 `error` |
| `CloseProxy` | `'c'` (`0x63`) | `5` | `frpc` → `frps` | 控制连接 | 通知服务端关闭某个代理（如热重载删除代理时） |
| `NewWorkConn` | `'w'` (`0x77`) | `6` | `frpc` → `frps` | 工作连接（首帧） | 声明这是一条归属于 `run_id` 的新工作连接（可带鉴权字段） |
| `ReqWorkConn` | `'r'` (`0x72`) | `7` | `frps` → `frpc` | 控制连接 | 服务端请求客户端新建一条工作连接（预建池或补池） |
| `StartWorkConn` | `'s'` (`0x73`) | `8` | `frps` → `frpc` | 工作连接 | 通知客户端该工作连接已分配给哪个代理，并附带来源/目标地址端口 |
| `NewVisitorConn` | `'v'` (`0x76`) | `9` | visitor → `frps` | 访客连接（首帧） | `stcp`/`sudp` 访客发起连接，携带 `proxy_name`、`sign_key`、`use_encryption`/`use_compression` |
| `NewVisitorConnResp` | `'3'` (`0x33`) | `10` | `frps` → visitor | 访客连接 | 访客建连校验结果 |
| `Ping` | `'h'` (`0x68`) | `11` | `frpc` → `frps` | 控制连接 | 应用层心跳（开启 `tcpMux` 时默认禁用） |
| `Pong` | `'4'` (`0x34`) | `12` | `frps` → `frpc` | 控制连接 | 应用层心跳响应 |
| `UDPPacket` | `'u'` (`0x75`) | `13` | 双向 | 工作连接/访客连接 | JSON 编码的 UDP 数据包（`c`/`l`/`r`） |
| `NatHoleVisitor` | `'i'` (`0x69`) | `14` | visitor → `frps` | 控制连接 | `xtcp` 访客发起预检或打洞信息交换 |
| `NatHoleClient` | `'n'` (`0x6e`) | `15` | `frpc` → `frps` | 控制连接 | `xtcp` 提供方上报 STUN 探测结果与 `sid` |
| `NatHoleResp` | `'m'` (`0x6d`) | `16` | `frps` → 双方 | 控制连接 | 下发打洞对端候选地址与 `DetectBehavior` 策略 |
| `NatHoleSid` | `'5'` (`0x35`) | `17` | `frps` → `frpc` / 双方 UDP | 工作连接 / P2P UDP | 传递打洞会话 ID（`sid`）；UDP 探测阶段也复用该消息并加密 |
| `NatHoleReport` | `'6'` (`0x36`) | `18` | `frpc` → `frps` | 控制连接 | 上报打洞成功或失败，供 `Analyzer` 调整策略得分 |
| `UDPPacketBinary` | — | `19` | 双向（仅 v2） | 工作连接/访客连接 | v2 专用的二进制 UDP 帧（[`pkg/msg/udp_binary.go`](../../pkg/msg/udp_binary.go)），避免 base64 + JSON 开销；不在 `v2MsgTypeMap` 中 |

> 说明：控制连接上的消息由 [`msg.Dispatcher`](../../pkg/msg/handler.go#L143) 分发（内部有缓冲为 100 的 `sendCh`，并区分同步 handler 与 `AsyncHandler`）。

### 2.2 wire v1 与 wire v2 帧格式对比

#### wire v1 帧格式

v1 编码器来自依赖库 `github.com/fatedier/golib/msg/json`（可用 `go env GOMODCACHE` 在 `github.com/fatedier/golib@v0.8.5/msg/json/pack.go` 查到）：

```text
+---------------+-------------------------------+-------------------------+
| Type (1 byte) | Length (8 bytes, int64 BE)    | JSON Payload (N bytes)  |
+---------------+-------------------------------+-------------------------+
  例: 'o'(0x6f)    00 00 00 00 00 00 00 ae (174)   {"version":"0.73.0",...}
```

`Pack` 的核心逻辑只有 3 行：`WriteByte(typeByte)` → `binary.Write(BigEndian, int64(len(content)))` → `Write(content)`。缺点很明显：每条消息头固定 9 字节、没有魔数和能力协商、控制信道只能用旧式 `AES-128-CFB`、UDP 载荷走 JSON base64。

#### wire v2 帧格式

v2 定义在 [`pkg/proto/wire/wire.go`](../../pkg/proto/wire/wire.go#L29-L46) 和 [`pkg/msg/wire_v2.go`](../../pkg/msg/wire_v2.go#L183-L206)。每条 v2 流（控制流、工作流、访客流）开头先发送 **7 字节魔数**：

```text
MagicV2 = "FRP\x00\x02\r\n"  (hex: 46 52 50 00 02 0d 0a)
```

魔数之后是若干个 **Frame**：

```text
+-------------------+-------------------+-----------------------+----------------------+
| FrameType (2B BE) | Flags (2B BE, =0) | Length (4B BE, ≤64KiB)| Payload (Length B)   |
+-------------------+-------------------+-----------------------+----------------------+
```

- `FrameType = 1`（`ClientHello`）：JSON 能力声明（`bootstrap`、支持的消息编码 `["json"]`、`udpPacketCodecs: ["binary-v1"]`、AEAD 算法优先级及 32 字节 `clientRandom`）。
- `FrameType = 2`（`ServerHello`）：服务端选定的编码与 AEAD 算法及 32 字节 `serverRandom`。
- `FrameType = 16`（`Message`）：`Payload` 结构为 **`MsgTypeID (2B uint16 BE) + 消息体`**（除 `V2TypeUDPPacketBinary = 19` 为二进制载荷外，其余消息体均为 JSON）。

`DefaultMaxFramePayloadSize` 默认为 `64 * 1024`（64 KiB，[`pkg/proto/wire/wire.go#L43`](../../pkg/proto/wire/wire.go#L43)）。

#### 协议选择与向后兼容

- **客户端如何选择**：在 `v0.73.0` 中，`frpc` 配置项 `transport.wireProtocol` **默认值仍为 `"v1"`**（[`pkg/config/v1/client.go#L151`](../../pkg/config/v1/client.go#L151)），需要显式配置 `transport.wireProtocol = "v2"` 才会启用 v2。
  > 注：根据 [`doc/deprecations.md`](../../doc/deprecations.md#L24-L30)，官方已计划在后续版本（如 v0.70+ 迁移期后）将 v2 设为默认并在未来移除 v1，因此在 `v0.73.0` 开发和学习时最好两者都了解。
- **服务端如何兼容识别**：[`server/service.go`](../../server/service.go#L738) 在 `acceptConnection` 时先调用 [`wire.CheckMagic`](../../pkg/proto/wire/wire.go#L199)，使用 `libnet.NewSharedConnSize(conn, 7)` 预读前 7 字节：
  - 若恰好等于 `"FRP\x00\x02\r\n"` → 走 **v2** 解析路径；
  - 否则把这 7 字节无损退回连接流 → 走 **v1** 解析路径！
- **同一控制会话的一致性**：`frps` 会在 [`RegisterWorkConn`](../../server/service.go#L1095) 和 [`prepareVisitorConn`](../../server/service.go#L1135) 中校验工作连接/访客连接的 wire 版本是否与控制连接一致，且拒绝在工作连接上发 `ClientHello`（[`server/service.go#L1088`](../../server/service.go#L1088)）。

### 2.3 控制信道握手与加密

很多人关掉 TLS 抓包后很困惑：“为什么只看见 `Login` 和 `LoginResp` 是明文？”因为控制连接在这两帧之后立刻切进了应用层加密（[`client/control_session.go#L88-L94`](../../client/control_session.go#L88-L94)、[`server/service.go#L605-L612`](../../server/service.go#L605-L612)）：

```mermaid
sequenceDiagram
  participant C as frpc
  participant S as frps
  Note over C,S: wire v1 控制连接
  C->>S: Login (明文)
  S-->>C: LoginResp (明文)
  Note over C,S: 双方套上 AES-128-CFB (PBKDF2-SHA1(token, "frp", 64, 16))
  C->>S: NewProxy / Ping (密文)
  S-->>C: NewProxyResp / ReqWorkConn / Pong (密文)

  Note over C,S: wire v2 控制连接
  C->>S: MagicV2 + ClientHello(clientRandom, algorithms)
  C->>S: Login (明文 Frame)
  S-->>C: ServerHello(serverRandom, selectedAlg, udpPacketCodec)
  S-->>C: LoginResp (明文 Frame)
  Note over C,S: 双方按 transcript hash + HKDF-SHA256 派生双向 32B AEAD 密钥
  C->>S: NewProxy / Ping (AEAD 加密帧)
  S-->>C: NewProxyResp / ReqWorkConn / Pong (AEAD 加密帧)
```

在 v2 的 [`PreferredAEADAlgorithms`](../../pkg/proto/wire/crypto.go#L166) 中：若 CPU 支持硬件 AES-GCM（如带 AES-NI 的 amd64 或支持 AES/PMULL 的 arm64），优先选 `aes-256-gcm`；否则优先选 `xchacha20-poly1305`。双向密钥通过 [`HKDF-SHA256`](../../pkg/util/net/conn.go#L568) 以 `token` 为 IKM、`HashCryptoTranscript(ClientHello, ServerHello)`（[`pkg/proto/wire/crypto.go#L148`](../../pkg/proto/wire/crypto.go#L148)）为 salt、带方向标签的 `info` 各自派生独立的 32 字节密钥。

### 2.4 `auth` 与 `privilege_key` 生成方式

以默认的 `auth.method = "token"` 为例（[`pkg/auth/token.go#L46-L76`](../../pkg/auth/token.go#L46-L76)）：

- 发送 `Login` 时，`frpc` 取当前 Unix 秒级时间戳 `timestamp`，调用 [`util.GetAuthKey`](../../pkg/util/util/util.go#L50)：

  ```go
  func GetAuthKey(token string, timestamp int64) (key string) {
      md5Ctx := md5.New()
      md5Ctx.Write([]byte(token))
      md5Ctx.Write([]byte(strconv.FormatInt(timestamp, 10)))
      return hex.EncodeToString(md5Ctx.Sum(nil))
  }
  ```

  即 `privilege_key = hex(MD5(token + strconv.FormatInt(timestamp, 10)))`。
- `frps` 收到后使用同样的公式重新计算，并用恒定时间比较 [`util.ConstantTimeEqString`](../../pkg/util/util/util.go#L134)（防计时侧信道）校验。
- 若配置了 `auth.additionalScopes = ["HeartBeats", "NewWorkConns"]`，则 `Ping`（[`SetPing`](../../pkg/auth/token.go#L51)）和 `NewWorkConn`（[`SetNewWorkConn`](../../pkg/auth/token.go#L61)）也会带上 `timestamp` 和 `privilege_key`。

> **安全提醒**：`MD5(token + timestamp)` 本身是**为了不直接把明文 token 放进报文**，但它不防窃听后的重放，也不提供前向保密；并且 frps 对 `Login` 并没有强校验时间戳误差范围（真正防窃听、防篡改靠的是默认开启的 TLS）。如果选 `auth.method = "oidc"`，则 `privilege_key` 字段直接承载 OIDC JWT token。

### 2.5 `useEncryption` / `useCompression` 的包装层顺序与算法

在工作连接上，代理级 `transport.useEncryption` 和 `transport.useCompression` 的包装顺序在两端**完全对称**（[`client/proxy/proxy.go#L165-L179`](../../client/proxy/proxy.go#L165-L179)、[`server/proxy/proxy.go#L266-L280`](../../server/proxy/proxy.go#L266-L280)）：

```mermaid
flowchart LR
  App["业务数据<br/>(未压缩明文)"] -->|"Write: 先压缩"| Comp["WithCompressionConn<br/>(Snappy framing)"]
  Comp -->|"再加密"| Enc["WithEncryptionBlockConn<br/>(AES-128-CFB)"]
  Enc --> Net["底层连接 / yamux stream<br/>(+ 可选外层 TLS)"]
```

- **算法细节**：
  - **压缩**：`github.com/fatedier/golib/io` 中的 Snappy framing 流式压缩（通过 `sync.Pool` 复用编解码器，[`WithCompressionConn`](../../pkg/util/net/stream.go#L86)）。
  - **加密**：`AES-128-CFB`（[`WithEncryptionBlockConn`](../../pkg/util/net/stream.go#L53)），首包写入 16 字节随机 IV；密钥由 `PBKDF2-SHA1(key, salt="frp", iter=64, keyLen=16)` 派生（`crypto.DefaultSalt = "frp"` 设于 [`client/service.go#L50`](../../client/service.go#L50) 与 [`server/service.go#L80`](../../server/service.go#L80)）。
  - **密钥来源差异**：普通代理（tcp/udp/http/https/tcpmux）使用 `auth.token`；`stcp`/`sudp` 的访客段使用 `secretKey`，服务端转发给 `frpc` 段使用 `auth.token`；`xtcp` 点对点直连两端都使用 `secretKey`。
- **为什么必须“先压缩、再加密”？** 因为加密后的密文在统计学上接近随机噪声，几乎没有任何冗余，再压缩不仅省不了带宽，反而会变大并白耗 CPU。
- **小彩蛋（限速层位置不同）**：`frpc` 把 `limit.NewConn` 放在**最底层**（限制线缆字节数，加密压缩之后），而 `frps` 把 `limit.NewConn` 放在**最顶层**（限制业务明文字节数，加密压缩之前）。

### 2.6 TLS 首字节 `0x17` 自定义头与服务端检测

标准 TLS 握手记录（ClientHello）的第一个字节固定是 `0x16`（Handshake）。frp 定义了一个自定义首字节 [`FRPTLSHeadByte = 0x17`](../../pkg/util/net/tls.go#L27)：

- **历史动机**：早期如果把 `frps` 的 `bindPort` 和 `vhostHTTPSPort` 配成同一个端口，外部访客发来的 HTTPS 请求和 `frpc` 发来的 TLS 连接首字节**都是 `0x16`**，`muxer` 无法区分！因此 frp 让 `frpc` 先多发一个 `0x17` 字节作为“暗号”。
- **现在的默认值**：自 v0.50.0 起，`transport.tls.enable` 默认 `true`，而 `transport.tls.disableCustomTLSFirstByte` 默认也改成了 **`true`**（[`pkg/config/v1/client.go#L184-L187`](../../pkg/config/v1/client.go#L184-L187)），即默认发标准 TLS（首字节 `0x16`），以更好地兼容外部反向代理和防火墙。只有显式设 `disableCustomTLSFirstByte = false` 时，[`DialHookCustomTLSHeadByte`](../../pkg/util/net/dial.go#L12) 才会在 TLS 握手前写入 `0x17`。
- **服务端检测逻辑**（[`server/service.go#L386-L389`](../../server/service.go#L386-L389)、[`CheckAndEnableTLSServerConnWithTimeout`](../../pkg/util/net/tls.go#L31)）：
  - `muxer` 将首字节为 `0x17` 或 `0x16` 的连接分流给 `tlsListener`（当 `vhostHTTPSPort == bindPort` 时，`0x16` 会优先被 HTTPS vhost 接管）。
  - 读 1 字节：
    - `0x17`：丢弃该自定义字节，`custom = true`，进行 `tls.Server` 握手；
    - `0x16`：通过 `NewSharedConnSize` 把字节退回流，`custom = false`，进行 `tls.Server` 握手；
    - 其他字节：若 `transport.tls.force = true`（或配置了 `trustedCaFile`）则报错 `"non-TLS connection received on a TlsOnly server"` 并断开；否则按明文放行。
- **自签名证书**：若 `frps` 未配置 `certFile`/`keyFile`，[`NewServerTLSConfig`](../../pkg/transport/tls.go#L108) 会在内存中自动生成 10 年期的随机自签名 ECDSA P-256 证书；客户端未配置 `trustedCaFile` 且 `useSystemCa = false` 时，[`NewClientTLSConfigWithSystemCA`](../../pkg/transport/tls.go#L147) 会设置 `InsecureSkipVerify = true`（仅加密防窃听，不防中间人；生产环境建议配置自建 CA 或系统 CA）。

## 3. 动手实验：[Lab07 协议追踪](../labs/lab07-protocol-trace/)

现在去运行 [Lab07 协议追踪](../labs/lab07-protocol-trace/)！不用 root、不用 tcpdump，利用 `socat -v -x` 流量镜像 + `decode/main.go` 解码器 + `log.level = "trace"`：

```bash
cd tutorial/labs/lab07-protocol-trace
./run.sh
```

你将亲眼验证三件事：
1. **Round 1（wire v1 + `tcpMux = true` + `poolCount = 3`）**：`frps:20700` 上只有 **1** 条 TCP 连接；`Stream 1` 上 `Login`/`LoginResp` 为明文，随后立刻切为 `AES-128-CFB` 密文；`Stream 3/5/7` 是预建的 3 条工作连接，`curl` 消费其中一条并打印 `StartWorkConn` 后，自动补出 `Stream 9`。
2. **Round 2（wire v1 + `tcpMux = false` + `poolCount = 3`）**：`frps:20700` 上的 TCP 连接数变成 **4**（1 条控制连接 + 3 条预建工作连接）。
3. **Round 3（wire v2 + `tcpMux = true`）**：看到 `FRP\x00\x02\r\n` 魔数、`ClientHello(1)` / `ServerHello(2)` 能力协商、`Msg=Login(1)` 以及随后切入的 AEAD 密文流。

实验结束后别忘执行 `./cleanup.sh`。

## 4. 深入一步（可选）

### 4.1 在 wire v2 中，AEAD 帧长是如何验证的？

如果你打开 Lab07 Round 3 的 `.run/decoded-v2.txt`，在 `Stream 1` 的 `Login` 之后会看到类似这样的一行：

```text
[C->S] 后续 101 字节可能是加密的控制信道(AEAD)或应用数据，hex=ceb89c1bac34e9589f268e8600000055 ...
```

对照 `golib/crypto/aead_stream.go` 的格式：`12 字节 stream nonce || uint32 密文长度 || 密文+16B tag`。算一下：`0x00000055 = 85`，`12 + 4 + 85 = 101` 字节，分毫不差！

### 4.2 `V2TypeUDPPacketBinary` 为什么不在 `v2MsgTypeMap` 里？

[`pkg/msg/wire_v2.go#L49`](../../pkg/msg/wire_v2.go#L49) 的 `v2MsgTypeMap` 只包含走 JSON 编解码的消息。`V2TypeUDPPacketBinary = 19` 专门由 [`V2BinaryUDPPacketReadWriter`](../../pkg/msg/udp_binary.go#L301) 编解码：IPv4/IPv6 地址、端口、zone 和原始载荷直接按紧凑二进制写入，避免了 JSON 把二进制 UDP 包做 base64 编码带来的约 33% 膨胀和反射开销。

## 5. 常见坑 & 排错

- **把 `bindPort` 和 `vhostHTTPSPort` 设为同一个端口，却保留了 `disableCustomTLSFirstByte = true`**：由于默认不发 `0x17`，`frpc` 的 `0x16` TLS 握手会被 `vhostHTTPSMuxer` 当成普通 HTTPS 访问拦截。必须同时在 `frpc` 上把 `transport.tls.disableCustomTLSFirstByte = false`（或把 `vhostHTTPSPort` 换到独立端口）。
- **开启 TLS 双向/CA 校验后报错**：在 `frps` 上只要设置了 `transport.tls.trustedCaFile`，[`ServerTransportConfig.Complete`](../../pkg/config/v1/server.go#L199-L201) 会**自动**将 `transport.tls.force` 设为 `true`，未开 TLS 或未带客户端证书的 `frpc` 会被直接拒绝。
- **抓包看不到 `NewProxy` 明文**：不是抓包漏了，而是控制连接在 `LoginResp` 后就加密了；想排查 `NewProxy` 内容，直接看 `frps`/`frpc` 日志或 `httpPlugins` 的请求体更直观。
- **新旧版本混用报错**：如果 `frpc` 开启了 `transport.wireProtocol = "v2"`，而连接的 `frps` 是不支持 v2 的老版本，`frps` 会无法识别 `MagicV2` 魔数直接断开。需要先把 `frps` 升级到支持 v2 的版本。

## 6. 自测题

1. **在 `frp v0.73.0` 中，不显式配置 `transport.wireProtocol` 时，默认使用的是 v1 还是 v2？`frps` 需要单独配置开启 v2 吗？**
   <details><summary>答案</summary>
   默认使用 **v1**（[`pkg/config/v1/client.go#L151`](../../pkg/config/v1/client.go#L151)）。`frps` 不需要单独配置开关，它通过 [`wire.CheckMagic`](../../pkg/proto/wire/wire.go#L199) 预读每条连接的前 7 字节自动识别是否匹配 `"FRP\x00\x02\r\n"`。
   </details>

2. **代理同时设置了 `useEncryption = true` 和 `useCompression = true` 时，数据发送方向的处理顺序是什么？为什么？**
   <details><summary>答案</summary>
   **先 Snappy 压缩，再 AES-128-CFB 加密**（写入顺序；代码上外层是 `WithCompressionConn`，内层是 `WithEncryptionBlockConn`）。因为密文近似随机字节流，没有可压缩冗余，先加密后压缩无法减小体积。
   </details>

3. **同样是 `useEncryption = true`，普通 `tcp` 代理和 `xtcp` 代理使用的加密密钥一样吗？**
   <details><summary>答案</summary>
   不一样。普通 `tcp` 代理使用 `auth.token`；`xtcp` 点对点直连双方都使用该代理自己的 `secretKey`（[`client/proxy/xtcp.go#L65-L78`](../../client/proxy/xtcp.go#L65-L78)、[`client/visitor/visitor.go#L88-L94`](../../client/visitor/visitor.go#L88-L94)）。
   </details>

4. **为什么 `transport.tls.disableCustomTLSFirstByte` 在 v0.50.0 之后默认改为 `true`？什么场景下你才需要把它改回 `false`？**
   <details><summary>答案</summary>
   设为 `true` 时，客户端直接发送标准 TLS（首字节 `0x16`），不再加自定义 `0x17` 字节，便于穿过只识别标准 TLS 的网关/反代并减少协议特征。只有当你把 `frps` 的 `bindPort` 和 `vhostHTTPSPort` 配成**同一个端口**，需要靠 `0x17` 区分 frp 控制/工作连接和外部 HTTPS 访客流量时，才需要把它改回 `false`。
   </details>

---

下一章：[第 8 章 P2P 与 xtcp](08-p2p-xtcp.md)
