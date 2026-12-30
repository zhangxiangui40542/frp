#!/usr/bin/env bash
source "$(dirname "$0")/../common/lib.sh"

stop_all
rm -rf "$RUN_DIR"
git -C "$FRP_ROOT" worktree prune >/dev/null 2>&1 || true
info "Lab11 已清理完成"
