# 第 2 章 第一次穿透

> **学习目标**：能独立编写并校验最小 `frps.toml` / `frpc.toml`，在本机和 Docker 隔离网络中跑通第一次 TCP 穿透，并学会用 `frpc tcp` 快捷子命令临时开隧道
> **预计用时**：1.5 小时
> **前置**：[第 1 章 初识 frp](01-what-is-frp.md)

## 1. 为什么需要它

懂了原理以后，新手最容易卡在两个地方：

1. 配置文件里字段几十个，不知道**最少写哪几行**才能跑起来。
2. 本机测试时 `127.0.0.1` 到处都是，分不清到底是不是“真的穿过了网络隔离”。

这一章用最小配置先在本机跑通 **Lab01**，再用 Docker 两个隔离网络跑通 **Lab02**，亲眼验证“直连失败 → 穿透成功”。

## 2. 概念讲解

### 2.1 逐行讲解最小 `frps.toml`

以下是 [Lab01](../labs/lab01-local-tcp/frps.toml) 的完整服务端配置（仓库参考见 [conf/frps.toml](../../conf/frps.toml)）：

```toml
bindPort = 20100

log.to = "console"
log.level = "info"
```

| 行 | 含义与默认值 |
|---|---|
| `bindPort = 20100` | `frps` 监听客户端连接的端口；省略时默认 `7000`（见 [pkg/config/v1/server.go](../../pkg/config/v1/server.go#L116)）。`bindAddr` 省略时默认 `"0.0.0.0"`，即监听所有网卡。 |
| `log.to = "console"` | 日志打印到标准输出，方便在终端和 systemd/Docker 下直接查看（省略时默认也是 `"console"`）。 |
| `log.level = "info"` | 日志级别，可选 `trace`/`debug`/`info`/`warn`/`error`。排错时可临时调成 `debug` 或 `trace`。 |

### 2.2 逐行讲解最小 `frpc.toml`

以下是 [Lab01](../labs/lab01-local-tcp/frpc.toml) 的完整客户端配置：

```toml
serverAddr = "127.0.0.1"
serverPort = 20100

log.to = "console"
log.level = "info"

[[proxies]]
name = "web-http"
type = "tcp"
localIP = "127.0.0.1"
localPort = 20150
remotePort = 20110
```

| 行 | 含义与注意事项 |
|---|---|
| `serverAddr = "127.0.0.1"` | `frps` 所在地址（真实部署时填写公网 VPS 的 IP 或域名）。 |
| `serverPort = 20100` | 对应 `frps.toml` 里的 `bindPort`。 |
| `[[proxies]]` | TOML 的数组表（array of tables）语法，每写一个 `[[proxies]]` 就声明一条代理规则，可以写很多个。 |
| `name = "web-http"` | 代理的唯一名称；如果全局配置了 `user = "alice"`，注册到 `frps` 后会自动变成 `alice.web-http`。 |
| `type = "tcp"` | 最通用的四层转发类型，HTTP、SSH、数据库等基于 TCP 的协议都能用。 |
| `localIP = "127.0.0.1"` | 目标服务相对于 `frpc` 所在机器/容器的地址。省略时默认 `"127.0.0.1"`；如果服务在另一台内网主机上，就填那台主机的内网 IP 或主机名（如 Lab02 的 `"web"`）。 |
| `localPort = 20150` | 内网服务的端口。 |
| `remotePort = 20110` | 希望 `frps` 在公网一侧监听的端口。填 `0` 表示让 `frps` 随机分配一个空闲端口。 |

> **默认已开启 TLS**：你没有看到任何 `tls` 配置行，但自 v0.50.0 起 `frpc` 默认 `transport.tls.enable = true`（见 [pkg/config/v1/client.go](../../pkg/config/v1/client.go#L184-L187)），客户端和服务端之间会自动建立 TLS 加密通道。

### 2.3 `frpc` 与 `frps` 启动前好习惯：`verify`

改完任何 TOML，先执行一次静态校验，避免启动后才报错：

```bash
./bin/frps verify -c frps.toml
./bin/frpc verify -c frpc.toml
```

输出 `syntax is ok` 就说明字段名、类型和基础约束都通过了（注意默认 `--strict-config=true`，拼错字段名会直接报错）。

### 2.4 数据流视角看 Lab02 三角色拓扑

```mermaid
flowchart LR
  subgraph PUBLIC["public 网络（模拟公网）"]
    V["visitor"]
    S["frps<br/>:20200 / :20210"]
  end
  subgraph LAN["lan 网络（internal: true）"]
    W["web (:20250)"]
  end
  C["frpc<br/>双网卡：lan + public"]

  V -.->|"直连 web:20250 ❌"| W
  V -->|"访问 frps:20210 ✅"| S
  C -->|"出站连接 frps:20200"| S
  C -->|"内网连接 web:20250"| W
```

Lab02 用 Docker Compose 的 `internal: true` 把 `lan` 网络彻底隔离开，`visitor` 既不能直接路由到 `web`，也无法解析它；只有同时接入两个网络的 `frpc` 主动连上 `frps` 后，`visitor` 才能通过 `frps:20210` 访问到 `web`。

## 3. 动手实验

### 实验 A：[Lab01 本机 TCP 穿透](../labs/lab01-local-tcp/)

```bash
cd tutorial/labs/lab01-local-tcp
./run.sh
./cleanup.sh
```

建议再打开 [Lab01 README](../labs/lab01-local-tcp/README.md) 按手动步骤分 4 个终端运行一次，观察 `frps` 和 `frpc` 各自的日志：

- `frpc` 侧出现：`login to server success, get run id [...]` 和 `[web-http] start proxy success`。
- `curl http://127.0.0.1:20110/` 返回 `hello-frp-lab01`。

### 实验 B：[Lab02 Docker 三角色拓扑](../labs/lab02-docker-topology/)

```bash
cd tutorial/labs/lab02-docker-topology
./run.sh
./cleanup.sh
```

确认输出包含：
- `[PASS] visitor 无法直连内网 web:20250（隔离生效）`
- `[PASS] visitor 经 frps:20210 访问成功`
- `[PASS] 宿主机经 127.0.0.1:20210 访问成功`

## 4. 深入一步：免配置文件的快捷子命令

临时想把某个本地端口暴露出去 5 分钟，懒得新建 `frpc.toml` 时，`frpc` 为每种代理类型都提供了命令行子命令（定义在 [cmd/frpc/sub/proxy.go](../../cmd/frpc/sub/proxy.go#L31-L71)）：`tcp`、`udp`、`http`、`https`、`tcpmux`、`stcp`、`sudp`、`xtcp`。

例如复用 Lab01 的 `frps`（`20100`）和本地服务（`20150`）：

```bash
./bin/frpc tcp \
  -s 127.0.0.1 -P 20100 \
  -n web-quick \
  -i 127.0.0.1 -l 20150 \
  -r 20110
```

常用参数对照（完整列表看 `./bin/frpc tcp --help`）：

- `-s` / `--server-addr`：`frps` 地址（默认 `127.0.0.1`）
- `-P` / `--server-port`：`frps` 端口（默认 `7000`）
- `-t` / `--token`：鉴权 token
- `-n` / `--proxy-name`：代理名称
- `-i` / `--local-ip`：本地服务地址（默认 `127.0.0.1`）
- `-l` / `--local-port`：本地服务端口
- `-r` / `--remote-port`：远程暴露端口
- `--ue` / `--uc`：开启传输加密 / 压缩

同样地，`stcp` / `sudp` / `xtcp` 还带了 `visitor` 二级子命令（例如 `frpc stcp visitor --help`）。

## 5. 常见坑 & 排错

- **报错 `unknown field`**：默认开启 `--strict-config=true`，最常见原因是把字段名写成旧版 INI 的下划线风格（如 `server_addr` 应为 `serverAddr`，`local_port` 应为 `localPort`）。
- **Docker 中把 `localIP` 写成了 `127.0.0.1`**：在 Lab02 里 `frpc` 和 `web` 是两个容器，`frpc` 的 `127.0.0.1` 指向它自己；必须写服务名 `web` 或内网 IP。
- **报错 `port already used`**：上一个实验没清理，或端口被其他程序占用了。执行 `./cleanup.sh` 或 `ss -ltnp | grep 20110` 检查。
- **忘记 `frpc verify` 传的是 `frpc.toml`**：`frps` 和 `frpc` 配置不能混用，且默认不传 `-c` 时 `frpc` 会尝试读取 `./frpc.ini`（历史默认值，见 `./bin/frpc --help`）。养成显式传 `-c <file>.toml` 的习惯。

## 6. 自测题

1. `frpc.toml` 中如果把 `[[proxies]]` 写成 `[proxies]` 会发生什么？
<details><summary>答案</summary>
在 TOML 语法中，`[proxies]` 定义的是单个表（map），而 `ClientConfig.Proxies` 是切片（数组），必须用双括号 `[[proxies]]` 表示数组表。写成单括号会在 `frpc verify` 解析配置时报错。
</details>

2. `localIP = "127.0.0.1"` 和 `localIP = "192.168.1.50"` 有什么区别？内网机器一定要和目标服务在同一台主机上吗？
<details><summary>答案</summary>
不需要。只要 `frpc` 所在机器能通过内网访问到 `192.168.1.50:localPort`，就能替整个局域网里的其它设备（如 NAS、打印机、另一台开发机）做穿透。
</details>

3. 如果 `frpc` 想暴露多条服务，用 `frpc tcp` 快捷命令还是 TOML 配置文件？
<details><summary>答案</summary>
用 TOML 配置文件。`frpc tcp` 只支持单条代理（`cmd/frpc/sub/proxy.go` 中的 `Short: "Run frpc with a single tcp proxy"`）；多条代理、热重载（`reload`）、客户端插件等能力都需要配置文件。
</details>

---

**下一章**：[第 3 章 代理类型全景](03-proxy-types.md)
