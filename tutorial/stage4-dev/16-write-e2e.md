# 第 16 章 编写 E2E 测试

> **学习目标**：熟悉 frp 的 Ginkgo E2E 测试框架 API，学会仿照现有用例为新功能编写端到端测试，并掌握只跑单条用例的调试命令
> **预计用时**：1.5 小时
> **前置**：[第 13 章 测试体系](../stage3-source/13-testing.md)、[第 15 章 客户端插件](15-client-plugin.md)

## 1. 为什么需要它

单元测试能证明 `EchoBannerPlugin.Handle()` 在 `net.Pipe()` 上表现正确，却覆盖不了真实进程链路：

- TOML 配置文件能不能通过 `frpc` 启动加载和校验？
- `frpc` 与 `frps` 之间的控制连接、TLS、工作连接池有没有把自定义插件配置串联起来？
- 真实 TCP 套接字上的数据顺序、超时和进程退出是否符合预期？

**E2E（End-to-End）测试**会直接拉起编译好的 `frps` 和 `frpc` 二进制进程，模拟真实用户连接端口并做断言，是给 frp 提 PR 前最可靠的验收手段。

## 2. 概念讲解

### 2.1 类比：整车路试场

单元测试像台架测试（单独测发动机、刹车）；E2E 框架像一座自动化路试场——每条用例（`ginkgo.It`）进场前，`BeforeEach` 会自动划出一块独立车道（临时目录 + 不冲突的端口段），跑完后 `AfterEach` 负责停车熄火、回收车道；万一翻车，还会把行车记录仪（`frps`/`frpc` 日志）直接打印出来。

```mermaid
flowchart TD
  E["test/e2e/e2e_test.go<br/>匿名导入 v1/plugin"] --> D["ginkgo.Describe('[Feature: Client-Plugins]')"]
  D --> BE["BeforeEach<br/>创建临时目录与 MockServers"]
  BE --> IT["ginkgo.It('echo_banner')<br/>1. AllocPort<br/>2. RunProcesses(frps, frpc)<br/>3. 拨号并断言 banner + echo"]
  IT --> AE["AfterEach<br/>停止进程 / 失败时输出诊断日志 / 释放端口"]
```

### 2.2 用例如何被自动发现

[`test/e2e/e2e_test.go`](../../test/e2e/e2e_test.go#L19) 已经通过匿名导入引入了插件测试包：

```go
_ "github.com/fatedier/frp/test/e2e/v1/plugin"
```

因此，只要把新用例文件放进 `test/e2e/v1/plugin/`（例如 `echo_banner.go`）且包名为 `plugin`，其中的 `var _ = ginkgo.Describe(...)` 就会在启动时自动注册，**无需修改 `e2e_test.go`**。

### 2.3 核心 Framework API 速查

以下是 [`test/e2e/framework/`](../../test/e2e/framework/framework.go#L83-L92) 中最常用的方法（对应 [`client.go`](../../test/e2e/v1/plugin/client.go#L27-L89) 和 [`server.go`](../../test/e2e/v1/plugin/server.go#L18-L87) 的写法）：

| API | 来源 | 用途 |
|---|---|---|
| `framework.NewDefaultFramework()` | [`framework.go`](../../test/e2e/framework/framework.go#L83-L92) | 按 Ginkgo 并行节点自动切分 `10000–30000` 端口段并注册 `BeforeEach` / `AfterEach` |
| `f.AllocPort()` | [`framework.go`](../../test/e2e/framework/framework.go#L259-L264) | 分配一个空闲端口并在 `AfterEach` 回收（**只能在 `It` 或 setup 节点内调用**） |
| `f.RunProcesses(serverConf, []string{clientConf}, opts...)` | [`process.go`](../../test/e2e/framework/process.go#L49-L55) | 渲染配置模板、启动 `frps` 和 `frpc` 并等待就绪 |
| `WithReadyProxies` / `WithExpectClientExit` | [`process.go`](../../test/e2e/framework/process.go#L35-L46) | 自定义等待就绪的代理名，或断言非法客户端登录失败后退出 |
| `f.RunServer(portName, server)` | [`framework.go`](../../test/e2e/framework/framework.go#L273-L280) | 启动自定义 mock server 或测试用 HTTP 插件 server |
| `f.WriteTempFile(name, content)` | [`framework.go`](../../test/e2e/framework/framework.go#L286-L291) | 在用例专属临时目录生成文件（如证书、静态文件） |
| `f.PortByName(name)` / 模板占位符 | [`mockservers.go`](../../test/e2e/framework/mockservers.go#L17-L22) | 按需懒启动内置 mock（`TCPEchoServerPort`、`UDPEchoServerPort`、`UDSEchoServerAddr`、`HTTPSimpleServerPort`） |
| `consts.DefaultServerConfig` / `DefaultClientConfig` | [`consts.go`](../../test/e2e/framework/consts/consts.go#L10-L30) | 带 `{{ .PortServer }}` 与 `trace` 日志的最小配置模板 |
| `framework.NewRequestExpect(f)` | [`request.go`](../../test/e2e/framework/request.go#L48-L126) | 对 HTTP/HTTPS/TCP/UDP 发起请求并断言响应体或状态码 |
| `framework.ExpectNoError` / `ExpectEqual` / `ExpectTrue` | [`expect.go`](../../test/e2e/framework/expect.go#L8-L59) | Gomega 断言包装 |

### 2.4 仿写模式对比：`client.go` vs `echo_banner.go`

在 [`test/e2e/v1/plugin/client.go`](../../test/e2e/v1/plugin/client.go#L414-L458) 的 `tls2raw` 用例里，后端是 HTTP 服务，所以用 `framework.NewRequestExpect(f)` 发 HTTPS 请求并断言响应体。而 `echo_banner` 是自定义行协议（先主动吐出一行 banner，再回显输入），更适合直接 `net.DialTimeout` + `bufio.NewReader(conn).ReadString('\n')` 逐行验证先后顺序。

### 2.5 运行单个 E2E 用例

查看 [`hack/run-e2e.sh`](../../hack/run-e2e.sh#L54-L55) 可以知道，`ginkgo` 命令通过 `--` 把参数透传给测试二进制：

```bash
go run github.com/onsi/ginkgo/v2/ginkgo -nodes=1 --poll-progress-after=60s --focus="echo_banner" ./test/e2e -- \
  -frpc-path=/path/to/frpc -frps-path=/path/to/frps -log-level=debug -debug=false
```

> **版本细节提示**：[`hack/run-e2e.sh`](../../hack/run-e2e.sh#L7-L10) 在未安装 `ginkgo` 时会执行 `go install github.com/onsi/ginkgo/v2/ginkgo@v2.23.4`，但当前仓库 [`go.mod`](../../go.mod) 使用的是 `v2.34.0`。推荐用 `go run github.com/onsi/ginkgo/v2/ginkgo`（自动跟随 `go.mod`），或先手动安装与 `go.mod` 一致的版本。

想看全量日志排查失败时，可以把 `-debug=true -log-level=trace` 传给测试二进制。

## 3. 动手实验

进入 [Lab11：为 `echo_banner` 编写 Ginkgo E2E 测试](../labs/lab11-e2e-test/)：

- 逐行阅读 `e2e.patch` 中的 `test/e2e/v1/plugin/echo_banner.go`；
- 运行 `./run.sh`，它会在临时 `git worktree` 中依次打上 Lab10 的 `solution.patch` 与 Lab11 的 `e2e.patch`，编译二进制，并只执行 `--focus="echo_banner"` 这一条用例；
- 验证输出包含 `1 Passed` 且主工作区无残留 worktree。

```bash
cd tutorial/labs/lab11-e2e-test
./run.sh
./cleanup.sh
```

## 4. 深入一步：失败诊断与并行安全

- 如果某条用例断言失败，`framework.AfterEach`（[`framework.go`](../../test/e2e/framework/framework.go#L133-L135)）会自动调用 `writeProcessDiagnostics`，把对应 `frps` / `frpc` 渲染后的配置与控制台输出打印到报告里，省去反复复现的麻烦。
- 运行 `make e2e` 默认并发 16 个节点（`CONCURRENCY=16`），因此**绝对不要**在用例里写死端口号，也不要往固定 `/tmp/foo` 路径写文件，一律使用 `f.AllocPort()` 和 `f.WriteTempFile()`。

## 5. 常见坑 & 排错

| 现象 | 原因 | 修复 |
|---|---|---|
| `ginkgo --focus="xxx"` 瞬间通过但显示 `Ran 0 of ...` | 正则未匹配到任何 `Describe`/`It` 名称 | 核对字符串大小写，并在脚本里额外断言 `"1 Passed"` |
| `invalid configuration` 或 `unknown plugin type` | 忘记传 `-frpc-path`/`-frps-path`，测试二进制默认跑了仓库根目录旧的 `bin/frpc` | 显式传入打完补丁后构建的新二进制路径 |
| 多节点并行时端口偶发 `address already in use` | 把 `f.AllocPort()` 写在了 `Describe` 函数体而非 `It` 里，或写死了端口 | 移到 `It` 或 `BeforeEach` 中 |
| `ginkgo` 版本不匹配报错 | 使用了 `hack/run-e2e.sh` 安装的旧版 `v2.23.4` | 改用 `go run github.com/onsi/ginkgo/v2/ginkgo` |

## 6. 自测题

1. 为什么在 `ginkgo` 命令里，`-frpc-path` 和 `-frps-path` 必须放在 `--` 后面？

<details><summary>答案</summary>

`--` 之前的参数由 `ginkgo` CLI 自己解析（如 `-nodes`、`--focus`、`--label-filter`）；`--` 之后的参数原样传递给编译出来的 `e2e.test` 二进制，由 `test/e2e/e2e_test.go` 中的 `flag.Parse()` 解析。

</details>

2. 如果你写了一条测试 `Login` 插件拒绝登录的 E2E 用例，被拒的 `frpc` 会立即退出，调用 `f.RunProcesses` 时应该加哪个 Option？

<details><summary>答案</summary>

传入 `framework.WithExpectClientExit(clientIndex)`（参见 [`test/e2e/v1/plugin/server.go`](../../test/e2e/v1/plugin/server.go#L80)），同时在客户端配置里把 `loginFailExit = true`。否则 `RunProcesses` 会一直等待该客户端代理就绪直到超时失败。

</details>

3. 如果你想在新增的用例中使用仓库内置的 `TCPEchoServerPort` mock 服务，需要手动启动它吗？

<details><summary>答案</summary>

不需要。只要配置模板里出现 `{{ .TCPEchoServerPort }}`（或代码里调用 `f.PortByName(framework.TCPEchoServerPort)`），`MockServers` 就会自动懒启动并在 `AfterEach` 中关闭回收。

</details>

---
下一章：[第 17 章 结业项目与贡献流程](17-capstone.md)
