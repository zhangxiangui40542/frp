# Lab 06：观测、运维与客户端插件

## 目标

一次演练 frp 日常运维最常用的五件事：

1. `frps` Dashboard API（`webServer`，端口 `20601`）
2. `frps` 独立指标与探活端口 `metricsServer`（端口 `20603`：免认证 `/healthz` + 独立认证的 Prometheus `/metrics`）
3. `frpc` admin UI / CLI（`webServer`，端口 `20602`，配合 `frpc status`）
4. 无重启热重载（修改配置后执行 `frpc reload`）
5. 客户端插件 `static_file`（无需单独启动 Web 服务器即可对外提供静态文件下载）

> **关于 `enablePrometheus` 与 `metricsServer.*`**：在 frp v0.73.0 中，`enablePrometheus = true` 已废弃（仅在 `webServer` 端口暴露 `/metrics`，见 [server/api_router.go](../../../server/api_router.go#L35-L37)）。新部署推荐配置 `metricsServer.port`，它会自动启用 `frp_` 业务指标并提供独立认证与 TLS（见 [server/service.go](../../../server/service.go#L407-L445)）。
>
> **安全提示**：本实验中的 `admin/admin` 和 `monitor/monitor` 仅用于本机 `127.0.0.1` 演示，生产环境必须使用强密码。

## 端口分配

| 组件 | 地址与端口 | 凭据 |
|---|---|---|
| `frps` `bindPort` | `127.0.0.1:20600` | — |
| `frps` `webServer`（Dashboard + API） | `127.0.0.1:20601` | `admin` / `admin` |
| `frps` `metricsServer`（`/healthz`、`/metrics`） | `127.0.0.1:20603` | `/healthz` 免认证；`/metrics` 为 `monitor` / `monitor` |
| `frpc` `webServer`（admin UI + API） | `127.0.0.1:20602` | `admin` / `admin` |
| `web-main` 穿透端口 | `127.0.0.1:20610` | — |
| `static-files` 穿透端口 | `127.0.0.1:20611` | `demo` / `demo`（插件 Basic Auth） |
| `web-reloaded` 穿透端口（reload 后新增） | `127.0.0.1:20612` | — |
| 本地 HTTP 后端 | `127.0.0.1:20650` | — |

## 手动步骤

在 `tutorial/labs/lab06-dashboard-metrics/` 下：

1. 准备目录与文件，启动本地后端、`frps` 和 `frpc`：
   ```bash
   mkdir -p .run/www .run/files
   echo "hello-main-lab06" > .run/www/index.html
   echo "hello-static-file-lab06" > .run/files/hello.txt
   python3 -m http.server 20650 --bind 127.0.0.1 --directory .run/www &
   ../../../bin/frps -c frps.toml &
   cp frpc.toml .run/frpc.toml
   ../../../bin/frpc -c .run/frpc.toml &
   ```
2. 测试 `static_file` 插件下载：
   ```bash
   curl -i http://127.0.0.1:20611/files/hello.txt               # 预期 401
   curl -u demo:demo http://127.0.0.1:20611/files/hello.txt
   ```
3. 调用 `frps` Dashboard API（常用路径）：
   ```bash
   curl -u admin:admin http://127.0.0.1:20601/api/serverinfo
   curl -u admin:admin http://127.0.0.1:20601/api/proxy/tcp
   curl -u admin:admin http://127.0.0.1:20601/api/clients
   curl -u admin:admin http://127.0.0.1:20601/api/v2/system/info
   ```
4. 检查 `metricsServer` 健康探针与 Prometheus 指标：
   ```bash
   curl -i http://127.0.0.1:20603/healthz
   curl -u monitor:monitor http://127.0.0.1:20603/metrics | grep '^frp_'
   ```
5. 查看 `frpc` 状态并热重载：
   ```bash
   ../../../bin/frpc status -c .run/frpc.toml
   cat >> .run/frpc.toml <<'EOF'

   [[proxies]]
   name = "web-reloaded"
   type = "tcp"
   localIP = "127.0.0.1"
   localPort = 20650
   remotePort = 20612
   EOF
   ../../../bin/frpc verify -c .run/frpc.toml
   ../../../bin/frpc reload -c .run/frpc.toml
   ../../../bin/frpc status -c .run/frpc.toml
   curl -fsS http://127.0.0.1:20612/
   ```

> 若希望在浏览器打开图形化 Dashboard 页面，需要在仓库根目录先执行 `make web`（构建前端），再重新执行 `make build`；使用 `noweb` 构建的二进制只提供 HTTP API。

## 一键运行与清理

```bash
./run.sh
./cleanup.sh
```

## 预期输出

```text
[PASS] TCP 代理 web-main 访问成功
[PASS] static_file 未认证返回 401
[PASS] static_file 插件下载 hello.txt 成功
[PASS] Dashboard API /api/serverinfo 返回 bindPort:20600
[PASS] Dashboard API /api/serverinfo 显示 1 个在线客户端
[PASS] metricsServer /healthz 免认证返回 200
[PASS] metricsServer /metrics 未认证返回 401
[PASS] Prometheus 指标包含 frp_server_client_counts 1
[PASS] Prometheus 指标包含 frp_server_proxy_counts{type="tcp"} 2
[PASS] Prometheus 指标包含 frp_server_traffic_out
[PASS] frpc status 包含 web-main
[PASS] frpc status 包含 static-files
Proxy Status...

TCP
Name          Status   LocalAddr        Plugin       RemoteAddr       Error  
static-files  running                   static_file  127.0.0.1:20611         
web-main      running  127.0.0.1:20650               127.0.0.1:20610         
[PASS] frpc reload 返回 reload success
[PASS] 热重载新增代理 web-reloaded (20612) 生效
[PASS] frpc 进程 PID 未变化（...），确认是无重启热重载
[PASS] reload 后 frpc status 显示 web-reloaded
==> Lab06 全部验证通过
```

## 自检清单

- [ ] `curl -u admin:admin http://127.0.0.1:20601/api/serverinfo` 返回 JSON 且 `clientCounts` 为 `1`
- [ ] `http://127.0.0.1:20603/healthz` 免认证返回 `200`，`/metrics` 未认证返回 `401`
- [ ] `/metrics` 包含 `frp_server_client_counts`、`frp_server_proxy_counts`、`frp_server_traffic_out`
- [ ] `static_file` 插件需要 `demo:demo` Basic Auth 才能下载 `hello.txt`
- [ ] `frpc reload` 后 `frpc` PID 不变，且新端口 `20612` 立即可访问

## 思考题

1. 为什么在配置 `frpc.toml` 时，`static-files` 代理没有写 `localIP` 和 `localPort`？
<details><summary>答案</summary>
因为定义了 `[proxies.plugin]` 后，流量由客户端内置插件直接处理，不再转发给本地端口（见 [pkg/config/v1/proxy.go](../../../pkg/config/v1/proxy.go#L65-L67) 和 [pkg/config/v1/validation/proxy.go](../../../pkg/config/v1/validation/proxy.go#L42-L46)）。
</details>

2. `frpc reload` 底层是怎么通知正在运行的 `frpc` 进程的？为什么要求先配置 `webServer.port`？
<details><summary>答案</summary>
`frpc reload` 实际上是一个 HTTP 客户端，它读取配置文件里的 `webServer.addr`/`port`/`user`/`password`，向运行中的 `frpc` admin API（`GET /api/reload`）发请求（见 [cmd/frpc/sub/admin.go](../../../cmd/frpc/sub/admin.go#L63-L102) 与 [client/api_router.go](../../../client/api_router.go#L36)）。因此没有启用 `webServer.port` 就无法使用 `reload`、`status`、`stop` 子命令。
</details>
