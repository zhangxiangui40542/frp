# Lab 04：私密访问 `stcp` 与 `xtcp`（含回退演示）

## 目标

- 在**不开放任何公网数据端口**的前提下，用 `stcp` + `secretKey` + visitor 让授权方通过本地监听端口（`127.0.0.1:20410`）访问内网服务（`127.0.0.1:20450`）。
- 理解 `xtcp` 的配置方式、`bindPort = -1` 的专用回退 visitor 与 `fallbackTo` / `fallbackTimeoutMs` 机制，并如实了解本机与容器环境下 P2P 打洞的局限。

## 配置文件说明

- `frps.toml`：只监听 `bindPort = 20400`，不为 `stcp`/`xtcp` 开任何业务端口。
- `frpc-server.toml`（被访问端）：
  - `secret-web`（`type = "stcp"`，`secretKey = "lab04-secret-key"`）
  - `p2p-web`（`type = "xtcp"`，`secretKey = "lab04-p2p-key"`）
- `frpc-visitor.toml`（访问端）：
  - `secret-web-visitor`：`stcp` visitor，监听 `127.0.0.1:20410`
  - `secret-web-fallback`：`stcp` visitor，**`bindPort = -1`**，不绑定本地端口，专门接收其它 visitor 的转接连接
  - `p2p-web-visitor`：`xtcp` visitor，监听 `127.0.0.1:20411`，配置 `fallbackTo = "secret-web-fallback"`、`fallbackTimeoutMs = 500`

## 关于 `xtcp` 打洞在本机/容器环境下的局限

`xtcp` 的目标是在两台处于不同 NAT 后的机器之间直接建立 P2P UDP 隧道（默认使用 QUIC，经 `natHoleStunServer = "stun.easyvoip.com:3478"` 探测公网地址与 NAT 类型）。在以下场景中打洞通常**无法成功**：

1. **本机回环 / 离线环境**：无法访问公网 STUN 服务器，或缺少真实 NAT 映射。
2. **Docker 默认 bridge / 单宿主机容器**：两边看到的地址都在私有网桥内，若没有可互通的 STUN 服务或处于受限防火墙后，打洞超时。
3. **对称型 NAT（Symmetric NAT）**：跨运营商的严格对称型 NAT 下 UDP 映射端口随目标变化，常规打洞成功率很低（第 8 章会详解）。

因此生产环境使用 `xtcp` 时**强烈建议**像本实验一样配合 `fallbackTo` 回退到 `stcp`：打洞超时后流量自动经 `frps` 中转，保证服务可用性。

## 手动步骤

在 `tutorial/labs/lab04-stcp-xtcp/` 下：

1. 启动本地私密服务：
   ```bash
   mkdir -p .run/www
   echo "hello-private-lab04" > .run/www/index.html
   python3 -m http.server 20450 --bind 127.0.0.1 --directory .run/www &
   ```
2. 校验并分别启动 `frps`、被访问端 `frpc-server.toml`、访问端 `frpc-visitor.toml`：
   ```bash
   ../../../bin/frps verify -c frps.toml && ../../../bin/frps -c frps.toml &
   ../../../bin/frpc verify -c frpc-server.toml && ../../../bin/frpc -c frpc-server.toml &
   ../../../bin/frpc verify -c frpc-visitor.toml && ../../../bin/frpc -c frpc-visitor.toml &
   ```
3. 访问两个本地监听端口：
   ```bash
   curl -fsS http://127.0.0.1:20410/   # 直接走 stcp
   curl -fsS http://127.0.0.1:20411/   # 先试 xtcp，500ms 超时后回退到 secret-web-fallback (stcp)
   ```

## 一键运行与清理

```bash
./run.sh
./cleanup.sh
```

## 预期输出

`./run.sh` 实测输出片段：

```text
==> 断言 1：通过 stcp visitor (127.0.0.1:20410) 访问私密服务
[PASS] stcp visitor 经 frps 访问成功
==> 断言 2：通过 xtcp visitor (127.0.0.1:20411) 访问（打洞不可用时自动 fallback 到 stcp）
[PASS] xtcp visitor（含 fallbackTo stcp）访问成功
==> 检查 xtcp 日志（记录是否发生 P2P 打洞或回退）
...[I] [visitor/visitor_manager.go:143] [...] [secret-web-fallback] start visitor success
...[I] [visitor/visitor_manager.go:198] [...] visitor added: [p2p-web-visitor secret-web-fallback secret-web-visitor]
...[W] [visitor/xtcp.go:191] [...] [p2p-web-visitor] open tunnel error: open tunnel timeout
...[W] [visitor/xtcp.go:191] [...] [p2p-web-visitor] open tunnel error: open tunnel timeout
==> Lab04 全部验证通过
```

> 小观察：日志里出现了两次 `open tunnel timeout`，因为 `run.sh` 先用 `wait_port 20411` 对 `20411` 做了一次 TCP 建连探活，随后 `curl` 又发起了一次连接。

## 自检清单

- [ ] `frps` 未监听 `20410` / `20411` / `20450`，仅监听 `20400`
- [ ] `curl http://127.0.0.1:20410/` 通过 `stcp` 成功返回 `hello-private-lab04`
- [ ] `curl http://127.0.0.1:20411/` 在日志出现 `open tunnel timeout` 后仍通过 `fallbackTo` 返回 `hello-private-lab04`
- [ ] 理解 `bindPort = -1` 的用途

## 思考题

1. 如果把 `frpc-visitor.toml` 里 `secret-web-visitor` 的 `secretKey` 改错，但 `frpc` 与 `frps` 的 `auth.token` 正确，会发生什么？
<details><summary>答案</summary>
`frpc-visitor` 仍能正常登录 `frps` 并启动 visitor 监听，但在收到客户端连接并向 `frps` 申请访问 `secret-web` 时，会在 [server/visitor/visitor.go](../../../server/visitor/visitor.go#L124-L126) 校验失败并返回 `visitor connection of [secret-web] auth failed`。`auth.token` 控制“谁能连上 frps”，`secretKey` 控制“谁能访问某个私密代理”。
</details>

2. 如果 `frpc-server` 和 `frpc-visitor` 设置了不同的全局 `user`（例如 `alice` 与 `bob`），visitor 端需要多配哪两个字段，server 端又要配什么？
<details><summary>答案</summary>
visitor 端需要设置 `serverUser = "alice"`（指定目标代理所属用户），同时 `frpc-server` 端需要在 `stcp`/`xtcp` 代理上设置 `allowUsers = ["bob"]`（或 `["*"]`），否则默认只允许同用户访问（见 [server/proxy/proxy.go](../../../server/proxy/proxy.go#L211-L214)）。
</details>
