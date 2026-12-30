#!/usr/bin/env bash
source "$(dirname "$0")/../common/lib.sh"

WT_DIR=""
cleanup() {
  stop_all
  if [[ -n "$WT_DIR" && -d "$WT_DIR" ]]; then
    git -C "$FRP_ROOT" worktree remove --force "$WT_DIR" >/dev/null 2>&1 || true
    rm -rf "$WT_DIR"
  fi
  git -C "$FRP_ROOT" worktree prune >/dev/null 2>&1 || true
}
trap cleanup EXIT

WT_DIR="$(mktemp -d /tmp/frp-lab10-XXXXXX)"
info "创建临时 git worktree: $WT_DIR"
git -C "$FRP_ROOT" worktree add --detach "$WT_DIR" HEAD >/dev/null

info "检查并应用 solution.patch..."
git -C "$WT_DIR" apply --check "$LAB_DIR/solution.patch"
git -C "$WT_DIR" apply "$LAB_DIR/solution.patch"
pass "solution.patch 干净应用成功"

info "在临时 worktree 中构建打了补丁的 frps/frpc 到 .run/..."
(cd "$WT_DIR" && env CGO_ENABLED=0 go build -tags "frps,noweb" -o "$RUN_DIR/frps" ./cmd/frps)
(cd "$WT_DIR" && env CGO_ENABLED=0 go build -tags "frpc,noweb" -o "$RUN_DIR/frpc" ./cmd/frpc)
pass "构建完成 (.run/frps, .run/frpc)"

info "运行相关包的单元测试..."
(cd "$WT_DIR" && go test -tags "noweb" -v ./pkg/plugin/client ./pkg/config/v1/validation)
pass "单元测试通过"

info "校验配置文件（含非法配置失败断言）..."
"$RUN_DIR/frps" verify -c "$LAB_DIR/frps.toml" >/dev/null
"$RUN_DIR/frpc" verify -c "$LAB_DIR/frpc.toml" >/dev/null
set +e
invalid_out="$("$RUN_DIR/frpc" verify -c "$LAB_DIR/frpc-invalid.toml" 2>&1)"
invalid_rc=$?
set -e
if [[ "$invalid_rc" -ne 0 ]]; then
  assert_contains "$invalid_out" "banner is required" "缺少 banner 时 frpc verify 正确报错"
else
  fail "期望 frpc-invalid.toml 校验失败，但退出码为 0"
fi

info "启动 frps (21000) 与 frpc (echo_banner -> 21010)..."
start_bg frps "$RUN_DIR/frps" -c "$LAB_DIR/frps.toml"
wait_port 21000
start_bg frpc "$RUN_DIR/frpc" -c "$LAB_DIR/frpc.toml"
wait_log frpc "start proxy success"
wait_port 21010

info "发送测试数据并断言先收到 banner 再收到回显..."
echo_output="$(python3 - <<'PY'
import socket
s = socket.create_connection(("127.0.0.1", 21010), timeout=5)
s.settimeout(5)
f = s.makefile("rwb", buffering=0)
banner = f.readline().decode()
f.write(b"hello-lab10\n")
echo = f.readline().decode()
s.close()
print(f"LINE1={banner!r}")
print(f"LINE2={echo!r}")
PY
)"
assert_contains "$echo_output" "LINE1='Welcome to frp lab10!\\n'" "首行收到预期 banner"
assert_contains "$echo_output" "LINE2='hello-lab10\\n'" "第二行收到数据回显"

pass "Lab10 所有断言全部通过！"
