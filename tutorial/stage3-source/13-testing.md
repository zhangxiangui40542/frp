# 第 13 章 测试体系

> **学习目标**：掌握 frp 的三层测试体系——单元测试（`go test` / `testify`）、Ginkgo E2E 测试框架（端口分配、配置模板、mock server、`--focus` 单跑）以及基准测试（`make bench`），并亲手在本机跑通一个真实 E2E 用例
> **预计用时**：1 小时
> **前置**：[第 9 章 仓库导览与构建](09-repo-tour-and-build.md)、[第 12 章 配置系统](12-config-system.md)

## 1. 为什么需要它

改一行代码后，直接跑全量 `make e2e`（254 个用例）既慢又难定位；如果不了解 E2E 框架怎么分配端口、怎么起 mock server，写测试时还容易碰到端口冲突或等不到日志超时。掌握"单测 → 单个 E2E → 基准测试"这套组合拳，是进入阶段四二次开发的必备前提。

## 2. 概念讲解

frp 的测试按粒度分成三层：

```mermaid
flowchart TD
  L0["单元测试 (make test)<br/>go test + testify<br/>测单个包/函数，毫秒级"] --> L1["L1 微基准 (make bench)<br/>go test -bench + benchstat<br/>测编解码/加密/路由内存与耗时"]
  L0 --> L2["E2E 测试 (make e2e)<br/>Ginkgo v2 + Gomega + framework<br/>真实拉起 bin/frps 与 bin/frpc"]
  L2 --> L2B["L2 端到端基准 (make bench-e2e)<br/>测真实隧道吞吐、CPS、QPS、弱网表现"]
```

### 2.1 单元测试组织与 `testify`

[Makefile](../../Makefile#L48-L59) 中的 `make test`（即 `gotest`）按目录显式跑了 9 条 `go test -tags "$(NOWEB_TAG)" -v --cover ...` 命令，覆盖：

- `./assets/...`、`./cmd/...`、`./client/...`、`./server/...`、`./pkg/...`
- `./test/e2e/framework/...`、`./test/e2e/pkg/...`、`./test/e2e/mock/...`
- `-run '^TestBaselineWireProtocolSupport$$' ./test/e2e/compatibility`

日常开发不必每次跑全部，只跑一个包或一个用例会快得多：

```bash
# 只跑一个包的单测
go test -tags "noweb" -v ./pkg/config/v1

# 只跑一个用例（-run 接受正则）
go test -tags "noweb" -v -run '^TestDecodeClientConfigJSON_TypeErrors$' ./pkg/config/v1
```

frp 单测普遍使用 `github.com/stretchr/testify/require` 做断言（失败即中止当前用例），例如 [pkg/config/v1/decode_test.go](../../pkg/config/v1/decode_test.go#L50-L60)。

### 2.2 E2E 测试目录与运行脚本

`test/e2e/` 的结构很清晰：

| 路径 | 作用 |
|---|---|
| `test/e2e/e2e_test.go` | `TestMain` 注册并解析 `-frpc-path` / `-frps-path` / `-log-level` / `-debug` flag，`TestE2E` 启动 Ginkgo 套件 |
| `test/e2e/e2e.go`、`suites.go` | Ginkgo suite 的 `SynchronizedBeforeSuite` / `SynchronizedAfterSuite` |
| `test/e2e/examples.go` | 最小 E2E 样例（一个 TCP echo 用例，适合对照学习） |
| `test/e2e/framework/` | 核心测试框架：`framework.go`（生命周期、模板渲染）、`process.go`（拉起 frps/frpc）、`mockservers.go`（按需启动 mock）、`expect.go`、`request.go`、`diagnostics.go` |
| `test/e2e/framework/consts/` | 默认配置模板 `DefaultServerConfig` / `DefaultClientConfig`（及 Legacy INI 版本）与常量 `TestString` |
| `test/e2e/mock/server/` | 内置 mock server：`httpserver`、`streamserver`（TCP/UDP/Unix 回显）、`oidcserver`、`stunserver` |
| `test/e2e/pkg/` | 工具包：`port`（并发安全端口分配）、`process`（子进程启停）、`request`、`cert`、`plugin`、`relay`、`rpc`、`ssh` |
| `test/e2e/v1/` | v1 配置 E2E 用例，分为 `basic/`、`features/`、`plugin/` |
| `test/e2e/legacy/` | 旧版 INI 兼容 E2E 用例（同样分 `basic/`、`features/`、`plugin/`） |
| `test/e2e/compatibility/` | 与历史版本二进制的 wire 协议兼容性测试 |

[hack/run-e2e.sh](../../hack/run-e2e.sh#L1-L55) 是 `make e2e` 的入口脚本：

- 默认 `CONCURRENCY=16` 并行节点（`-nodes="${concurrency}"`），默认二进制路径为 `bin/frps`、`bin/frpc`（可通过 `FRPS_PATH` / `FRPC_PATH` 覆盖）。
- 支持 `DEBUG=true`（自动加 `-v` 并在用例结束打印进程诊断信息）、`LOG_LEVEL=trace`、`LABEL_FILTER=v1`。
- 透传额外参数给 `ginkgo`（例如 `./hack/run-e2e.sh --focus="..."`）。
- **版本小提醒**：[hack/run-e2e.sh](../../hack/run-e2e.sh#L9) 在找不到 `ginkgo` 时会执行 `go install github.com/onsi/ginkgo/v2/ginkgo@v2.23.4`，但本仓库 [go.mod](../../go.mod#L13) 使用的是 `v2.34.0`。用 `go run github.com/onsi/ginkgo/v2/ginkgo` 运行会自动跟随 `go.mod` 的版本，避免 CLI 与库版本不匹配。

### 2.3 E2E 框架的三大核心机制

1. **并行安全的端口分配（[test/e2e/pkg/port/port.go](../../test/e2e/pkg/port/port.go#L14-L57)）**：
   [`NewDefaultFramework`](../../test/e2e/framework/framework.go#L83-L92) 固定使用端口段 `10000–30000`。`port.NewAllocator` 按 **4 个端口一块（`defaultBlockSize = 4`）** 轮询分配给各个 Ginkgo 并行节点，并在初始化时随机旋转一次起点，分配时还会用 `isPortAvailable`（L91-L125）同时探测 TCP/UDP 的 `0.0.0.0` 与 `127.0.0.1`，确保不会被并行节点或其他进程抢占。
2. **配置模板与按需启动 mock server（[test/e2e/framework/framework.go](../../test/e2e/framework/framework.go#L174-L238)）**：
   `portRegex = regexp.MustCompile("{{ \\.Port.*? }}")` 会扫描传给 `RenderTemplates` 的所有模板字符串，自动为每个命名端口（如 `{{ .PortServer }}`、`{{ .PortNormal }}`）分配一个真实空闲端口。
   同时，[`mockServers.addTemplateParams`](../../test/e2e/framework/mockservers.go#L24-L25) 会扫描 `{{ .TCPEchoServerPort }}`、`{{ .UDPEchoServerPort }}`、`{{ .UDSEchoServerAddr }}`、`{{ .HTTPSimpleServerPort }}`——**只有模板里真正引用到的 mock server 才会被懒启动**，用完在 `AfterEach` 里自动关闭并释放端口。
3. **进程启动与就绪等待（[test/e2e/framework/process.go](../../test/e2e/framework/process.go#L49-L83)）**：
   `f.RunProcesses(serverTemplate, clientTemplates, opts...)` 会渲染模板、把配置写进临时目录（`f.TempDirectory`）、启动 `frps` 并等待 `PortServerName` 就绪（`WaitForTCPReady`，最多 5 秒），再启动各个 `frpc` 并等待代理启动成功。可用 `WithReadyProxies` 或 `WithExpectClientExit` 定制等待行为。

## 3. 源码走读与实测

### 3.1 看一个最简 E2E 用例

[test/e2e/examples.go](../../test/e2e/examples.go#L12-L34) 是学习写法最好的模板：

```go
var _ = ginkgo.Describe("[Feature: Example]", ginkgo.Label("v1"), func() {
	f := framework.NewDefaultFramework()

	ginkgo.Describe("TCP", func() {
		ginkgo.It("Expose a TCP echo server", func() {
			serverConf := consts.DefaultServerConfig
			clientConf := consts.DefaultClientConfig

			remotePort := f.AllocPort()
			clientConf += fmt.Sprintf(`
			[[proxies]]
			name = "tcp"
			type = "tcp"
			localPort = {{ .%s }}
			remotePort = %d
			`, framework.TCPEchoServerPort, remotePort)

			f.RunProcesses(serverConf, []string{clientConf})

			framework.NewRequestExpect(f).Port(remotePort).Ensure()
		})
	})
})
```

更完整的 Basic TCP/UDP 用例在 [test/e2e/v1/basic/basic.go](../../test/e2e/v1/basic/basic.go#L21-L98)，它一次性创建了 4 个 TCP 代理（无加密压缩、仅加密、仅压缩、加密+压缩）并逐一校验回显。

### 3.2 实测 1：只跑一个单测用例

在仓库根目录执行（本机实测输出）：

```text
$ go test -tags "noweb" -v -run '^TestDecodeClientConfigJSON_TypeErrors$' ./pkg/config/v1
=== RUN   TestDecodeClientConfigJSON_TypeErrors
--- PASS: TestDecodeClientConfigJSON_TypeErrors (0.00s)
PASS
ok  	github.com/fatedier/frp/pkg/config/v1	0.005s
```

### 3.3 实测 2：用 `ginkgo --focus` 只跑一个 E2E 用例

如果只传 `--focus="Expose a TCP echo server"`，会同时命中 `examples.go` 和 `v1/basic/basic.go` 两条用例。加上父级描述并转义 `[` 就能精准锁定 `v1/basic/basic.go` 中的那一条（本机实测输出）：

```text
$ go run github.com/onsi/ginkgo/v2/ginkgo -v -nodes=1 --focus="\[Feature: Basic\] TCP && UDP Expose a TCP echo server" --label-filter=v1 ./test/e2e -- -frpc-path="$(pwd)/bin/frpc" -frps-path="$(pwd)/bin/frps" -log-level=info -debug=false
2026-12-30 08:46:30.774 [I] [e2e/e2e.go:41] starting e2e run "95fd2b7b-8d5f-4f80-b927-6b7db7f5be1a" on Ginkgo node 1 of total 1
Running Suite: frp e2e suite - /home/antigravity/zhangxiangui40542/frp/test/e2e
===============================================================================
Random Seed: 1798620388 - will randomize all specs

Will run 1 of 254 specs
...
[Feature: Basic] TCP && UDP Expose a TCP echo server [v1]
/home/antigravity/zhangxiangui40542/frp/test/e2e/v1/basic/basic.go:28
• [0.122 seconds]
...
Ran 1 of 254 Specs in 0.151 seconds
SUCCESS! -- 1 Passed | 0 Failed | 0 Pending | 253 Skipped
PASS

Ginkgo ran 1 suite in 2.330388156s
Test Suite Passed
```

> **提示**：`--` 前面是 Ginkgo 自身参数（`-v`、`-nodes=1`、`--focus`、`--label-filter`），`--` 后面是传递给 `test/e2e/e2e_test.go` 的 `flag` 参数（`-frpc-path`、`-frps-path`、`-log-level`、`-debug`）。

## 4. 深入一步：基准测试简介（`make bench` / `make bench-e2e`）

根据 [doc/agents/benchmark.md](../../doc/agents/benchmark.md)，frp 的性能测试分两级：

- **L1 微基准（`make bench`）**：调用 [hack/run-bench.sh](../../hack/run-bench.sh)，在 Go 测试进程内跑 `pkg/proto/wire`、`pkg/msg`、`server/proxy`、`pkg/util/net`、`pkg/util/vhost`、`pkg/metrics/*` 等内存基准（默认 6 轮 × 100ms），输出保存到 `.cache/bench/`（已 gitignore）。可用环境变量裁剪范围，并用 `benchstat` 对比前后版本：

  ```bash
  # 只跑 wire frame 基准
  BENCH_PKGS=./pkg/proto/wire BENCH_PATTERN='Conn(Read|Write)Frame' make bench

  # 对比两次结果（需先 go install golang.org/x/perf/cmd/benchstat@latest）
  make bench-compare OLD=old.bench NEW=new.bench
  ```

- **L2 端到端基准（`make bench-e2e-quick` / `make bench-e2e`）**：在真实 `frps` + `frpc` 进程上测 7 类场景——`tcp-throughput`、`rtt-ramp`、`slow-stream-mem`、`short-conn-cps`、`weak-net`（TCP/KCP/QUIC 弱网对比）、`http-qps`、`udp-pps`。`quick` 模式只在本机回环跑前两个常用场景，完整 Docker 模式会用 `tc netem` 模拟延迟与丢包。

## 5. 常见坑 & 排错

- **E2E 测试修改代码后没生效**：E2E 启动的是 `bin/frps` 和 `bin/frpc` **外部二进制**，不是直接跑 Go 源码！改完源码后一定要先重新 `make build` 再跑 `ginkgo`。
- **`--focus` 忘了转义方括号 `[`**：`--focus` 使用的是**正则表达式**，直接写 `[Feature: Basic]` 会被解析成字符类而匹配不到预期用例，要写成 `\[Feature: Basic\]`。
- **Ginkgo 版本不匹配报错**：如果全局安装了旧版 `ginkgo`（例如 `hack/run-e2e.sh` 默认安装的 `v2.23.4`），可能与 `go.mod` 的 `v2.34.0` 不兼容。建议改用 `go run github.com/onsi/ginkgo/v2/ginkgo` 或安装与 `go.mod` 一致的版本。
- **E2E 失败想看 frps/frpc 日志**：给测试参数加上 `-debug=true -log-level=trace`（对应 `make e2e-trace`），框架会在用例失败（或 `Debug=true`）时调用 `writeProcessDiagnostics` 打印渲染后的配置与进程输出。

## 6. 自测题

1. 为什么 E2E 测试里写了 `localPort = {{ .TCPEchoServerPort }}` 却不需要手动启动回显服务器？
   <details><summary>答案</summary><code>RenderTemplates</code> 会调用 [mockServers.addTemplateParams](../../test/e2e/framework/mockservers.go#L107-L120)，用正则扫描模板中引用的 mock 名称，按需启动对应的 <code>streamserver</code>/<code>httpserver</code> 并把实际监听端口填入模板参数；用例结束时在 <code>AfterEach</code> 里统一关闭。</details>

2. Ginkgo 多节点并行跑 E2E 时，怎么避免两个节点撞到同一个端口？
   <details><summary>答案</summary>[port.NewAllocator](../../test/e2e/pkg/port/port.go#L27-L57) 把 <code>10000–30000</code> 按每 4 个端口一块静态划分给各个并行节点（按 <code>mod = TotalParallelNode</code>、<code>index = CurrentNodeIndex-1</code> 取模），且分配前会通过 <code>isPortAvailable</code> 探测 TCP 和 UDP 是否真正空闲。</details>

3. 如果你在 `client/proxy/udp.go` 加了单元测试并执行 `go test ./client/proxy`，跑 `make test` 和直接跑 `go test -tags frps ./client/proxy` 会有什么区别？
   <details><summary>答案</summary><code>client/proxy/udp.go</code> 带有 <code>//go:build !frps</code>，传入 <code>-tags frps</code> 时该文件与对应测试会被跳过；而 <code>make test</code> 只传 <code>NOWEB_TAG</code>（不传 <code>frps</code>），因此会正常编译并运行客户端测试。</details>

4. 想把刚才跑过的 E2E 测试用例从 `examples.go` 换成只跑 `v1/basic/basic.go` 里的 TCP 用例，命令行参数应该怎么写？
   <details><summary>答案</summary>加上父级描述并转义方括号，例如：<code>--focus="\[Feature: Basic\] TCP && UDP Expose a TCP echo server" --label-filter=v1</code>。</details>

---

**下一阶段**：[第 14 章 服务端管理插件](../stage4-dev/14-server-plugin.md)
