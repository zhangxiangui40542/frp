# Lab 01：本机 TCP 穿透

## 目标

在本机同时启动后端 HTTP 服务、`frps`、`frpc`，完成你的第一次 TCP 内网穿透，并对比配置文件启动与 `frpc tcp` 快捷子命令启动。

## 端口分配

| 服务 | 地址与端口 | 说明 |
|---|---|---|
| `frps` 控制端口 (`bindPort`) | `127.0.0.1:20100` | `frpc` 连接 `frps` 的入口 |
| 穿透后的远程端口 (`remotePort`) | `127.0.0.1:20110` | 外部用户访问的入口 |
| 本地后端服务 (`localPort`) | `127.0.0.1:20150` | `python3 -m http.server` |

## 原理回顾

```mermaid
flowchart LR
  U["curl (外部用户)"] -->|"127.0.0.1:20110"| S["frps (bindPort 20100)"]
  C["frpc"] -->|"主动连出 20100 (TLS 默认开启)"| S
  C -->|"127.0.0.1:20150"| L["python3 http.server"]
```

虽然本实验都在同一台机器上运行，但逻辑角色完全分离：外部用户只访问 `frps` 监听的 `20110`，并不直接访问 `20150`。

## 手动步骤

在仓库根目录先确认已构建 `bin/frps` 与 `bin/frpc`（未构建请先执行 `make build`），然后打开 4 个终端（均位于 `tutorial/labs/lab01-local-tcp/`）：

1. **终端 1：启动本地服务**
   ```bash
   mkdir -p .run/www
   echo "hello-frp-lab01" > .run/www/index.html
   python3 -m http.server 20150 --bind 127.0.0.1 --directory .run/www
   ```
2. **终端 2：校验并启动 `frps`**
   ```bash
   ../../../bin/frps verify -c frps.toml
   ../../../bin/frps -c frps.toml
   ```
3. **终端 3：校验并启动 `frpc`**
   ```bash
   ../../../bin/frpc verify -c frpc.toml
   ../../../bin/frpc -c frpc.toml
   ```
4. **终端 4：验证穿透**
   ```bash
   curl -fsS http://127.0.0.1:20110/
   ```

### 进阶：用 `frpc tcp` 快捷子命令免配置文件启动

停掉终端 3 中的 `frpc`，改用命令行直传参数（同样映射到 `20110`）：

```bash
../../../bin/frpc tcp \
  -s 127.0.0.1 -P 20100 \
  -n web-quick \
  -i 127.0.0.1 -l 20150 \
  -r 20110
```

重新执行 `curl -fsS http://127.0.0.1:20110/` 也能看到相同内容。临时调试单条端口时很顺手，长期运行仍推荐 TOML 配置文件。

> 更多参数可执行 `../../../bin/frpc tcp --help` 查看（如 `-t` 指定 token、`--ue` 开启加密、`--uc` 开启压缩）。

## 一键运行与清理

```bash
./run.sh
./cleanup.sh
```

## 预期输出

`./run.sh` 关键输出：

```text
==> 校验配置文件
frps: the configuration file .../tutorial/labs/lab01-local-tcp/frps.toml syntax is ok
frpc: the configuration file .../tutorial/labs/lab01-local-tcp/frpc.toml syntax is ok
==> 启动本地 HTTP 服务 (127.0.0.1:20150)
==> 启动 frps (bindPort 20100)
==> 启动 frpc（将 127.0.0.1:20150 映射到 127.0.0.1:20110）
==> 验证通过穿透端口 20110 访问本地服务
[PASS] 经 frps 穿透端口 20110 访问返回预期内容
==> Lab01 全部验证通过
```

## 自检清单

- [ ] `frps verify -c frps.toml` 与 `frpc verify -c frpc.toml` 均输出 `syntax is ok`
- [ ] `frpc` 日志出现 `login to server success` 和 `start proxy success`
- [ ] `curl http://127.0.0.1:20110/` 返回 `hello-frp-lab01`
- [ ] 用 `frpc tcp` 子命令复现一次穿透
- [ ] 执行 `./cleanup.sh` 后不再有 `20100`/`20110`/`20150` 端口残留

## 思考题

1. 如果停掉本地 HTTP 服务（`20150`），再执行 `curl http://127.0.0.1:20110/`，TCP 连接能建立吗？会发生什么？
<details><summary>答案</summary>
能与 `frps` 的 `20110` 端口建立 TCP 三次握手，因为该端口由 `frps` 监听。但随后 `frpc` 尝试连接本地 `127.0.0.1:20150` 会被拒绝，工作连接随即关闭，curl 通常会收到 `Empty reply from server` 或连接重置。
</details>

2. `frps.toml` 里只写了 `bindPort = 20100`，为什么没有提前声明 `20110`？
<details><summary>答案</summary>
默认情况下 `frps` 未配置 `allowPorts`，允许 `frpc` 在登录后的 `NewProxy` 消息里动态申请任意可用端口。生产环境建议用 `allowPorts` 限制可申请的端口范围。
</details>
