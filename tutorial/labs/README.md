# 实验约定

所有实验遵循同一套约定，方便你在不同实验之间切换，也方便同时运行多个实验而不冲突。

## 目录结构

```
labXX-name/
├── README.md       # 目标、原理回顾、手动步骤、预期输出、自检清单、思考题
├── frps.toml       # 服务端配置（如有）
├── frpc.toml       # 客户端配置（如有）
├── run.sh          # 一键运行 + 自动断言，成功时打印 [PASS] 并以 0 退出
└── cleanup.sh      # 停止进程、删除 .run/ 临时目录（docker 实验会 compose down）
```

## 端口分配

每个实验占用一个独立的端口段，**实验之间可以同时运行**：

| 实验 | 端口段 | 实验 | 端口段 |
|---|---|---|---|
| lab01 | 20100–20199 | lab07 | 20700–20799 |
| lab02 | 20200–20299 | lab08 | 20800–20899 |
| lab03 | 20300–20399 | lab09 | 20900–20999 |
| lab04 | 20400–20499 | lab10 | 21000–21099 |
| lab05 | 20500–20599 | lab11 | （由 E2E 框架自动分配） |
| lab06 | 20600–20699 | lab12 | 21200–21299 |

在一个端口段内，偏移量的约定是：`+0` frps `bindPort`，`+1` 控制台 / 管理端口，`+10~+49` 代理的远程端口（`remotePort` / vhost），`+50~+99` 本地被穿透的服务。

## 公共脚本

[`common/lib.sh`](common/lib.sh) 提供以下函数：

| 函数 | 作用 |
|---|---|
| `ensure_built` | 如果 `bin/frps`、`bin/frpc` 不存在，就执行 `make build` |
| `start_bg name cmd...` / `stop_all` | 后台启动进程，日志写到 `.run/name.log` / 停止本实验的所有进程 |
| `wait_port port [timeout]` | 等待端口可以连接 |
| `wait_log name pattern [timeout]` | 等待日志中匹配指定模式（基于 `grep` 基础正则，字面量 `[` 需转义为 `\[`） |
| `assert_contains actual expected desc` | 断言，失败时打印日志目录并退出 |
| `lab_port offset` | 计算本实验端口段内的端口 |

## 遇到问题

1. 先看 `.run/*.log` 里 frps 和 frpc 的日志。frp 的日志很友好，大部分错误能直接从日志定位到原因。
2. 端口被占用：执行 `./cleanup.sh`，或用 `ss -ltnp | grep 20[0-9][0-9][0-9]` 找到残留的进程（如 Lab07 的 `socat ...,fork` 若手工中断，可能残留子进程，可用 `cleanup.sh` 统一清理）。
3. 二进制版本不对：在仓库根目录重新执行 `make build`。
