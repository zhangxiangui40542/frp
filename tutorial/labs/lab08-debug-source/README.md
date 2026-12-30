# Lab08：用 Delve 断点调试 frp 源码

> 对应章节：[第 11 章 一次请求的源码之旅](../../stage3-source/11-request-journey.md)

## 实验目标

1. 安装 Delve（`dlv`），构建**未优化、保留完整调试符号**的 `frps-debug` 与 `frpc-debug` 到本实验 `.run/` 目录（不覆盖仓库根目录 `bin/`）。
2. 在 `frps` 的 `BaseProxy.handleUserTCPConnection` 与 `frpc` 的 `Control.handleReqWorkConn` 上打断点，单步观察调用栈（`bt`）、参数/变量（`args` / `print m` / `print pxy.name`）和 goroutine 列表（`goroutines`）。
3. 跑通 `./run.sh` 非交互式断点验证脚本，确认断点触发时日志记录了 `handleUserTCPConnection` 栈帧且 `curl` 恢复后返回 HTTP 200。

## 原理回顾

`make build` 默认传入 `-ldflags "-s -w"`（剥离符号表）且 Go 编译器会做内联和优化，断点容易错位或显示 `<optimized out>`。调试时必须改用：

```bash
go build -gcflags="all=-N -l" -tags "frps,noweb" -o .run/frps-debug ./cmd/frps
go build -gcflags="all=-N -l" -tags "frpc,noweb" -o .run/frpc-debug ./cmd/frpc
```

- `-gcflags="all=-N -l"`：对所有包禁用优化（`-N`）和内联（`-l`）。
- `-tags "frps,noweb"` / `-tags "frpc,noweb"`：与 `Makefile` 保持一致，跳过内嵌前端 `dist/`。

## 端口分配（20800–20899）

| 端口 | 用途 |
|---|---|
| `20800` | `frps` `bindPort` |
| `20801` | `frps` Delve headless 监听端口（`run.sh` 与交互调试使用） |
| `20802` | `frpc` Delve headless 监听端口（可选，交互调试用） |
| `20810` | `web-http` 代理的 `remotePort` |
| `20850` | 本地测试 HTTP 服务端口（`python3 -m http.server`） |

## 准备工作

### 1. 安装 Delve

```bash
go install github.com/go-delve/delve/cmd/dlv@latest
export PATH="$PATH:$(go env GOPATH)/bin"
dlv version
```

### 2. 在仓库根目录构建调试版二进制

```bash
# 在仓库根目录执行（不要覆盖 bin/frps、bin/frpc）
mkdir -p tutorial/labs/lab08-debug-source/.run
go build -gcflags="all=-N -l" -tags "frps,noweb" -o tutorial/labs/lab08-debug-source/.run/frps-debug ./cmd/frps
go build -gcflags="all=-N -l" -tags "frpc,noweb" -o tutorial/labs/lab08-debug-source/.run/frpc-debug ./cmd/frpc
```

## 手动交互式调试步骤

### 终端 1：启动本地后端 HTTP 服务

```bash
mkdir -p tutorial/labs/lab08-debug-source/.run/www
echo "hello from lab08 debug" > tutorial/labs/lab08-debug-source/.run/www/index.html
python3 -m http.server 20850 --bind 127.0.0.1 --directory tutorial/labs/lab08-debug-source/.run/www
```

### 终端 2：用 Delve 调试 `frps`

```bash
dlv exec tutorial/labs/lab08-debug-source/.run/frps-debug -- -c tutorial/labs/lab08-debug-source/frps.toml
```

进入 `(dlv)` 提示符后输入：

```text
(dlv) break github.com/fatedier/frp/server/proxy.(*BaseProxy).handleUserTCPConnection
(dlv) break github.com/fatedier/frp/server.(*Control).GetWorkConn
(dlv) continue
```

### 终端 3：用 Delve 调试 `frpc`

```bash
dlv exec tutorial/labs/lab08-debug-source/.run/frpc-debug -- -c tutorial/labs/lab08-debug-source/frpc.toml
```

进入 `(dlv)` 提示符后输入：

```text
(dlv) break github.com/fatedier/frp/client.(*Control).handleReqWorkConn
(dlv) break github.com/fatedier/frp/client/proxy.(*BaseProxy).HandleTCPWorkConnection
(dlv) continue
```

观察点：刚启动 `frpc` 登录成功时，**还没发 `curl`**，`handleReqWorkConn` 就会先命中一次！那就是 `frps` 在 `Control.worker()` 中发出的首批预建连接池请求（默认 `poolCount = 1`）。在 `(dlv)` 里逐步单步（`n`）到 `m := &msg.NewWorkConn{...}` 之后查看：

```text
(dlv) print m
(dlv) bt 10
(dlv) goroutines
(dlv) continue
```

### 终端 4：触发用户请求

```bash
curl -v http://127.0.0.1:20810/
```

此时 `curl` 会停住等待，回到终端 2（`frps` 的 Delve），你会看到停在 `server/proxy/proxy.go:307`：

```text
(dlv) bt 12
(dlv) args
(dlv) print pxy.name
(dlv) next            # 单步几次执行到 cfg := pxy.configurer.GetBaseConfig() 之后
(dlv) print cfg.Name
(dlv) goroutines -t   # 查看所有 goroutine 及其调用栈（能看到 mux.(*listener).Accept）
(dlv) continue        # 继续执行，随后 frpc 会命中 HandleTCPWorkConnection
```

在终端 3（`frpc` 的 Delve）也执行 `print m`、`print baseCfg.LocalPort`、`bt 10` 后再 `continue`，终端 4 的 `curl` 就会立即拿到 `hello from lab08 debug`。

## VS Code `launch.json` 示例

如果想用图形界面断点调试，可以在仓库根目录创建 `.vscode/launch.json`（学习结束后记得删除，避免污染工作区）：

```json
{
  "version": "0.2.0",
  "configurations": [
    {
      "name": "Debug frps (Lab08)",
      "type": "go",
      "request": "launch",
      "mode": "debug",
      "program": "${workspaceFolder}/cmd/frps",
      "buildFlags": "-tags=frps,noweb",
      "args": ["-c", "${workspaceFolder}/tutorial/labs/lab08-debug-source/frps.toml"]
    },
    {
      "name": "Debug frpc (Lab08)",
      "type": "go",
      "request": "launch",
      "mode": "debug",
      "program": "${workspaceFolder}/cmd/frpc",
      "buildFlags": "-tags=frpc,noweb",
      "args": ["-c", "${workspaceFolder}/tutorial/labs/lab08-debug-source/frpc.toml"]
    }
  ],
  "compounds": [
    {
      "name": "Debug frps + frpc (Lab08)",
      "configurations": ["Debug frps (Lab08)", "Debug frpc (Lab08)"]
    }
  ]
}
```

## 一键非交互验证

```bash
cd tutorial/labs/lab08-debug-source
./run.sh
./cleanup.sh
```

`run.sh` 会以 `dlv exec --headless --listen=127.0.0.1:20801 --accept-multiclient` 启动 `frps-debug`，用 `dlv connect` 自动下断点、等 `curl` 触发、打印 `bt 12` / `args` / `print pxy.name`，再执行 `clear 1` + `exit -c` 让 `frps` 恢复运行并完成 HTTP 响应。

### 预期输出（本机实测摘录）

```text
==> 校验 TOML 配置文件
==> 已启动 backend (pid ...)，日志: .run/backend.log
==> 以 dlv headless 模式启动 frps-debug (127.0.0.1:20801)
==> 已启动 dlv-server (pid ...)，日志: .run/dlv-server.log
==> 连接 dlv 并下断点到 BaseProxy.handleUserTCPConnection
==> 已启动 frpc (pid ...)，日志: .run/frpc.log
==> 请求 http://127.0.0.1:20810/ 触发断点
[PASS] 穿透请求返回预期 HTTP 响应
[PASS] Delve 日志包含 handleUserTCPConnection 栈帧
[PASS] Delve 调用栈包含 startCommonTCPListenersHandler
[PASS] Delve 打印出 pxy.name == "web-http"
==> Delve 断点调用栈摘录：
(dlv) Breakpoint 1 set at 0x105a8b6 for github.com/fatedier/frp/server/proxy.(*BaseProxy).handleUserTCPConnection() ./server/proxy/proxy.go:307
(dlv) > [Breakpoint 1] github.com/fatedier/frp/server/proxy.(*BaseProxy).handleUserTCPConnection() ./server/proxy/proxy.go:307 (hits goroutine(68):1 total:1) (PC: 0x105a8b6)
...
=>  307:	func (pxy *BaseProxy) handleUserTCPConnection(ctx context.Context, userConn net.Conn) {
[PASS] Lab08 Delve 断点调试验证通过
```

## 自检清单

- [ ] `dlv version` 能正常输出版本号
- [ ] `.run/frps-debug` 与 `.run/frpc-debug` 已构建且未修改仓库根目录 `bin/`
- [ ] `frps` 断点命中 `handleUserTCPConnection` 后，在 `bt` 中看到 `startCommonTCPListenersHandler`
- [ ] `frpc` 断点命中 `handleReqWorkConn`（注意它在 `curl` 之前就会被触发一次）
- [ ] 运行 `./run.sh` 打印 `[PASS]` 并以退出码 `0` 结束
- [ ] 运行 `./cleanup.sh` 后没有残留 `frps-debug` / `frpc-debug` / `dlv` 进程

## 思考题

1. **在 `handleReqWorkConn` 里看到的那条 work conn 是谁发起的？为什么要这样设计？**
   <details><summary>答案</summary>由内网的 <code>frpc</code> 主动向公网的 <code>frps</code> 发起（调用 <code>ctl.connectServer()</code> 并发送 <code>msg.NewWorkConn</code>）。因为真实部署中 <code>frpc</code> 位于 NAT / 防火墙之后，<code>frps</code> 无法从公网主动向 <code>frpc</code> 建立 TCP 连接；由内网侧主动建连并放进服务端连接池，才能在外部用户连上来时立刻拿来承载流量。</details>

2. **为什么还没执行 `curl`，`frpc` 的 `handleReqWorkConn` 断点就已经命中了一次？**
   <details><summary>答案</summary>因为客户端默认 <code>transport.poolCount = 1</code>（见 [pkg/config/v1/client.go#L155](../../../pkg/config/v1/client.go#L155)）。<code>frps</code> 在登录成功后启动 <code>Control.worker()</code>，立即调用 <code>ctl.requestWorkConns(ctl.poolCount)</code> 下发首批 <code>ReqWorkConn</code> 预建连接池，以降低首个用户请求的首包延迟。</details>

3. **如果在 `frps` 命中断点后立刻输入 `print cfg.Name`，为什么会报 `could not find symbol cfg.Name`？**
   <details><summary>答案</summary>刚停在函数入口 <code>server/proxy/proxy.go:307</code> 时，局部变量 <code>cfg := pxy.configurer.GetBaseConfig()</code>（第 311 行）还没有执行初始化。可以先看接收者字段 <code>print pxy.name</code>，或者执行几次 <code>next</code> 跨过第 311 行后再 <code>print cfg.Name</code>。</details>
