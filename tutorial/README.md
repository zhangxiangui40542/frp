# frp 由浅入深：系统化教程与动手实验

> 适用版本：frp **v0.73.0**（本仓库当前代码）· 配置格式：TOML（v1）
> 目标读者：有一定 Go 与网络基础，但从未接触过 frp 的开发者

frp（Fast Reverse Proxy）是一个高性能的**内网穿透**反向代理工具：把一台位于 NAT / 防火墙之后、没有公网 IP 的机器上的服务，通过一台有公网 IP 的服务器暴露出去。本教程带你走完四个阶段：

```mermaid
flowchart LR
  S1["阶段一 使用篇<br/>会用"] --> S2["阶段二 原理篇<br/>懂原理"]
  S2 --> S3["阶段三 源码篇<br/>读源码"]
  S3 --> S4["阶段四 二次开发<br/>能扩展"]
```

## 学习路线

| 阶段 | 章节 | 配套实验 | 预计用时 |
|---|---|---|---|
| 准备 | [00 环境准备](00-environment.md) | — | 0.5 h |
| **一 · 使用篇** | [01 初识 frp](stage1-usage/01-what-is-frp.md) | — | 0.5 h |
| | [02 第一次穿透](stage1-usage/02-first-tunnel.md) | [Lab01 本机 TCP 穿透](labs/lab01-local-tcp/)、[Lab02 Docker 三角色拓扑](labs/lab02-docker-topology/) | 1.5 h |
| | [03 代理类型全景](stage1-usage/03-proxy-types.md) | [Lab03 HTTP 虚拟主机](labs/lab03-http-vhost/)、[Lab04 私密访问 stcp/xtcp](labs/lab04-stcp-xtcp/) | 2 h |
| | [04 VPS 真机部署](stage1-usage/04-deploy-on-vps.md) | [Lab05 VPS 部署](labs/lab05-vps/) | 1.5 h |
| | [05 运维与安全](stage1-usage/05-ops-and-security.md) | [Lab06 观测与运维](labs/lab06-dashboard-metrics/) | 1.5 h |
| **二 · 原理篇** | [06 架构与连接模型](stage2-principles/06-architecture.md) | — | 1 h |
| | [07 通信协议](stage2-principles/07-protocol.md) | [Lab07 协议追踪](labs/lab07-protocol-trace/) | 1.5 h |
| | [08 P2P 与 xtcp](stage2-principles/08-p2p-xtcp.md) | — | 1 h |
| **三 · 源码篇** | [09 仓库导览与构建](stage3-source/09-repo-tour-and-build.md) | — | 0.5 h |
| | [10 启动流程](stage3-source/10-startup-flow.md) | — | 1 h |
| | [11 一次请求的源码之旅](stage3-source/11-request-journey.md) | [Lab08 断点调试](labs/lab08-debug-source/) | 2 h |
| | [12 配置系统](stage3-source/12-config-system.md) | — | 1 h |
| | [13 测试体系](stage3-source/13-testing.md) | — | 1 h |
| **四 · 二次开发** | [14 服务端管理插件](stage4-dev/14-server-plugin.md) | [Lab09 写一个服务端插件](labs/lab09-server-plugin/) | 2 h |
| | [15 客户端插件](stage4-dev/15-client-plugin.md) | [Lab10 新增客户端插件](labs/lab10-client-plugin/) | 2.5 h |
| | [16 编写 E2E 测试](stage4-dev/16-write-e2e.md) | [Lab11 E2E 测试](labs/lab11-e2e-test/) | 1.5 h |
| | [17 结业项目与贡献流程](stage4-dev/17-capstone.md) | [Lab12 结业项目](labs/lab12-capstone/) | 4 h+ |

## 如何使用本教程

1. 先读 [00 环境准备](00-environment.md)，在仓库根目录执行 `make build`，得到 `bin/frps` 和 `bin/frpc`。
2. 按顺序阅读章节。每章的结构是：**为什么 → 概念 → 动手实验 → 深入一步 → 常见坑 → 自测题**。
3. 实验在 [`labs/`](labs/) 下，每个实验都可以独立运行：

   ```bash
   cd tutorial/labs/lab01-local-tcp
   ./run.sh       # 自动启动、验证，打印 [PASS]/[FAIL]
   ./cleanup.sh   # 停止进程、清理临时文件
   ```

   建议**先照着实验 README 手动敲一遍**，再用 `run.sh` 对照。实验约定见 [labs/README.md](labs/README.md)。
4. 自测题的答案折叠在 `<details>` 里，先自己思考再展开。

## 约定

- 本教程只新增 `tutorial/` 目录，**不修改 frp 源码**。二次开发实验的参考答案以 `.patch` 文件形式提供，需要你自己 `git apply`，练习完成后可以用 `git checkout -- . && git clean -fd <新文件>` 还原。
- 文中源码链接带行号（如 `server/control.go#L641`），对应本仓库 v0.73.0 的代码；版本升级后行号可能有偏移，以函数名为准。
