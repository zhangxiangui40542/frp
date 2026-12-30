# Lab 05：真实 VPS 部署模板与本地模拟

## 目标

提供可直接用于生产 VPS 部署的 `frps.toml` / `frpc.toml` 模板、`systemd` 单元文件与排错清单 [checklist.md](checklist.md)；同时用 Docker Compose（`frp-lab05`）在本机套用**同一份模板**完成“VPS + 家里机器 + 外部访客”的冒烟验证。

## 目录内容

| 文件 | 用途 |
|---|---|
| `frps.toml` | VPS 端配置模板（强制 TLS、强 token、`allowPorts`、`maxPortsPerClient`、`vhostHTTPSPort = 443`、Dashboard 仅绑 `127.0.0.1`） |
| `frpc.toml` | 内网端配置模板（`loginFailExit = false`、TCP 示例 + `https` 配合 `https2http` 插件） |
| `frps.service` | `frps` 的 systemd 单元（`User=frp`、`Restart=on-failure`、`CAP_NET_BIND_SERVICE`） |
| `frpc.service` | `frpc` 的 systemd 单元（含 `ExecStartPre` 校验与 `ExecReload` 热重载） |
| `checklist.md` | 生产排错清单（端口/token/时间偏差/TLS/防火墙/版本差异） |
| `docker-compose.yml` | 本机模拟拓扑（`frps` 在 `public`，`home-web` 在 `lan`，`frpc` 跨两网，`visitor` 在 `public`） |

## 真机 VPS 部署步骤

> 以下命令在你的真实 VPS（以 Ubuntu/Debian 为例）与内网机器上执行。

### 1. 生成强随机 token 与创建非 root 用户

```bash
# 在 VPS 上生成 32 位十六进制随机 token
openssl rand -hex 16

# 创建专用系统用户
sudo useradd --system --no-create-home --shell /usr/sbin/nologin frp
sudo mkdir -p /etc/frp/certs
```

### 2. 安装二进制与配置

下载与 VPS 架构匹配的官方 Release（或按第 0 章交叉编译），将 `frps` 放到 `/usr/local/bin/frps`：

```bash
sudo install -m 0755 frps /usr/local/bin/frps
sudo cp frps.toml /etc/frp/frps.toml
# 编辑 /etc/frp/frps.toml，替换 YOUR_STRONG_TOKEN 与 YOUR_DASHBOARD_PASSWORD
sudo chown -R frp:frp /etc/frp
sudo chmod 600 /etc/frp/frps.toml
/usr/local/bin/frps verify -c /etc/frp/frps.toml
```

### 3. 安装 systemd 服务并启动

```bash
sudo cp frps.service /etc/systemd/system/frps.service
sudo systemctl daemon-reload
sudo systemctl enable --now frps
sudo systemctl status frps
```

内网机器同理安装 `frpc`、`frpc.toml`（替换 `YOUR_VPS_IP`、`YOUR_STRONG_TOKEN`、`YOUR_DOMAIN` 与证书路径）和 `frpc.service`。

> 若 `frps` 不需要直接监听 `80`/`443`（例如前面由 Caddy/Nginx 终结 TLS），可以删除 `frps.service` 中的 `AmbientCapabilities` / `CapabilityBoundingSet`。若直接由 `frps` 监听 `443`，`CAP_NET_BIND_SERVICE` 允许非 root 用户 `frp` 绑定 `<1024` 特权端口。

### 4. 配置防火墙（ufw）与云安全组

```bash
sudo ufw allow 7000/tcp comment "frps bindPort"
sudo ufw allow 443/tcp comment "frps vhostHTTPSPort"
sudo ufw allow 6000:6010/tcp comment "frps allowPorts"
# 注意：不要放行 7500！Dashboard 只监听 127.0.0.1
sudo ufw status verbose
```

同时在云厂商控制台的**安全组**中放行相同的端口（`7000/tcp`、`443/tcp`、`6000-6010/tcp`）。

### 5. 通过 SSH 隧道访问 Dashboard

```bash
ssh -N -L 7500:127.0.0.1:7500 user@YOUR_VPS_IP
```

保持该 SSH 会话开启，在本地浏览器访问 `http://127.0.0.1:7500`（若构建时未执行 `make web`，API 仍可用 `curl -u admin:PASSWORD http://127.0.0.1:7500/api/serverinfo` 访问）。

### 6. HTTPS 方案说明

本模板默认演示 **方案 A（`https` 代理 + `https2http` 插件）**：TLS 在内网 `frpc` 终结，VPS 上 `frps` 只做基于 SNI 的 TCP 透传，VPS 不需要持有私钥。也可以用 **方案 B（VPS 上用 Caddy/Nginx 反代 `vhostHTTPPort`）**：证书由 Caddy 自动申请续期，内网 `frpc` 只配置 `type = "http"`。两种方案的权衡见 [第 4 章](../../stage1-usage/04-deploy-on-vps.md)。

## 本地 Docker 模拟验证

本机无法连接你的 VPS，因此 `run.sh` 会自动生成随机 token 与自签证书，把模板中的占位符替换为容器地址和 `205xx` 端口段，校验原始模板与渲染后的配置，并在 Docker 中验证：

1. `visitor` 无法访问仅绑定 `127.0.0.1` 的 Dashboard（`20501`）
2. `visitor` 经强制 TLS 控制通道与 token 认证后的 TCP 代理（`frps:20510`）访问成功
3. 宿主机经 `https2http` 插件暴露的 HTTPS 代理（`https://app.lab05.test:20543/`）访问成功

```bash
./run.sh
./cleanup.sh
```

## 预期输出

```text
==> 校验原始 VPS 部署模板
frps: the configuration file .../tutorial/labs/lab05-vps/frps.toml syntax is ok
frpc: the configuration file .../tutorial/labs/lab05-vps/frpc.toml syntax is ok
==> 生成实验用自签 TLS 证书（CN=app.lab05.test）
==> 由模板渲染模拟环境配置（端口映射到 205xx 段）
==> 校验渲染后的模拟环境配置
==> 启动 Docker 模拟拓扑（VPS=frps, 家里=home-web+frpc, 访客=visitor）
==> 断言 1：visitor 无法访问绑定在 127.0.0.1 的 Dashboard (frps:20501)
[PASS] Dashboard 仅监听 127.0.0.1，visitor 无法直连
==> 断言 2：visitor 经 TCP 穿透端口 frps:20510 访问成功
[PASS] TCP 穿透访问成功
==> 断言 3：宿主机经 HTTPS 虚拟主机 (https2http 插件) 访问成功
[PASS] HTTPS (https2http) 穿透访问成功
==> Lab05 模拟部署验证通过
```

## 自检清单

- [ ] 已使用 `openssl rand -hex 16` 生成强 token，未保留 `YOUR_STRONG_TOKEN`
- [ ] `frps` 与 `frpc` 均以非 root 用户 `frp` 运行且配置文件权限为 `600`
- [ ] 云安全组与 `ufw` 均已放行所需端口，且**未**放行 Dashboard 端口 `7500`
- [ ] `frpc.toml` 设置了 `loginFailExit = false`
- [ ] 本地运行 `./run.sh` 通过并执行了 `./cleanup.sh`
- [ ] 在真实 VPS 上完成后，从外网实测访问并逐项核对 [checklist.md](checklist.md)

## 思考题

1. `frps.service` 中为什么要配置 `ExecStartPre=/usr/local/bin/frps verify -c /etc/frp/frps.toml`？
<details><summary>答案</summary>
在真正启动进程（或重启）前先做语法和字段校验。如果配置改错，systemd 会立即失败并留下清晰的 verify 日志，而不是反复启动失败。
</details>

2. `https2http` 方案与“VPS 上 Caddy 反代 `vhostHTTPPort`”方案，哪一种让 VPS 接触不到你的 HTTPS 私钥？
<details><summary>答案</summary>
`https2http` 方案。TLS 会话在内网 `frpc` 上终结，VPS 上的 `frps` 只根据 TLS ClientHello 中的 SNI 做路由透传，全程不解密流量，也不需要存放证书私钥。
</details>
