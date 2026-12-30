# Lab09：纯标准库 HTTP 服务端管理插件

## 目标

不修改 frp 源码，用纯 Go 标准库编写一个独立的 HTTP 插件服务（零外部依赖，自带 `go.mod`），通过 `[[httpPlugins]]` 接入 `frps`，实现三种典型能力：

1. **`Login` 鉴权**：仅允许白名单用户（`alice`、`bob`）登录，拒绝其他用户（如 `mallory`）。
2. **`NewProxy` 策略校验与内容改写**：拒绝 `remotePort < 10000` 的 TCP/UDP 代理；对合法代理向 `metas` 注入 `"approved_by": "lab09"`（返回 `unchange: false` + 改写后的 `content`）。
3. **`NewUserConn` 审计日志**：打印每次外部连接接入的 `reqid`、用户、代理名和来源地址。

## 端口分配（20900–20999）

| 端口 | 用途 |
|---|---|
| `20900` | `frps` 的 `bindPort` |
| `20901` | HTTP 插件服务监听端口（`/handler`） |
| `20902` | `frps` Dashboard API（用于观测注入后的 `metadatas`） |
| `20910` | 合法代理 `alice.lab09-ok` 的 `remotePort` |
| `6000` | 非法代理 `alice.lab09-bad-port` 的 `remotePort`（会被插件拒绝，不会真正监听） |
| `20950` | 本地测试 HTTP 服务 |

## 原理回顾

- `frps` 向插件发起 `POST http://127.0.0.1:20901/handler?version=0.1.0&op=<Op>`，并附带 `X-Frp-Reqid` 请求头。
- 本实验的 [`plugin/main.go`](plugin/main.go) 在改写 `NewProxy` 时使用 `map[string]any` 编解码，避免漏声明字段导致 `annotations`、`custom_domains` 等信息在回写时丢失。
- `frps` 收到改写后的 `NewProxy` 后，会调用 `UnmarshalFromMsg` 把 `m.Metas` 写入 `ProxyBaseConfig.Metadatas`，因此可以通过 Dashboard API v2（`GET /api/v2/proxies/alice.lab09-ok`）直接验证 `approved_by` 是否注入成功。

## 手动步骤

```bash
cd tutorial/labs/lab09-server-plugin

# 1. 编译插件（独立 Go 模块，不依赖 frp）
(cd plugin && go build -o ../.run/lab09-plugin .)

# 2. 启动本地 HTTP 服务（终端 1）
mkdir -p .run/www && echo "hello-lab09" > .run/www/index.html
python3 -m http.server 20950 --bind 127.0.0.1 --directory .run/www

# 3. 启动 HTTP 插件服务（终端 2）
./.run/lab09-plugin -addr 127.0.0.1:20901 -allow-users alice,bob -min-port 10000

# 4. 启动 frps（终端 3）
../../../bin/frps -c frps.toml

# 5. 验证场景 1：合法用户 + 合法端口（终端 4）
../../../bin/frpc -c frpc-ok.toml
# 另开终端访问穿透端口和 Dashboard API：
curl http://127.0.0.1:20910/
curl -u admin:admin http://127.0.0.1:20902/api/v2/proxies/alice.lab09-ok

# 6. 验证场景 2：非白名单用户被拒
../../../bin/frpc -c frpc-bad-user.toml

# 7. 验证场景 3：remotePort=6000 被拒
../../../bin/frpc -c frpc-bad-port.toml
```

也可以一键执行自动化验证：

```bash
./run.sh
./cleanup.sh
```

## 预期输出

执行 `./run.sh` 应看到类似输出：

```text
[PASS] 全部配置文件 verify 通过
[PASS] 插件编译成功
[PASS] 合法用户 + 合法端口代理穿透成功
[PASS] 插件日志记录了 NewUserConn
[PASS] NewUserConn 日志包含代理名 alice.lab09-ok
[PASS] Dashboard API v2 可观测到插件注入的 approved_by=lab09
[PASS] Dashboard API v2 保留了客户端原有 metadatas.env=dev
[PASS] 非白名单用户 frpc 退出码非 0 (1)
[PASS] 非白名单用户日志包含 reject_reason
[PASS] remotePort=6000 被插件拒绝且日志包含 reject_reason
[PASS] Lab09 所有断言全部通过！
```

插件日志 `.run/plugin.log` 中会打印类似：

```text
[Login] reqid=... user="alice" addr=127.0.0.1:... -> ALLOW
[NewProxy] reqid=... proxy=alice.lab09-ok type=tcp -> ALLOW (injected metas.approved_by=lab09)
[NewUserConn] reqid=... user="alice" proxy=alice.lab09-ok type=tcp remote_addr=127.0.0.1:...
[Login] reqid=... user="mallory" addr=127.0.0.1:... -> REJECT (not in whitelist)
[NewProxy] reqid=... proxy=alice.lab09-bad-port type=tcp remote_port=6000 -> REJECT (< 10000)
```

## 自检清单

- [ ] `plugin/` 目录只包含 `go.mod` 与 `main.go`，不依赖 `github.com/fatedier/frp`
- [ ] `curl http://127.0.0.1:20910/` 返回 `hello-lab09`
- [ ] `curl -u admin:admin http://127.0.0.1:20902/api/v2/proxies/alice.lab09-ok` 的 JSON 中同时存在 `"env":"dev"` 和 `"approved_by":"lab09"`
- [ ] `frpc-bad-user.toml` 退出且日志含 `not in whitelist`
- [ ] `frpc-bad-port.toml` 日志含 `remotePort must be >= 10000`
- [ ] `.run/plugin.log` 中出现 `[NewUserConn]` 记录
- [ ] 运行 `./cleanup.sh` 后没有残留进程或 `.run/` 目录

## 思考题

1. 为什么在 `handleNewProxy` 中要用 `map[string]any` 而不是只定义包含 `remote_port` 和 `metas` 的精简结构体来回写 `content`？

<details><summary>答案</summary>

当返回 `unchange: false` 时，`frps` 会把响应里的 `content` 整体反序列化到 `NewProxyContent` 并替换原来的消息。如果插件用一个精简结构体只解码了部分字段再回写，其他字段（如 `use_encryption`、`custom_domains`、`annotations`）会变成零值而被静默抹掉。使用 `map[string]any`（或完整复制所有字段的结构体）可以原样保留未修改的字段。

</details>

2. 如果 `frpc-ok.toml` 中没有设置 `metadatas.env = "dev"`，插件里的 `metas, ok := content["metas"].(map[string]any)` 会返回什么？为什么必须检查 `!ok || metas == nil`？

<details><summary>答案</summary>

因为 `msg.NewProxy.Metas` 的 JSON 标签带 `omitempty`，客户端未设置任何元数据时会省略 `metas` 字段（或传 `null`），此时 `ok` 为 `false` 或 `metas` 为 `nil`。不初始化直接赋值会触发 `panic: assignment to entry in nil map`。

</details>

3. 如果把 `frps.toml` 中 `proxy-auditor` 的 `addr` 改成一个未监听的端口，合法用户还能注册代理或建立用户连接吗？

<details><summary>答案</summary>

不能。在 `pkg/plugin/server/manager.go` 的 `handleMutableContent` 中，只要插件调用返回错误，`frps` 就会直接中断该操作并返回错误（fail-closed），因此生产环境必须把插件服务做成高可用并合理配置 `timeoutSeconds`。

</details>
