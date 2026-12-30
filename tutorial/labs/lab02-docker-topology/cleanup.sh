#!/usr/bin/env bash
source "$(dirname "$0")/../common/lib.sh"

docker compose -p frp-lab02 -f "$LAB_DIR/docker-compose.yml" down -v --remove-orphans >/dev/null 2>&1 || true
stop_all
rm -rf "$RUN_DIR"
info "Lab02 已清理"
