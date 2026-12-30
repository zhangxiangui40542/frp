# Lab11：为 `echo_banner` 编写 Ginkgo E2E 测试

## 目标

仿照 `test/e2e/v1/plugin/client.go`，为 Lab10 的 `echo_banner` 客户端插件编写一条端到端（E2E）测试用例，并用 `ginkgo --focus` 只跑这一条。

> 端口说明：E2E 测试的端口全部由 `framework.NewDefaultFramework()` 自动分配（默认范围 `10000–30000`），测试结束时在 `AfterEach` 自动释放并停止所有进程。

## 逐行讲解 `test/e2e/v1/plugin/echo_banner.go`

完整的用例保存在 [`e2e.patch`](e2e.patch) 中：

```go
package plugin                                          // 与 client.go 同包，e2e_test.go 已匿名导入该包，无需再注册

import (
	"bufio"
	"fmt"
	"net"
	"time"

	"github.com/onsi/ginkgo/v2"

	"github.com/fatedier/frp/test/e2e/framework"
	"github.com/fatedier/frp/test/e2e/framework/consts"
)

var _ = ginkgo.Describe("[Feature: Client-Plugins]", ginkgo.Label("v1"), func() {
	f := framework.NewDefaultFramework()                // 注册 BeforeEach/AfterEach，创建临时目录和端口分配器

	ginkgo.It("echo_banner", func() {                   // 用例名称，"echo_banner" 方便用 --focus 精确匹配
		serverConf := consts.DefaultServerConfig        // 默认 frps 配置（含 bindPort = {{ .PortServer }} 和 trace 日志）
		remotePort := f.AllocPort()                     // 必须在 It 内分配端口，AfterEach 会自动回收
		banner := "hello-e2e-banner"
		clientConf := consts.DefaultClientConfig + fmt.Sprintf(`
		[[proxies]]
		name = "echo-banner"
		type = "tcp"
		remotePort = %d
		[proxies.plugin]
		type = "echo_banner"
		banner = "%s"
		`, remotePort, banner)

		f.RunProcesses(serverConf, []string{clientConf}) // 渲染模板、启动 frps 和 frpc 并等待代理就绪

		conn, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", remotePort), 5*time.Second)
		framework.ExpectNoError(err)                    // 断言拨号成功，失败时框架会自动打印 frps/frpc 日志
		defer conn.Close()
		framework.ExpectNoError(conn.SetDeadline(time.Now().Add(5 * time.Second)))

		reader := bufio.NewReader(conn)
		gotBanner, err := reader.ReadString('\n')       // 第一行必须是 banner + "\n"
		framework.ExpectNoError(err)
		framework.ExpectEqual(gotBanner, banner+"\n")

		payload := consts.TestString + "\n"             // 复用框架常量作为回显测试载荷
		_, err = conn.Write([]byte(payload))
		framework.ExpectNoError(err)

		gotEcho, err := reader.ReadString('\n')         // 第二行必须原样回显
		framework.ExpectNoError(err)
		framework.ExpectEqual(gotEcho, payload)
	})
})
```

## 手动步骤

```bash
# 1. 创建临时 worktree 并依次打上两个 patch
WT=$(mktemp -d /tmp/frp-lab11-XXXXXX)
git worktree add --detach "$WT" HEAD
git -C "$WT" apply tutorial/labs/lab10-client-plugin/solution.patch
git -C "$WT" apply tutorial/labs/lab11-e2e-test/e2e.patch

# 2. 构建打了补丁的二进制
cd "$WT"
env CGO_ENABLED=0 go build -tags "frps,noweb" -o /tmp/frps-lab11 ./cmd/frps
env CGO_ENABLED=0 go build -tags "frpc,noweb" -o /tmp/frpc-lab11 ./cmd/frpc

# 3. 运行单个 E2E 用例（注意：-- 之后的参数传给测试二进制）
go run github.com/onsi/ginkgo/v2/ginkgo -nodes=1 --poll-progress-after=60s --focus="echo_banner" ./test/e2e -- \
  -frpc-path=/tmp/frpc-lab11 -frps-path=/tmp/frps-lab11 -log-level=debug -debug=false

# 4. 清理 worktree
cd -
git worktree remove --force "$WT"
git worktree prune
```

或者一键运行自动化脚本：

```bash
cd tutorial/labs/lab11-e2e-test
./run.sh
./cleanup.sh
```

> 说明：`hack/run-e2e.sh` 在未安装 `ginkgo` 时会尝试安装 `v2.23.4`，而当前仓库 `go.mod` 使用的是 `github.com/onsi/ginkgo/v2 v2.34.0`。因此 `run.sh` 在本机没有 `ginkgo` 命令时改用 `go run github.com/onsi/ginkgo/v2/ginkgo`，保证版本与 `go.mod` 一致。

## 预期输出

```text
[PASS] 两个 patch 均干净应用成功
[PASS] 构建完成 (.run/frps, .run/frpc)
...
Ran 1 of ... Specs in ... seconds
SUCCESS! -- 1 Passed | 0 Failed | ...
[PASS] 断言恰有 1 条 echo_banner E2E 用例通过
[PASS] Lab11 所有断言全部通过！
```

## 自检清单

- [ ] `e2e.patch` 与 `solution.patch` 均能干净 `git apply --check`
- [ ] 没有修改 `test/e2e/e2e_test.go` 也自动发现了新用例
- [ ] `ginkgo --focus="echo_banner"` 精确运行并显示 `1 Passed`
- [ ] 结束时主仓库 `git worktree list` 只剩主工作区
- [ ] `./cleanup.sh` 正常清理 `.run/`

## 思考题

1. 为什么在 `test/e2e/v1/plugin/echo_banner.go` 中不需要去 `test/e2e/e2e_test.go` 新增 import 就能被 Ginkgo 发现？

<details><summary>答案</summary>

因为 `test/e2e/e2e_test.go` 第 19 行已经匿名导入了 `_ "github.com/fatedier/frp/test/e2e/v1/plugin"`。新文件位于同一个 Go 包 `plugin` 中，其中的 `var _ = ginkgo.Describe(...)` 包级变量会在程序初始化时自动注册用例。

</details>

2. 如果把 `remotePort := f.AllocPort()` 写在 `ginkgo.Describe` 的函数体里（而不是 `ginkgo.It` 或 `BeforeEach` 里），会出什么问题？

<details><summary>答案</summary>

`framework.go` 的注释明确警告过：`Describe` 函数体在构建测试树时就会执行，而 `AfterEach` 会在**第一条** `It` 结束后释放所有 `allocatedPorts`。后续用例如果继续使用捕获到的旧端口号，就会与其他并行用例发生端口冲突。

</details>

3. 为什么 `run.sh` 除了判断 `ginkgo` 退出码为 0 之外，还要额外断言输出包含 `"1 Passed"`？

<details><summary>答案</summary>

如果 `--focus` 拼写错误匹配到了 0 条用例，`ginkgo` 默认仍会以退出码 0 结束（假阳性）。断言 `"1 Passed"` 可以确保用例真的被执行并通过了。

</details>
