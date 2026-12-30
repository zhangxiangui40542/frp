# Lab 02：Docker 三角色网络隔离拓扑

## 目标

用 Docker Compose（project name `frp-lab02`）构建两个互相隔离的网络 `public` 与 `lan`（`internal: true`），先证明外部访客**无法直连**内网服务，再通过 `frps` + `frpc` 打通访问路径。

## 拓扑与端口

```mermaid
flowchart LR
  subgraph PUBLIC["public 网络（模拟公网）"]
    V["visitor"]
    S["frps<br/>bindPort: 20200<br/>remotePort: 20210"]
  end
  subgraph LAN["lan 网络（internal: true，模拟内网）"]
    W["web<br/>:20250"]
  end
  C["frpc<br/>（同时接入 lan 与 public）"]

  V -.->|"直连 web:20250 ❌"| W
  V -->|"访问 frps:20210 ✅"| S
  C -->|"主动连出 frps:20200"| S
  C -->|"内网访问 web:20250"| W
```

- `frps` 只在 `public`，宿主机仅将 `127.0.0.1:20210` 映射到 `frps:20210`（严格使用 `202xx` 端口段）。
- `web` 只在 `lan`（使用 `alpine:3.20` 自带的 `busybox nc -lk -p 20250 -e /srv/web-respond.sh` 提供 HTTP 响应，无需联网拉包）。
- `frpc` 同时接入 `lan` 和 `public`，模拟“处在 NAT 后、但能主动访问公网的内网机器”。
- `visitor` 只在 `public`，模拟外部用户。
- 仓库 `bin/frps` 与 `bin/frpc` 是 `CGO_ENABLED=0` 的静态二进制，直接以只读方式（`:ro`）挂载进 `alpine:3.20`。

## 手动步骤

在 `tutorial/labs/lab02-docker-topology/` 目录下执行：

```bash
# 1. 校验配置
../../../bin/frps verify -c frps.toml
../../../bin/frpc verify -c frpc.toml

# 2. 启动拓扑
docker compose -p frp-lab02 up -d

# 3. 确认 frpc 注册成功
docker compose -p frp-lab02 logs frpc

# 4. 证明直连失败（超时/无法解析）
docker compose -p frp-lab02 exec -T visitor wget -qO- -T 2 http://web:20250/

# 5. 经 frps 穿透访问成功
docker compose -p frp-lab02 exec -T visitor wget -qO- -T 5 http://frps:20210/

# 6. 也可以从宿主机访问映射端口
curl -fsS http://127.0.0.1:20210/

# 7. 清理容器和网络
docker compose -p frp-lab02 down -v --remove-orphans
```

## 一键运行与清理

```bash
./run.sh
./cleanup.sh
```

## 预期输出

```text
==> 启动 Docker 三角色拓扑（public 与 internal lan 网络）
==> 等待 frpc 完成代理注册
==> 断言 1：visitor 直连内网 web:20250 必须失败（网络隔离）
[PASS] visitor 无法直连内网 web:20250（隔离生效）
==> 断言 2：visitor 经 frps:20210 穿透访问内网 web 成功
[PASS] visitor 经 frps:20210 访问成功
==> 断言 3：宿主机经映射端口 127.0.0.1:20210 访问内网 web 成功
[PASS] 宿主机经 127.0.0.1:20210 访问成功
==> Lab02 全部验证通过
```

## 自检清单

- [ ] `frpc` 位于 `lan` 与 `public` 两个网络，而 `frps` 与 `visitor` 都在 `public`、`web` 仅在 `lan`
- [ ] `visitor` 直连 `http://web:20250/` 失败
- [ ] `visitor` 访问 `http://frps:20210/` 返回 `hello-from-lan-lab02`
- [ ] 实验结束后已执行 `./cleanup.sh`（或 `docker compose -p frp-lab02 down`），`docker ps` 中无残留容器

## 思考题

1. 为什么在真实环境中 `frps` 不需要放在内网，而 `frpc` 必须能够访问 `frps`？
<details><summary>答案</summary>
因为 NAT/防火墙通常只拦截“从公网主动发起的入站连接”，放行“从内网主动发起的出站连接”。`frpc` 主动拨号连上 `frps` 并保持连接，外部用户的数据就可以复用这条由内网建立出来的隧道反向流回 `web`。
</details>

2. 如果把 `frpc.toml` 中的 `localIP = "web"` 改成 `localIP = "127.0.0.1"` 会怎样？
<details><summary>答案</summary>
会访问失败。因为 `frpc` 运行在自己的容器网络命名空间中，`127.0.0.1` 指向的是 `frpc` 容器本身而不是 `web` 容器。当 `frpc` 与目标服务在同一台机器时用 `127.0.0.1`，跨容器或跨内网主机时则要填写目标的内网 IP 或容器服务名（如 `web`）。
</details>
