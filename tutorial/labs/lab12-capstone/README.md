# Lab12：结业项目与起步脚手架

## 目标

从 [第 17 章 结业项目与贡献流程](../../stage4-dev/17-capstone.md) 的 3 个题目中任选一题，独立完成设计、编码、单元测试、E2E 测试与提交前质量检查。

本目录提供**题目 A（按 `metas` 的配额/限流服务端插件）**的可编译起步骨架 [`starter/`](starter/)（不含完整答案，关键位置已标出 `TODO`），并占用端口段 `21200–21299`。

## 端口分配（21200–21299）

| 端口 | 用途 |
|---|---|
| `21200` | `frps` 的 `bindPort` |
| `21201` | `starter` 插件服务端口（`/handler`） |
| `21202` | `frps` Dashboard API |
| `21210` | 示例代理 `tenant-a.lab12-web` 的 `remotePort` |
| `21250` | 本地测试 HTTP 服务 |

## 目录说明

- [`starter/go.mod`](starter/go.mod)：独立 Go 模块 `frp-lab12-starter`（纯标准库，零外部依赖）
- [`starter/main.go`](starter/main.go)：含 `TODO` 的配额与限流插件骨架（已接入 `Login`、`NewProxy`、`CloseProxy`、`NewUserConn`）
- [`frps.toml`](frps.toml) / [`frpc.toml`](frpc.toml)：冒烟验证配置（`user = "tenant-a"`，`metadatas.plan = "free"`）
- [`run.sh`](run.sh) / [`cleanup.sh`](cleanup.sh)：编译并跑通骨架冒烟测试，验证插件能收到 4 种回调

## 起步步骤

1. 先运行一次冒烟测试，确认环境与骨架正常：

   ```bash
   cd tutorial/labs/lab12-capstone
   ./run.sh
   ./cleanup.sh
   ```

2. 若选择**题目 A（配额/限流服务端插件）**，直接复制 `starter/` 或在其中搜索 `TODO` 补全：
   - `Login`：校验 `metas["plan"]`（仅允许 `free` / `pro`）。
   - `NewProxy`：统计每个用户的在线代理数，超出配额返回 `reject: true` 和清晰的 `reject_reason`。
   - `CloseProxy`：释放配额，并在集合为空时清理 map key 防止内存泄漏。
   - `NewUserConn`：实现每租户 QPS 限流（例如令牌桶或固定窗口），并写并发单元测试（`go test -race ./...`）。
3. 若选择**题目 B（Prometheus 指标）**或**题目 C（Dashboard 字段/API）**，建议新建临时 `git worktree` 或独立分支开发，参考第 17 章给出的文件清单。

## 预期输出（骨架冒烟）

```text
[PASS] 配置文件 verify 通过
[PASS] starter 插件编译成功
[PASS] starter 骨架链路冒烟通过
[PASS] starter 收到 Login 请求
[PASS] starter 收到 NewProxy 请求
[PASS] starter 收到客户端上报的 metas.plan=free
[PASS] starter 收到 NewUserConn 请求
[PASS] Lab12 starter 冒烟验证通过！接下来请打开 starter/main.go 完成 TODO。
```

## 结业自评清单

- [ ] 核心需求全部实现，边界条件（并发、空 `metas`、重连、释放资源）处理正确
- [ ] 至少编写 1 组单元测试覆盖成功与拒绝/失败路径，并通过 `go test -race`
- [ ] （题目 B/C 或进阶）编写了对应的 Ginkgo E2E 用例并通过 `--focus`
- [ ] 若改动了 frp 源码，通过提交前检查：`make fmt`、`make gci`、`golangci-lint run`、`make vet`、`make test`
- [ ] 若改动了 `web/`，通过 `make web-ci`
- [ ] 写好了简短的设计说明与验证命令，模拟提 PR 的描述（符合 conventional commits 前缀）

## 思考题

1. 在 `starter/main.go` 中，如果 `frpc` 非正常断线（比如被 `kill -9`），`CloseProxy` 还会被调用吗？配额会永久泄漏吗？

<details><summary>答案</summary>

会调用。`server/control.go` 在控制连接断开、清理该 `Control` 下的所有代理时（`worker` 退出流程中的 `ctl.closeProxy(pxy)`），会使用生命周期更长的 `ctl.serviceCtx` 异步发起 `CloseProxy` 请求。不过如果插件本身发生过重启，内存里的配额会丢失，生产级插件通常会持久化或定期对账 Dashboard API。

</details>

2. 如果同一个 `frpc` 代理因为重连或重复 `NewProxy` 再次上报相同的 `proxy_name`，用 `map[string]struct{}` 计数相比单纯 `int++` 有什么好处？

<details><summary>答案</summary>

`map[string]struct{}` 天然具备幂等性：同一个 `proxy_name` 重复注册不会把计数加两次，配合 `CloseProxy` 删除 `proxy_name` 也不容易出现计数漂移。

</details>
