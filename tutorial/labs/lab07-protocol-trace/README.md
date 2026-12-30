# Lab07：协议追踪与 tcpMux 连接数对比

> [!CAUTION]
> **安全警告**：本实验为了能在无解密条件下直接观察协议明文帧，**临时关闭了 TLS**（`frps` 设置 `transport.tls.force = false`，`frpc` 设置 `transport.tls.enable = false`），仅限本机 `127.0.0.1` 学习使用。**生产环境切勿关闭 TLS！**

## 1. 实验目标

1. 在**无 root 权限、无 tcpdump** 的环境下，用 `socat -v -x` 镜像抓取 `frpc` ↔ `frps` 的原始字节流。
2. 配合 `log.level = "trace"` 与本实验自带的 Go 解码器 [`decode/main.go`](decode/main.go)，亲眼看到 `Login`、`LoginResp`、`NewWorkConn`、`StartWorkConn` 以及随后转入加密的控制信道。
3. 验证 `transport.poolCount = 3` 时 `frps` 预建工作连接的数量，以及一次 `curl` 消费工作连接后的自动补池行为。
4. 对比 `transport.tcpMux = true`（默认）与 `transport.tcpMux = false` 两种情况下 `frps:20700` 上的真实 TCP 连接数。
5. 切换 `transport.wireProtocol = "v2"`，观察 `MagicV2`、`ClientHello`、`ServerHello` 与 v2 二进制帧头。

## 2. 原理回顾

- **端口分配**（严格位于 `20700–20799`）：
  - `20700`：`frps` `bindPort`
  - `20701`：`socat` 流量镜像监听端口（转发至 `127.0.0.1:20700`）
  - `20710`：`tcp` 代理的 `remotePort`
  - `20750`：本地 HTTP 静态服务（`python3 -m http.server`）
- **为什么关掉 TLS 后，控制连接仍然只能看到 `Login`/`LoginResp` 是明文？**
  - **wire v1** 在 `Login` / `LoginResp` 交换完成后，双方立即用 `AES-128-CFB` 加密控制连接（密钥由 `auth.token` 经 PBKDF2-SHA1 派生，salt 为 `"frp"`），所以后续 `NewProxy`、`ReqWorkConn`、`Ping`/`Pong` 在抓包里是密文。
  - **wire v2** 在 `ClientHello` / `ServerHello` 协商完算法和随机数后，于 `Login` / `LoginResp` 交换完成立即切换到 `HKDF-SHA256` 派生的双向 `AEAD` 流（本机 amd64 优先选 `aes-256-gcm`）。
  - **工作连接**在 `NewWorkConn` / `StartWorkConn` 阶段是明文（除非开启 TLS），且本实验未开启代理级 `useEncryption` / `useCompression`，因此 HTTP 请求和响应也是明文。
- **注意探测端口的副作用**：`tcp` 代理监听 `20710` 后，任何建立到 `20710` 的 TCP 连接（哪怕像 `wait_port` 一样只握手不发数据）都会被 `frps` 当作一次用户连接，立即从工作连接池消费 1 条连接并触发补池。因此本实验统计预建池数量时通过日志确认代理就绪，而不是提前探测 `20710`。

## 3. 文件清单

| 文件 | 用途 |
|---|---|
| `frps.toml` / `frpc.toml` | Round 1：`wireProtocol = "v1"`，`tcpMux = true`，`poolCount = 3` |
| `frps-nomux.toml` / `frpc-nomux.toml` | Round 2：`wireProtocol = "v1"`，`tcpMux = false`，`poolCount = 3` |
| `frpc-v2.toml` | Round 3：`wireProtocol = "v2"`，`tcpMux = true`，`poolCount = 3` |
| `decode/main.go` | 纯标准库 Go 工具，解析 `socat -v -x` 日志中的 yamux / wire v1 / wire v2 帧 |
| `run.sh` / `cleanup.sh` | 一键跑完三轮并自动断言 / 幂等清理进程与 `.run/` |

## 4. 一键运行

```bash
cd tutorial/labs/lab07-protocol-trace
./run.sh
```

想保留 `.run/` 里的抓包和解码结果慢慢看？`./run.sh` 结束后**会自动停止所有后台进程，但保留 `.run/` 目录**。看完后再执行：

```bash
./cleanup.sh
```

## 5. 手动步骤（推荐照敲一遍）

### Round 1：观察 wire v1 + `tcpMux = true`

在仓库根目录或本实验目录分别开终端执行：

```bash
# 终端 1：本地 HTTP 服务 (20750)
mkdir -p .run/www && echo "hello-lab07" > .run/www/index.html
python3 -m http.server 20750 --bind 127.0.0.1 --directory .run/www

# 终端 2：启动 frps (20700)
../../../bin/frps -c frps.toml

# 终端 3：启动 socat 流量镜像 (20701 -> 20700)
socat -v -x TCP-LISTEN:20701,reuseaddr,fork TCP:127.0.0.1:20700 2> .run/wire.log

# 终端 4：启动 frpc (连接 20701)
../../../bin/frpc -c frpc.toml
```

待 `frpc` 打印 `start proxy success` 后，在终端 5 观察连接数并发起请求：

```bash
# curl 前，观察 frps:20700 上的 ESTABLISHED TCP 连接数（预期：1）
ss -tnH state established '( dport = :20700 )' | wc -l

# 发起一次穿透请求
curl http://127.0.0.1:20710/

# 用 Go 解码器解析 wire.log
go run ./decode .run/wire.log
```

### Round 2：对比 `tcpMux = false` 时的连接数

停掉终端 2、3、4 后，换用 `-nomux` 配置重复上述步骤：

```bash
../../../bin/frps -c frps-nomux.toml
socat -v -x TCP-LISTEN:20701,reuseaddr,fork TCP:127.0.0.1:20700 2> .run/wire-nomux.log
../../../bin/frpc -c frpc-nomux.toml

# curl 前统计连接数（预期：4 = 1 条控制连接 + 3 条预建工作连接）
ss -tnH state established '( dport = :20700 )' | wc -l
```

### Round 3：观察 wire v2 握手与帧格式

停掉终端 2、3、4 后，服务端仍用 `frps.toml`（同时兼容 v1/v2），客户端换成 `frpc-v2.toml`：

```bash
../../../bin/frps -c frps.toml
socat -v -x TCP-LISTEN:20701,reuseaddr,fork TCP:127.0.0.1:20700 2> .run/wire-v2.log
../../../bin/frpc -c frpc-v2.toml
curl http://127.0.0.1:20710/

go run ./decode .run/wire-v2.log
```

> 说明：`tcpMux = false` 时多条并发 TCP 连接经由 `socat ...,fork` 写入同一个 stderr 文件可能出现分片交错，因此 `decode/main.go` 最适合用来解析 `tcpMux = true` 的单连接抓包。

## 6. 预期输出与如何手读协议帧

### `./run.sh` 关键输出

```text
==> Round 1（tcpMux=true, poolCount=3）curl 前 frps:20700 上的 ESTABLISHED TCP 连接数 = 1
[PASS] tcpMux=true 时只建立了 1 条底层 TCP 连接（control 与 3 条预建 work conn 均为 yamux stream）
==> Round 1 curl 前 frps 日志中已注册工作连接数 = 3
[PASS] poolCount=3 时预建并注册了 3 条工作连接
[PASS] Round 1 穿透请求返回 hello-lab07
==> Round 1 curl 后 frps 日志中累计注册工作连接数 = 4（消费 1 条后自动补 1 条）
...
==> Round 2（tcpMux=false, poolCount=3）curl 前 frps:20700 上的 ESTABLISHED TCP 连接数 = 4
[PASS] tcpMux=false 时建立了 4 条底层 TCP 连接（1 条 control + 3 条预建 work conn）
...
[PASS] wire-v2.log 包含 Wire V2 Magic
[PASS] wire-v2.log 包含 ClientHello 帧
[PASS] wire-v2.log 包含 ServerHello 帧
[PASS] wire-v2.log 包含 Login(1) 消息
[PASS] wire-v2.log 包含 StartWorkConn(8) 消息
[PASS] Lab07 全部验证通过！（tcpMux=true 连接数=1 vs tcpMux=false 连接数=4）
```

### 手读原始 `socat -x` 中的 wire v1 帧

打开 `.run/wire.log` 前几行，你会看到类似字节：

```text
> ... length=12 from=0 to=11
 00 01 00 01 00 00 00 01 00 04 00 00              ............
> ... length=195 from=12 to=206
 00 00 00 00 00 00 00 01 00 00 00 b7 6f 00 00 00  ............o...
 00 00 00 00 ae 7b 22 76 65 72 73 69 6f 6e 22 3a  .....{"version":
```

按层剥开：

1. **yamux 帧头（12 字节）**：
   - `00`：version = 0
   - `00`：type = 0（Data；1=WindowUpdate，2=Ping，3=GoAway）
   - `00 00`：flags（1=SYN，2=ACK，4=FIN，8=RST）
   - `00 00 00 01`：streamID = 1（客户端发起的奇数流；Stream 1 为控制流）
   - `00 00 00 b7`：length = `0xb7` = 183 字节
2. **wire v1 帧头（9 字节）**：
   - `6f`：ASCII `'o'` = `TypeLogin`
   - `00 00 00 00 00 00 00 ae`：int64 大端长度 = `0xae` = 174 字节（`1 + 8 + 174 = 183`！）
3. **载荷（174 字节 JSON）**：`{"version":"0.73.0",...,"privilege_key":"...","pool_count":3}`

### 解码器看到的 wire v2 帧（`.run/decoded-v2.txt`）

```text
=== Stream 1 ===
  [C->S] Wire V2 Magic: "FRP\x00\x02\r\n"
  [C->S] V2 Frame=ClientHello(1) len=249 body={"bootstrap":{"transport":"tcp","tcpMux":true},"capabilities":{"message":{"codecs":["json"],"udpPacketCodecs":["binary-v1"]},"crypto":{"algorithms":["aes-256-gcm","xchacha20-poly1305"],"clientRandom":"..."}}}
  [C->S] V2 Frame=Message(16) Msg=Login(1) len=174 body={"version":"0.73.0",...,"pool_count":3}
  [C->S] 后续 101 字节可能是加密的控制信道(AEAD)或应用数据，hex=...
  [S->C] V2 Frame=ServerHello(2) len=169 body={"selected":{"message":{"codec":"json","udpPacketCodec":"binary-v1"},"crypto":{"algorithm":"aes-256-gcm","serverRandom":"..."}}}
  [S->C] V2 Frame=Message(16) Msg=LoginResp(2) len=48 body={"version":"0.73.0","run_id":"..."}
  [S->C] 后续 213 字节可能是加密的控制信道(AEAD)或应用数据，hex=...
```

每一条 v2 流（包括工作连接 `Stream 3/5/7/9`）开头都会先发 7 字节魔数 `FRP\x00\x02\r\n`（`46 52 50 00 02 0d 0a`），随后是 **8 字节帧头**（`uint16 FrameType` + `uint16 Flags` + `uint32 Length`）；当 `FrameType = 16`（`Message`）时，payload 前 2 字节是大端 `uint16` 消息编号，后面是 JSON 正文。

## 7. 可选：有 root 权限时使用 tcpdump / Wireshark

如果你在自己的 Linux 机器或虚拟机上有 `sudo` 权限，可以省去 `socat` 中转，直接让 `frpc` 连接 `20700` 并抓包：

```bash
# 查看 ASCII 内容（适合观察 wire v1 / v2 中的 JSON 片段）
sudo tcpdump -i lo -nn -A 'tcp port 20700'

# 保存为 pcap 文件，拖进 Wireshark 用 "Follow -> TCP Stream" 逐流查看
sudo tcpdump -i lo -nn -w /tmp/frp-lab07.pcap 'tcp port 20700'
```

在 Wireshark 中可以过滤 `tcp.port == 20700`，对每条 TCP 流右键选择 **Follow → TCP Stream**，分别查看 Hex Dump 或 ASCII；如果开启了 `tcpMux = true`，同样会先看到 12 字节 yamux 帧头。

## 8. 自检清单

- [ ] `./run.sh` 退出码为 0，所有断言打印 `[PASS]`
- [ ] 在 `.run/decoded-v1.txt` 中找到了 `Stream 1` 的 `Login` / `LoginResp` 以及 `Stream 3/5/7/9` 的 `NewWorkConn`
- [ ] 确认了 `curl` 前 `frps.log` 中 `new work connection registered` 出现 **3** 次，`curl` 后变为 **4** 次
- [ ] 确认了 `tcpMux = true` 时底层 TCP 连接数为 **1**，`tcpMux = false` 时为 **4**
- [ ] 在 `.run/decoded-v2.txt` 中看到了 `FRP\x00\x02\r\n`、`ClientHello(1)`、`ServerHello(2)` 和 `Msg=Login(1)`
- [ ] 实验完成后执行 `./cleanup.sh`，确认没有残留监听端口（`ss -ltnH | grep ':207'` 为空）

## 9. 思考题

1. **在 Round 1 中，`poolCount = 3`，为什么 `Login` 之后 `frps` 发出的 `ReqWorkConn` 是加密的，而 `frpc` 随后新建的 3 条 `NewWorkConn` 却是明文的？**
   <details><summary>答案</summary>
   控制连接（Stream 1）在交换完 `Login` / `LoginResp` 后就立刻套上了加密层（v1 为 `AES-128-CFB`，v2 为 `AEAD`），所以 `ReqWorkConn`、`NewProxy`、`Ping`/`Pong` 都是密文。而每条工作连接（Stream 3/5/7...）都是新打开的流/连接，`NewWorkConn` 和 `StartWorkConn` 在应用层加密包装（`wrapWorkConn`）之前发送，所以关闭 TLS 时是明文。生产环境必须开启 TLS（默认开启）来保护整条连接。
   </details>

2. **如果把 Round 1 中的 `frpc.toml` 改为 `transport.poolCount = 10`，而 `frps.toml` 保持 `transport.maxPoolCount = 5`，实际会预建几条工作连接？**
   <details><summary>答案</summary>
   **5 条**。`frps` 在 `server/control.go` 的 `NewControl` 中计算 `effectivePoolCount := min(int64(sessionCtx.LoginMsg.PoolCount), sessionCtx.ServerCfg.Transport.MaxPoolCount)`，防止单个客户端过度占用服务端资源。
   </details>

3. **为什么 Round 3（`wireProtocol = "v2"`）中 `ClientHello` / `ServerHello` 只出现在 `Stream 1` 上，没有出现在 `Stream 3/5/7/9` 上？**
   <details><summary>答案</summary>
   因为 `ClientHello` / `ServerHello` 只用于协商控制信道的加密算法、随机数（参与 transcript hash 和 HKDF 派生控制信道密钥）以及会话级 `udpPacketCodec`。工作连接只发 `MagicV2`（7 字节，用于让 `frps` 的 `wire.CheckMagic` 识别协议版本）和 `NewWorkConn`，而且 `server/service.go` 的 `RegisterWorkConn` 明确拒绝在工作连接上发送 `ClientHello`。
   </details>

4. **如果把 `run.sh` 中 Round 1 的 `curl` 换成连续发 2 次并发请求，并把 `frps.toml` 中 `transport.tls.force = false` 改回 `true`，分别会发生什么？**
   <details><summary>答案</summary>
   - 并发 2 次请求会同时从池里取出 2 条预建工作连接，并在池大小低于 `poolCount` 时各自触发 1 次 `ReqWorkConn` 补池。
   - 把 `frps.toml` 的 `transport.tls.force` 改为 `true` 而 `frpc.toml` 仍为 `transport.tls.enable = false` 时，`frps` 的 `CheckAndEnableTLSServerConnWithTimeout` 会检测到首字节既不是 `0x17` 也不是 `0x16`，直接拒绝连接并记录 `non-TLS connection received on a TlsOnly server`。
   </details>
