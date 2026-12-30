# 第 14 章 服务端管理插件

> **学习目标**：理解 `frps` 的 HTTP 管理插件协议、六种 `op` 的触发时机与修改能力、插件调用链与超时/取消行为，并用纯 Go 标准库写出一个可运行的插件服务
> **预计用时**：2 小时
> **前置**：[第 11 章 一次请求的源码之旅](../stage3-source/11-request-journey.md)、[第 12 章 配置系统](../stage3-source/12-config-system.md)

## 1. 为什么需要它

在真实的多租户或企业部署中，你可能希望给 `frps` 加上这些规则：

- 只有公司账号白名单里的 `user` 才能登录；
- 禁止用户申请 `< 10000` 的敏感端口，或者强制把 `remote_port` 分配到指定范围；
- 记录每个外部用户连入代理的审计日志，或者做连接频率限制；
- 给通过审核的代理注入一个元数据标签（例如 `approved_by`），供下游插件或管理平台使用。

如果为了每个业务策略都去 fork 并修改 `frps` 源码，升级版本会非常痛苦。`frps` 的**服务端管理插件**（HTTP Manage Plugin）就是为此设计的：把鉴权、策略校验、审计、配额等逻辑放到一个**独立进程**里，通过 HTTP + JSON RPC 接入 `frps`。

## 2. 概念讲解

### 2.1 类比：门口的保安 + 审批窗口

你可以把 `frps` 想象成一栋办公楼，`httpPlugins` 是物业外包的安保与审批系统。每当发生关键事件（访客登记 `Login`、申请开新窗口 `NewProxy`、外部顾客进门 `NewUserConn` 等），`frps` 都会拿着一张 JSON 工单（`Request`）敲一下插件的 HTTP 接口，等它给出三种答复之一：

1. **拒绝**（`reject: true`）：附带 `reject_reason`，`frps` 立刻中止本次操作；
2. **放行且不改动**（`reject: false, unchange: true`）：继续用原请求内容执行；
3. **放行并改写**（`reject: false, unchange: false` + 新的 `content`）：`frps` 用返回的新内容替换原消息，再交给下一个插件或后续流程。

```mermaid
sequenceDiagram
  participant C as frpc
  participant S as frps
  participant M as "plugin.Manager"
  participant P1 as "插件 1 (user-manager)"
  participant P2 as "插件 2 (proxy-auditor)"

  C->>S: "Login / NewProxy / ..."
  S->>M: "调用对应方法（生成 reqid）"
  M->>P1: "POST /handler?version=0.1.0&op=NewProxy<br/>Header: X-Frp-Reqid"
  P1-->>M: "200 OK {reject:false, unchange:false, content:{...}}"
  Note over M: "用 P1 返回的 content 覆盖当前内容"
  M->>P2: "POST /handler?version=0.1.0&op=NewProxy"
  P2-->>M: "200 OK {reject:false, unchange:true}"
  M-->>S: "返回最终 content"
  S-->>C: "NewProxyResp"
```

### 2.2 `[[httpPlugins]]` 配置字段

配置结构体定义在 [`HTTPPluginOptions`](../../pkg/config/v1/common.go#L149-L162)，校验逻辑在 [`ValidateServerConfig`](../../pkg/config/v1/validation/server.go#L64-L71)，完整示例见 [`conf/frps_full_example.toml`](../../conf/frps_full_example.toml#L173-L185)：

```toml
[[httpPlugins]]
name = "user-manager"
addr = "127.0.0.1:9000"
path = "/handler"
ops = ["Login"]
timeoutSeconds = 30
# tlsVerify = true  # 使用 https:// 时建议开启证书校验
```

| 字段 | 说明 | 默认值 / 校验 |
|---|---|---|
| `name` | 插件名称，用于日志标识 | 字符串 |
| `addr` | 插件地址，不带 scheme 时默认拼 `http://`；使用 TLS 需显式写 `https://`（见 [`http.go`](../../pkg/plugin/server/http.go#L46-L49)） | 必填 |
| `path` | POST 请求路径，直接拼在 `addr` 后面 | 例如 `"/handler"` |
| `ops` | 订阅的操作列表，合法值由 [`SupportedHTTPPluginOps`](../../pkg/config/v1/validation/validation.go#L55-L62) 限定 | 6 种 op 的子集 |
| `tlsVerify` | 对 `https://` 插件是否校验证书（见 [`http.go`](../../pkg/plugin/server/http.go#L54-L56)） | **`false`**（默认跳过校验！） |
| `timeoutSeconds` | 单次请求超时（含读取响应体）；`0` 或省略表示 30s，负数校验失败 | `30` |

### 2.3 请求与响应 JSON 结构

结构体真值定义在 [`pkg/plugin/server/types.go`](../../pkg/plugin/server/types.go#L21-L71) 和 [`pkg/plugin/server/plugin.go`](../../pkg/plugin/server/plugin.go#L21-L36)：

- **请求**：`POST <addr><path>?version=0.1.0&op=<Op>`
  - 请求头：`Content-Type: application/json`、`X-Frp-Reqid: <reqid>`（由 [`tracer.go`](../../pkg/plugin/server/tracer.go#L27-L34) 透传）
  - 请求体：

    ```json
    {
      "version": "0.1.0",
      "op": "Login",
      "content": { ... }
    }
    ```

- **响应**（HTTP 状态码必须为 `200`，否则视为失败，见 [`http.go`](../../pkg/plugin/server/http.go#L120-L123)）：

  ```json
  {
    "reject": false,
    "reject_reason": "",
    "unchange": true,
    "content": { ... }
  }
  ```

> **文档勘误提醒**：仓库自带的 [`doc/server_plugin.md`](../../doc/server_plugin.md#L64) 示例里把 `"unchange"` 误写成了字符串 `"false"`，实际源码 [`Response`](../../pkg/plugin/server/types.go#L27-L32) 中它是 **`bool`** 类型，必须写 `"unchange": false`。

### 2.4 六种 `op` 的触发时机与能力对比

核实源码调用点后，六种 `op` 的真实行为如下：

| `op` | 触发位置 | 能否 `reject` | 修改 `content` 是否生效 | 说明与注意事项 |
|---|---|---|---|---|
| `Login` | [`server/service.go`](../../server/service.go#L597-L601) | 能 | 生效 | 在 `RegisterControl` 前调用；额外带有 `client_address` |
| `NewProxy` | [`server/control.go`](../../server/control.go#L871-L883) | 能 | 生效 | `content.metas` 会经 [`UnmarshalFromMsg`](../../pkg/config/v1/proxy.go#L192) 写入 `ProxyBaseConfig.Metadatas`，可在 Dashboard API v2 中看到 |
| `CloseProxy` | [`server/control.go`](../../server/control.go#L802-L811) | **不能** | **不能** | 仅通知，在独立 goroutine 中异步调用；[`manager.go`](../../pkg/plugin/server/manager.go#L143-L163) 忽略返回值 |
| `Ping` | [`server/control.go`](../../server/control.go#L909-L919) | 能 | 生效 | 在 `VerifyPing` 前调用；代理数/客户端数大时频率较高 |
| `NewWorkConn` | [`server/service.go`](../../server/service.go#L1100-L1108) | 能 | 生效 | 在匹配 `run_id` 后、`VerifyNewWorkConn` 前调用 |
| `NewUserConn` | [`server/proxy/proxy.go`](../../server/proxy/proxy.go#L307-L324) | 能 | **不生效** | 调用处丢弃了 `retContent`（`_, err := rc.PluginManager.NewUserConn(...)`）；由 `startCommonTCPListenersHandler` 触发，覆盖 `tcp`、`https`、`tcpmux`、`stcp` 和 `sudp` |

> 小提示：[`doc/server_plugin.md`](../../doc/server_plugin.md#L200) 只列了 `tcp`、`stcp`、`https`、`tcpmux`，但在当前代码里 [`sudp.go`](../../server/proxy/sudp.go#L44) 也复用了 [`startVisitorListener`](../../server/proxy/proxy.go#L221) → [`startCommonTCPListenersHandler`](../../server/proxy/proxy.go#L240-L263)，因此同样会触发 `NewUserConn`。

### 2.5 调用链路与失败策略（[`manager.go`](../../pkg/plugin/server/manager.go#L73-L112)）

`frps` 启动时在 [`server/service.go`](../../server/service.go#L227-L231) 把所有 `cfg.HTTPPlugins` 注册进 `svr.pluginManager`：

1. [`Register`](../../pkg/plugin/server/manager.go#L114-L133) 按 `IsSupport(op)` 把插件分别挂到 6 个切片里，**保持配置顺序**。
2. 除了 `CloseProxy` 外，其余 5 个 op 都走泛型函数 [`handleMutableContent`](../../pkg/plugin/server/manager.go#L73-L112)：
   - 每次调用生成一个随机 `reqid`，写入 `xlog` 前缀和 HTTP 头 `X-Frp-Reqid`；
   - 按顺序串行调用所有插件，**fail-fast + fail-closed**：只要某个插件返回网络错误、非 200 状态码、响应体超过 4 MiB（[`maxResponseBodySize`](../../pkg/plugin/server/http.go#L36)）、`res == nil`、或者 `unchange == false && content == nil`（[`http.go`](../../pkg/plugin/server/http.go#L94-L96)），就会中断后续插件并直接拒绝该操作；
   - 错误日志级别：`NewUserConn` 记为 `Info`，其余 4 个可变操作记为 `Warn`。

## 3. 动手实验

进入 [Lab09：纯标准库 HTTP 服务端管理插件](../labs/lab09-server-plugin/)：

- 用零外部依赖的纯 Go 标准库实现 `/handler`；
- 实现 `Login` 用户名白名单、`NewProxy` 端口下限校验与 `metas.approved_by = "lab09"` 注入、`NewUserConn` 访问审计；
- 在 `run.sh` 中同时验证合法穿透、非白名单登录被拒、`remotePort=6000` 被拒、`NewUserConn` 日志以及 Dashboard API v2 中的 `approved_by` 字段。

```bash
cd tutorial/labs/lab09-server-plugin
./run.sh
./cleanup.sh
```

## 4. 深入一步：超时、Context 取消与安全建议

### 4.1 Context 生命周期与超时

[`server/control_plugin_test.go`](../../server/control_plugin_test.go#L78-L193) 验证了各类插件调用的取消边界：

- `Ping` / `NewProxy` / `NewWorkConn` 使用 `ctl.ctx`：一旦客户端断开或被同 `run_id` 重连替换，飞行中的 HTTP 请求会立刻被取消。
- `NewUserConn` 使用代理自身的 `ctx`：代理关闭时会取消未完成的请求。
- `Login` 使用 `svr.ctx`：只有在 `frps` 停机时取消。
- **`CloseProxy` 使用 `ctl.serviceCtx`**：即使客户端断开或被替换，通知依然会继续发完，直到 `frps` 关闭。
- 单次 HTTP 请求还受 `timeoutSeconds`（默认 30s）限制，且响应体上限为 4 MiB（[`http.go`](../../pkg/plugin/server/http.go#L124-L130)）。

### 4.2 生产安全建议

1. **开启 HTTPS 并显式设置 `tlsVerify = true`**：默认 `tlsVerify = false` 会设置 `InsecureSkipVerify: true`，容易遭受中间人篡改审批结果。
2. **最小暴露面**：插件服务只监听 `127.0.0.1` 或内网 VPC，不要直接暴露公网。
3. **不要盲目信任 `metas`**：`metas` 由客户端填写，应将其视为不可信输入；如果插件校验失败，注意 `detailedErrorsToClient = true` 时会把 `reject_reason` 原样返回给 `frpc`，**不要在 `reject_reason` 里泄露内部堆栈或密钥**。
4. **控制高频 op 压力**：`CloseProxy` 在客户端批量下线时会按代理数逐个发请求，`Ping` 和 `NewUserConn` 也是高频路径；插件应保持无状态或做好限流与连接池复用（`frps` 侧已配置 `MaxIdleConnsPerHost = 100`，见 [`http.go`](../../pkg/plugin/server/http.go#L52)）。
5. **改写 `content` 时保留未知字段**：用 `map[string]any` 或完整结构体反序列化后再回写，避免漏掉新版本字段（如 `annotations`）。

## 5. 常见坑 & 排错

| 现象 | 原因 | 排查/修复 |
|---|---|---|
| 插件返回 `unchange: false` 后 `frps` 报错 `unchange is false but content is null` | 响应 JSON 缺少 `content` 或为 `null` | 要么设为 `unchange: true`，要么返回完整的 `content` 对象 |
| 插件返回 `"unchange": "false"` 报 JSON 反序列化错误 | 照抄了 `doc/server_plugin.md` 第 64 行的笔误 | 改成布尔值 `"unchange": false` |
| 代理改写后 `custom_domains`、`use_encryption` 等字段神秘消失 | 插件用了精简结构体回写，未声明字段变成零值 | 改用 `map[string]any` 保留所有字段（参考 Lab09） |
| 找不到 `approved_by` 在 `/api/proxy/tcp` 里 | v1 API 不返回 `metadatas` | 改查 v2 API：`GET /api/v2/proxies/<user>.<name>`（[`controller_v2.go`](../../server/http/controller_v2.go#L635)） |
| HTTP 代理没触发 `NewUserConn` | `HTTPProxy` 走 `vhost.HTTPReverseProxy`，不调用 `startCommonTCPListenersHandler` | 目前 `NewUserConn` 仅在 TCP 监听器路径触发 |

## 6. 自测题

1. 两个插件都订阅了 `NewProxy`：插件 A 把 `remote_port` 改为 `20001` 并返回 `unchange: false`；插件 B 只校验不修改，返回 `unchange: true`。最终 `frps` 使用的 `remote_port` 是多少？

<details><summary>答案</summary>

`20001`。在 `handleMutableContent` 中，插件 A 返回 `unchange: false` 后 `content = next`，插件 B 收到的是已经改为 `20001` 的内容；插件 B 返回 `unchange: true` 不会回滚 `content`，因此最终仍是 `20001`。

</details>

2. 如果插件在 `NewUserConn` 中返回 `unchange: false` 并修改了 `proxy_name`，会对连接转发产生影响吗？如果返回 `reject: true` 呢？

<details><summary>答案</summary>

修改 `proxy_name` **不会**产生影响，因为 `server/proxy/proxy.go#L320` 丢弃了 `NewUserConn` 返回的 `retContent`；但返回 `reject: true` **会**关闭用户连接，因为调用处检查了 `err != nil`。

</details>

3. 为什么 `CloseProxy` 调用使用的是 `ctl.serviceCtx` 而不是 `ctl.ctx`？

<details><summary>答案</summary>

`CloseProxy` 往往是在客户端断线或被新连接替换时才触发的，此时 `ctl.ctx` 已经被取消了。使用生命周期持续到整个 `frps` 退出的 `ctl.serviceCtx`，才能保证断线清理通知不会在发出瞬间就被自己取消。

</details>

---
下一章：[第 15 章 客户端插件](15-client-plugin.md)
