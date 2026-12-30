# Lab 03：HTTP 虚拟主机（vhostHTTPPort）

## 目标

只占用一个公网端口（`vhostHTTPPort = 20380`），基于 HTTP 的 `Host` 头和 URL 路径同时发布多个内网 Web 服务，并验证：

- `customDomains` 域名路由
- `subdomain` + `subDomainHost` 子域名路由
- `locations` URL 前缀路由
- `httpUser` / `httpPassword` HTTP Basic Auth（含未授权返回 `401`）
- `hostHeaderRewrite` 改写后端收到的 `Host` 头

## 路由表

| 代理名 | 路由规则 | Basic Auth | Host 改写 | 本地后端 |
|---|---|---|---|---|
| `web-main` | `customDomains = ["app.example.test"]` | 无 | 无 | `127.0.0.1:20350` (`main-app`) |
| `web-secret` | `customDomains = ["app.example.test"]` + `locations = ["/secret"]` | `admin` / `secret` | 无 | `127.0.0.1:20351` (`secret-area`) |
| `web-docs` | `subdomain = "docs"`（配合 `subDomainHost = "lab.local"` → `docs.lab.local`） | 无 | 无 | `127.0.0.1:20352` (`docs-subdomain`) |
| `web-rewrite` | `customDomains = ["rewrite.example.test"]` | 无 | `internal.service.local` | `127.0.0.1:20353` (`rewrite-target`) |

> 注意：`customDomains` 不能属于 `subDomainHost` 的子域名（例如 `subDomainHost = "lab.local"` 时，`customDomains` 不能写 `app.lab.local`），否则 `frps` 会拒绝注册代理（见 [pkg/config/v1/validation/proxy.go](../../../pkg/config/v1/validation/proxy.go#L73-L82)）。

## 手动步骤

在 `tutorial/labs/lab03-http-vhost/` 下：

1. 启动 4 个测试后端（也可用 `./run.sh` 自动启动）：
   ```bash
   python3 backend.py 20350 main-app &
   python3 backend.py 20351 secret-area &
   python3 backend.py 20352 docs-subdomain &
   python3 backend.py 20353 rewrite-target &
   ```
2. 校验并启动 `frps` 与 `frpc`：
   ```bash
   ../../../bin/frps verify -c frps.toml && ../../../bin/frps -c frps.toml &
   ../../../bin/frpc verify -c frpc.toml && ../../../bin/frpc -c frpc.toml &
   ```
3. 使用 `curl -H "Host: ..."` 模拟不同域名访问（无需改 `/etc/hosts` 或购买域名）：
   ```bash
   curl -H "Host: app.example.test" http://127.0.0.1:20380/
   curl -i -H "Host: app.example.test" http://127.0.0.1:20380/secret/hello          # 预期 401
   curl -u admin:secret -H "Host: app.example.test" http://127.0.0.1:20380/secret/hello
   curl -H "Host: docs.lab.local" http://127.0.0.1:20380/
   curl -H "Host: rewrite.example.test" http://127.0.0.1:20380/
   ```

## 一键运行与清理

```bash
./run.sh
./cleanup.sh
```

## 预期输出

```text
==> 断言 1：customDomains 路由 (Host: app.example.test /)
[PASS] customDomains 命中 main-app
==> 断言 2：locations + Basic Auth 未授权必须返回 401
[PASS] 未提供账号密码访问 /secret/hello 返回 401
==> 断言 3：locations + Basic Auth 授权后命中 secret-area
[PASS] Basic Auth 认证通过并命中 secret-area
[PASS] 请求路径完整转发到后端
==> 断言 4：subdomain + subDomainHost 路由 (Host: docs.lab.local)
[PASS] subdomain 命中 docs-subdomain
==> 断言 5：hostHeaderRewrite 改写请求头 Host
[PASS] rewrite.example.test 命中 rewrite-target
[PASS] 后端收到改写后的 Host: internal.service.local
==> Lab03 全部验证通过
```

## 自检清单

- [ ] 4 个代理共享同一个 `vhostHTTPPort = 20380` 端口
- [ ] 不带凭据访问 `app.example.test/secret/hello` 返回 HTTP `401`
- [ ] 带 `-u admin:secret` 访问返回 `backend=secret-area` 且 `path=/secret/hello`
- [ ] 访问 `docs.lab.local` 命中 `docs-subdomain`
- [ ] 访问 `rewrite.example.test` 时后端收到的 `host=` 为 `internal.service.local`

## 思考题

1. 为什么在 `vhost` 模式下 `curl http://127.0.0.1:20380/` 不加 `-H "Host: ..."` 会得到 404？
<details><summary>答案</summary>
因为不加 `-H` 时，curl 发送的请求头是 `Host: 127.0.0.1:20380`，而 `frps` 的虚拟主机路由表里只注册了 `app.example.test`、`docs.lab.local`、`rewrite.example.test`，找不到匹配路由时 `frps` 返回默认的 404 页面。
</details>

2. `locations = ["/secret"]` 转发给后端时，会剥离 `/secret` 前缀吗？
<details><summary>答案</summary>
不会。从断言 3 可以看到后端收到的 `path=/secret/hello`，`frps` 原样保留请求路径。如果后端期望根路径，需要在后端或上游反代做 rewrite。
</details>
