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

LAB10_PATCH="$FRP_ROOT/tutorial/labs/lab10-client-plugin/solution.patch"
LAB11_PATCH="$LAB_DIR/e2e.patch"

WT_DIR="$(mktemp -d /tmp/frp-lab11-XXXXXX)"
info "创建临时 git worktree: $WT_DIR"
git -C "$FRP_ROOT" worktree add --detach "$WT_DIR" HEAD >/dev/null

info "检查并依次应用 lab10 solution.patch 和 lab11 e2e.patch..."
git -C "$WT_DIR" apply --check "$LAB10_PATCH"
git -C "$WT_DIR" apply "$LAB10_PATCH"
git -C "$WT_DIR" apply --check "$LAB11_PATCH"
git -C "$WT_DIR" apply "$LAB11_PATCH"
pass "两个 patch 均干净应用成功"

info "在临时 worktree 中构建打了补丁的 frps/frpc 到 .run/..."
(cd "$WT_DIR" && env CGO_ENABLED=0 go build -tags "frps,noweb" -o "$RUN_DIR/frps" ./cmd/frps)
(cd "$WT_DIR" && env CGO_ENABLED=0 go build -tags "frpc,noweb" -o "$RUN_DIR/frpc" ./cmd/frpc)
pass "构建完成 (.run/frps, .run/frpc)"

info "使用 ginkgo 仅运行 echo_banner E2E 用例..."
if command -v ginkgo >/dev/null 2>&1; then
  GINKGO_CMD=(ginkgo)
else
  # 与 go.mod 中的 github.com/onsi/ginkgo/v2 版本保持一致
  GINKGO_CMD=(go run github.com/onsi/ginkgo/v2/ginkgo)
fi

e2e_out="$RUN_DIR/e2e.log"
set +e
(cd "$WT_DIR" && "${GINKGO_CMD[@]}" -nodes=1 --poll-progress-after=60s --focus="echo_banner" ./test/e2e -- \
  "-frpc-path=$RUN_DIR/frpc" "-frps-path=$RUN_DIR/frps" "-log-level=debug" "-debug=false") >"$e2e_out" 2>&1
e2e_rc=$?
set -e
cat "$e2e_out"
if [[ "$e2e_rc" -ne 0 ]]; then
  fail "ginkgo 执行失败 (exit $e2e_rc)"
fi

assert_contains "$(cat "$e2e_out")" "1 Passed" "断言恰有 1 条 echo_banner E2E 用例通过"
pass "Lab11 所有断言全部通过！"
