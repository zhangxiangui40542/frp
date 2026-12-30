# 第 0 章 环境准备

> **学习目标**：从源码构建 frp，准备好后续实验要用的工具
> **预计用时**：30 分钟

## 1. 需要准备什么

| 工具 | 用途 | 检查命令 | 必需？ |
|---|---|---|---|
| Go ≥ 1.26 | 编译 frp（版本以 `go.mod` 为准） | `go version` | 必需 |
| make、git | 构建、应用 patch | `make --version` | 必需 |
| curl | 验证 HTTP 穿透 | `curl --version` | 必需 |
| python3 | 快速启动本地 HTTP 服务（`python3 -m http.server`） | `python3 --version` | 必需 |
| socat | TCP/UDP 小工具：回显服务、流量镜像（Lab07） | `socat -V` | 推荐 |
| Docker + Compose | 模拟"公网 / 内网"网络拓扑（Lab02、Lab04、Lab05） | `docker compose version` | 推荐 |
| openssl | 生成强随机 token 与自签 TLS 证书（Lab05） | `openssl version` | 推荐 |
| dlv（Delve） | Go 断点调试（Lab08） | `dlv version` | 阶段三需要 |
| 一台 VPS | 真机部署（Lab05） | — | 可选 |

安装缺少的工具（Ubuntu 为例）：

```bash
sudo apt-get install -y socat curl make git openssl
go install github.com/go-delve/delve/cmd/dlv@latest   # 安装到 $(go env GOPATH)/bin
export PATH="$PATH:$(go env GOPATH)/bin"
```

## 2. 从源码构建

在仓库根目录执行：

```bash
make build
ls -lh bin/          # 应该看到 frpc、frps
./bin/frps --version # 0.73.0
```

`make build` 实际执行的是：

```bash
env CGO_ENABLED=0 go build -trimpath -ldflags "-s -w" -tags "frps,noweb" -o bin/frps ./cmd/frps
env CGO_ENABLED=0 go build -trimpath -ldflags "-s -w" -tags "frpc,noweb" -o bin/frpc ./cmd/frpc
```

有三点值得留意：

- **`CGO_ENABLED=0`**：生成纯静态二进制，复制到任何同架构的 Linux 上都能直接运行。这也是 frp 部署简单的原因之一。
- **`-tags frps` / `-tags frpc`**：同一套代码通过 build tag 裁剪成两个程序。
- **`noweb`**：如果没有构建前端（`web/frps/dist`、`web/frpc/dist` 不存在），Makefile 会自动加上 `noweb` tag，跳过内嵌的 Dashboard 页面，但 API 仍然可用。想要完整的 Web 界面，先执行 `make web`（需要 Node.js），再执行 `make build`。

### 交叉编译（为 VPS 准备）

VPS 的架构和你的开发机不同时，可以交叉编译：

```bash
GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -trimpath -ldflags "-s -w" -tags "frps,noweb" -o bin/frps-linux-arm64 ./cmd/frps
```

也可以直接从 GitHub Releases 下载官方编译好的版本（Lab05 会讲）。

## 3. 熟悉两个命令

```bash
./bin/frps --help
./bin/frpc --help
```

frpc 的子命令值得先扫一眼：`verify`（校验配置）、`reload`（热重载）、`status`（查看代理状态），还有 `tcp` / `http` 等"无配置文件快速启动"的子命令。后面的实验都会用到。

## 4. 验证环境

```bash
cd tutorial/labs/lab01-local-tcp && ./run.sh && ./cleanup.sh
```

看到 `[PASS]` 就说明环境已经就绪，可以进入 [第 1 章](stage1-usage/01-what-is-frp.md)。
