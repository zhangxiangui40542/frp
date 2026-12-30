# Lab10：新增客户端插件 `echo_banner`

## 目标

练习修改 frp 源码新增一个客户端插件 `echo_banner`：每个通过代理进来的连接，先收到一行 `banner + "\n"`，之后所有数据原样回显。

> 本仓库的 frp 源码不会被教程修改；参考答案存放在 [`solution.patch`](solution.patch)，`run.sh` 会自动在临时 `git worktree` 中应用并验证，结束后立即清理。

## 端口分配（21000–21099）

| 端口 | 用途 |
|---|---|
| `21000` | `frps` 的 `bindPort` |
| `21010` | `echo_banner` 代理的 `remotePort` |
| `21011` | `frpc-invalid.toml` 中用于校验失败演示的端口（不会真正启动） |

## 分步实现指南（先自己写，再用 `solution.patch` 对照）

### 第 1 步：定义配置类型与注册

编辑 `pkg/config/v1/proxy_plugin.go`：

1. 新增常量：`PluginEchoBanner = "echo_banner"`。
2. 在 `clientPluginOptionsTypeMap` 中加入：`PluginEchoBanner: reflect.TypeFor[EchoBannerPluginOptions](),`。
3. 新增结构体 `EchoBannerPluginOptions`（包含 `Type`、`Banner` 字段），实现 `Complete()` 和 `Clone()`。

### 第 2 步：添加配置校验

编辑 `pkg/config/v1/validation/plugin.go`：

1. 在 `ValidateClientPluginOptions` 的 `switch` 中增加 `case *v1.EchoBannerPluginOptions:`。
2. 编写 `validateEchoBannerPluginOptions`，当 `c.Banner == ""` 时返回 `errors.New("banner is required")`。

### 第 3 步：实现插件逻辑

新建 `pkg/plugin/client/echo_banner.go`：

1. 顶部加上 build tag：`//go:build !frps`（`frps` 不需要编译客户端插件）。
2. 在 `init()` 中调用 `Register(v1.PluginEchoBanner, NewEchoBannerPlugin)`。
3. 实现 `Plugin` 接口的 `Name()`、`Handle(ctx, connInfo)` 和 `Close()`。
4. **关键责任**：`Handle` 必须关闭 `connInfo.Conn`（使用 `defer conn.Close()`），否则会泄漏连接。

### 第 4 步：编写单元测试

- `pkg/config/v1/validation/plugin_test.go`：测试 `Banner` 为空时返回 `banner is required`，非空时通过。
- `pkg/plugin/client/echo_banner_test.go`（同样加 `//go:build !frps`）：通过 `Create()` 获取插件，用 `net.Pipe()` 验证首行返回 banner、随后数据原样回显、对端关闭后 `Handle` 正常退出。

## 手动步骤（使用临时 worktree 验证）

```bash
# 1. 创建临时 worktree（不污染主工作区）
WT=$(mktemp -d /tmp/frp-lab10-XXXXXX)
git worktree add --detach "$WT" HEAD

# 2. 检查并应用 patch
git -C "$WT" apply --check tutorial/labs/lab10-client-plugin/solution.patch
git -C "$WT" apply tutorial/labs/lab10-client-plugin/solution.patch

# 3. 构建并运行单元测试
cd "$WT"
env CGO_ENABLED=0 go build -tags "frps,noweb" -o /tmp/frps-lab10 ./cmd/frps
env CGO_ENABLED=0 go build -tags "frpc,noweb" -o /tmp/frpc-lab10 ./cmd/frpc
go test -tags "noweb" -v ./pkg/plugin/client ./pkg/config/v1/validation

# 4. 清理 worktree（回到原仓库目录执行）
cd -
git worktree remove --force "$WT"
git worktree prune
```

或者直接一键跑自动化脚本：

```bash
cd tutorial/labs/lab10-client-plugin
./run.sh
./cleanup.sh
```

> 提示：不要用仓库根目录未修改的 `bin/frpc` 去 `verify` 本实验的 `frpc.toml`，因为它不认识 `echo_banner`；`run.sh` 会使用打完补丁后编译到 `.run/frpc` 的二进制。

## 预期输出

`./run.sh` 通过时会看到：

```text
[PASS] solution.patch 干净应用成功
[PASS] 构建完成 (.run/frps, .run/frpc)
[PASS] 单元测试通过
[PASS] 缺少 banner 时 frpc verify 正确报错
[PASS] 首行收到预期 banner
[PASS] 第二行收到数据回显
[PASS] Lab10 所有断言全部通过！
```

## 自检清单

- [ ] 主仓库 `git status` 除 `tutorial/` 外无任何改动
- [ ] `git worktree list` 结束后只剩主工作区
- [ ] `solution.patch` 可通过 `git apply --check`
- [ ] 缺失 `banner` 字段的 `frpc-invalid.toml` 被 `verify` 拒绝并提示 `banner is required`
- [ ] TCP 连接 21010 时首行先收到 `Welcome to frp lab10!` 再收到回显
- [ ] `./cleanup.sh` 正常清理 `.run/`

## 思考题

1. 为什么在 `pkg/plugin/client/echo_banner.go` 中不需要去修改 `client/proxy/proxy.go` 或某个全局插件列表就能让 `frpc` 识别新插件？

<details><summary>答案</summary>

因为 `client/proxy/proxy.go` 已经导入了 `github.com/fatedier/frp/pkg/plugin/client`。只要新文件位于该包内且编译时被包含（`!frps`），它的 `init()` 函数就会自动执行 `Register(v1.PluginEchoBanner, NewEchoBannerPlugin)`，把构造器注册进 `creators` map。

</details>

2. 如果忘了在 `pkg/plugin/client/echo_banner.go` 写 `//go:build !frps`，会发生什么？

<details><summary>答案</summary>

在 `make frps`（`-tags frps`）构建服务端二进制时，如果某个包被服务端间接引入，`echo_banner.go` 会被一起编译进 `frps`，增加二进制体积甚至引入只属于客户端的依赖；更严重的是如果依赖了仅 `!frps` 可见的符号，会导致 `frps` 编译失败。

</details>

3. 为什么 `frpc.toml` 没有配置 `localPort`，`frpc verify` 却没有报错？

<details><summary>答案</summary>

因为在 `pkg/config/v1/validation/proxy.go` 的 `validateProxyBaseConfigForClient` 中，只有当 `c.Plugin.Type == ""` 时才会校验 `localPort`。启用插件后流量交给插件处理，不需要配置本地端口。

</details>
