# 第 17 章 结业项目与贡献流程

> **学习目标**：通过一个完整的开放式项目串联“需求 → 源码设计 → 实现 → 单测/E2E → 质量检查 → PR 提交”，掌握给 frp 上游贡献代码的完整工程流程
> **预计用时**：4 小时以上
> **前置**：[第 14 章 服务端管理插件](14-server-plugin.md)、[第 15 章 客户端插件](15-client-plugin.md)、[第 16 章 编写 E2E 测试](16-write-e2e.md)

## 1. 为什么需要它

学完前三章，你已经分别演练了服务端插件、客户端插件和 E2E 测试。但真实二次开发或给开源项目提 PR 时，往往需要把**需求拆解、跨模块修改、边界测试、代码风格检查和规范提交**全部串联起来。本章提供 3 道难度递进的结业题目，并给出与本仓库 [`Makefile`](../../Makefile) 和 [`AGENTS.md`](../../AGENTS.md) 对齐的提交前检查清单。

## 2. 结业项目（3 选 1）

```mermaid
flowchart LR
  T["选择 1 个题目"] --> A["题目 A：按 metas 的配额/限流服务端插件<br/>(无需改 frp 源码)"]
  T --> B["题目 B：为代理类型新增 Prometheus 指标<br/>(Go 后端 + metrics 链路)"]
  T --> C["题目 C：Dashboard 增加信息/新 API<br/>(Go API + Vue3 前端)"]
  A --> Q["验证 & 提交前检查<br/>fmt / gci / lint / vet / test / e2e"]
  B --> Q
  C --> Q
```

### 题目 A：按 `metas` 的配额与限流服务端插件（推荐起步）

**需求**：
1. 在 [Lab12 starter](../labs/lab12-capstone/starter/) 基础上，读取客户端上报的 `metas["plan"]`（支持 `free` 和 `pro`，空值默认为 `free`，其余值在 `Login` 阶段拒绝）。
2. `NewProxy` 阶段限制单用户在线代理数量（例如 `free` 最多 1 个，`pro` 最多 10 个），超限返回 `reject: true` 与清晰原因；`CloseProxy` 释放对应配额，集合为空时删除 map key 避免内存泄漏。
3. `NewUserConn` 阶段按 `user` 或 `plan` 实现每秒连接数限流（如令牌桶或固定窗口），超限时拒绝连接。
4. 编写单元测试（用 `go test -race ./...` 验证并发安全）和一个端到端 shell 验证脚本。

**提示（涉及文件）**：
- 插件骨架：[`tutorial/labs/lab12-capstone/starter/main.go`](../labs/lab12-capstone/starter/main.go)
- 协议结构真值：[`pkg/plugin/server/types.go`](../../pkg/plugin/server/types.go#L21-L71)
- 服务端调用时机：[`server/control.go`](../../server/control.go#L802-L811)、[`server/control.go`](../../server/control.go#L871-L883)、[`server/proxy/proxy.go`](../../server/proxy/proxy.go#L320)

**评分要点**：
- `free` 建第 2 个代理被拒，关闭第 1 个后可重新创建（15 分）
- 非法 `plan` 登录被拒，缺失 `plan` 默认按 `free` 处理（10 分）
- 同一 `proxy_name` 重复上报不会重复扣配额（幂等性）（15 分）
- `NewUserConn` 限流准确且无数据竞争（`-race` 通过）（30 分）
- 单元测试覆盖正常、超限、并发与释放路径，附带一键验证脚本（30 分）

---

### 题目 B：为某代理类型新增 Prometheus 指标

**需求**：
1. 选择一种观测维度（例如统计 `tcp` / `udp` 代理的“累计新建代理次数”或“当前活跃端口数”或“UDP 丢包/拒绝连接数”），命名遵循 `frp_server_*` 规范。
2. 保证指标只通过 `metrics.Server` → `aggregate` → `prometheus` 链路采集，**不破坏**现有测试与无指标模式（`noopServerMetrics`）。
3. 使用 `metricsServer.port`（注：[`conf/frps_full_example.toml`](../../conf/frps_full_example.toml#L83-L91) 已提示 `enablePrometheus` 为 deprecated，推荐通过 `metricsServer.port` 暴露 `/metrics`）验证指标可读且标签低基数（避免把 `remote_addr`、`client_ip` 这类高基数值放进 label）。
4. 补充单元测试（参考 `pkg/metrics/prometheus/server_test.go`）与至少 1 条 E2E 用例。

**提示（涉及文件）**：
- 接口定义：[`server/metrics/metrics.go`](../../server/metrics/metrics.go#L7-L16)
- 聚合分发：[`pkg/metrics/aggregate/server.go`](../../pkg/metrics/aggregate/server.go#L26-L40)、[`L77-L123`](../../pkg/metrics/aggregate/server.go#L77-L123)
- Prometheus 注册与实现：[`pkg/metrics/prometheus/server.go`](../../pkg/metrics/prometheus/server.go#L51-L65)、[`L136`](../../pkg/metrics/prometheus/server.go#L136)、[`L234-L283`](../../pkg/metrics/prometheus/server.go#L234-L283)
- 内存统计同步实现（若扩展了接口）：[`pkg/metrics/mem/server.go`](../../pkg/metrics/mem/server.go)、[`pkg/metrics/mem/types.go`](../../pkg/metrics/mem/types.go#L83-L92)
- 触发点示例：[`server/control.go`](../../server/control.go#L900)、[`server/service.go`](../../server/service.go#L422)、[`L443`](../../server/service.go#L443)、[`L467`](../../server/service.go#L467)

**评分要点**：
- 指标命名、类型（Counter/Gauge）与 Help 描述准确，无高基数标签（20 分）
- `server/metrics`、`aggregate`、`mem`、`prometheus` 及测试桩同步更新且并发安全（30 分）
- 代理下线或重连后指标清理/更新语义正确（20 分）
- 单元测试 + 实测 `curl /metrics`（或 E2E）验证通过（30 分）

---

### 题目 C：Dashboard 增加展示字段或新 API

**需求**：
1. 在 `frps` Dashboard API v2 中扩展一个有价值的信息（例如在代理卡片上展示 `metadatas` 标签摘要，或新增 `GET /api/v2/proxies/summary` 按代理类型和状态统计数量）。
2. 如果修改前端界面，在 `web/frps` 中展示该信息（注意：当前 v0.73.0 的代理列表使用卡片组件 `ProxyCard.vue`，而非旧版表格列）。
3. 编写后端 Controller 单元测试（参考 `server/http/controller_v2_test.go`）并通过前端检查与构建。

**提示（涉及文件）**：
- 路由注册：[`server/api_router.go`](../../server/api_router.go#L42-L60)
- API v2 模型与处理器：[`server/http/model/v2.go`](../../server/http/model/v2.go#L76-L102)、[`server/http/controller_v2.go`](../../server/http/controller_v2.go#L221-L280)、[`L632-L646`](../../server/http/controller_v2.go#L632-L646)
- 内存统计类型：[`pkg/metrics/mem/types.go`](../../pkg/metrics/mem/types.go#L35-L47)
- 前端 API 与视图：[`web/frps/src/api/proxy.ts`](../../web/frps/src/api/proxy.ts)、[`web/frps/src/components/ProxyCard.vue`](../../web/frps/src/components/ProxyCard.vue#L1-L52)、[`web/frps/src/views/Proxies.vue`](../../web/frps/src/views/Proxies.vue#L46-L58)

**评分要点**：
- 新 API/字段保持向后兼容，不破坏现有 v1/v2 字段契约（20 分）
- 边界情况处理清晰（无代理、离线代理、空 `metadatas`、特殊字符 URL 编码）（20 分）
- 后端 `go test ./server/http/...` 覆盖充分（25 分）
- 前端通过 `make web-ci`（lint + unit test + build），界面整洁清晰（25 分）
- 构建带前端资源的二进制（去掉 `noweb`）实测访问成功（10 分）

## 3. 动手实验（起步脚手架）

进入 [Lab12：结业项目与起步脚手架](../labs/lab12-capstone/)：

- 运行 `./run.sh` 验证 `starter/` 插件可以编译并打通 `Login` / `NewProxy` / `NewUserConn` 回调；
- 按 README 里的自评清单完成你选定的题目。

```bash
cd tutorial/labs/lab12-capstone
./run.sh
./cleanup.sh
```

## 4. 贡献流程与提 PR 检查清单

如果后续你打算向 `fatedier/frp` 上游提交 PR，请按仓库 [`Makefile`](../../Makefile#L21-L60) 与 [`AGENTS.md`](../../AGENTS.md) 走完以下检查：

### 4.1 代码格式化、Lint 与测试

```bash
make fmt            # go fmt ./...
make gci            # 按 standard / default / prefix(github.com/fatedier/frp/) 整理 import
make fmt-more       # 可选：gofumpt -l -w . 更严格格式化
golangci-lint run   # 执行 .golangci.yml 中的综合静态检查
make vet            # go vet
make test           # 运行全部包的单元测试（带覆盖率）
make e2e            # 运行全部 Ginkgo E2E 测试（详见 hack/run-e2e.sh）
```

> 若修改了前端 `web/` 目录，还需执行 `make web-ci`（[`Makefile`](../../Makefile#L21-L22)）。

### 4.2 Commit Message 风格

查看本仓库近期 `git log -n 20 --oneline`，提交信息采用 **Conventional Commits** 前缀风格：

```text
fix(web/frps): preserve proxy names and client keys in dashboard links (#5787)
fix(metrics): do not count connections of a proxy's old type on its new type (#5788)
refactor(plugin): move HTTP null check to boundary and guard manager (#5802)
perf(udp): coalesce queued packets written to work connections (#5795)
chore(deps): upgrade github.com/fatedier/yamux to v0.4.2 (#5794)
docs: update Release.md for v0.73.0 (#5797)
```

常见前缀：`feat(scope):`、`fix(scope):`、`refactor(scope):`、`perf(scope):`、`test(scope):`、`docs:`、`chore(scope):`。保持主题行简短、英文小写、聚焦单一改动。

### 4.3 提交 PR 建议

1. Fork 上游仓库，从最新分支切出主题分支（不要直接在 `dev`/`main` 上改）。
2. PR 保持“小而聚焦”：一个 PR 解决一个问题，同时附带对应单测或 E2E 用例。
3. PR 描述写清楚：**背景/动机**、**改动方案**、**本地已跑过的验证命令与结果**。

## 5. 常见坑 & 排错

| 现象 | 原因 | 修复 |
|---|---|---|
| CI 报 import 顺序不合规 | 手动调整 import 未按三段式分组 | 执行 `make gci` |
| 本地 `make test` 通过但 CI 报 lint 错误 | 未运行 `golangci-lint run` | 在本地安装并运行与 CI 一致的 `golangci-lint` |
| 改了 `web/frps` 后运行 `bin/frps` 看不到新页面 | `web/frps/dist` 不存在时 `make build` 自动加了 `noweb` | 先跑 `make web`（或 `make frps-web`）再跑 `make frps` |
| `enablePrometheus` 告警 | 新版本已推荐改用独立 `metricsServer.port` | 配置 `metricsServer.addr`、`metricsServer.port` |

## 6. 自测题

1. `make gci` 对 import 分组有什么顺序要求？

<details><summary>答案</summary>

按 `Makefile` 第 37 行定义的三段顺序：先标准库（`standard`），再第三方库（`default`），最后本仓库自身包（`prefix(github.com/fatedier/frp/)`）。

</details>

2. 给 Prometheus 指标加标签时，为什么通常不应把 `client_ip` 或 `remote_addr` 作为 label？

<details><summary>答案</summary>

Prometheus 会为每组不同的 label 组合生成一条独立时间序列（高基数爆炸），会导致内存与磁盘占用迅速飙升、查询变慢。应只放有限集合的低基数维度（如 `type`、`name`）。

</details>

3. 如果你在本地修改了 `web/frps/src/` 并希望在 `bin/frps` 中生效，正确的构建顺序是什么？

<details><summary>答案</summary>

先执行 `make frps-web`（或 `make web`）生成 `web/frps/dist`，再执行 `make frps`（或 `make build`）。这样 Makefile 检测到 `dist` 目录存在后就不会附加 `noweb` build tag。

</details>

---
恭喜完成全部四阶段学习！返回 [教程首页](../README.md) 回顾整体路线图，或前往 [Lab12 结业项目](../labs/lab12-capstone/) 开始你的作品。
