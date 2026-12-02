#!/bin/sh
# 健康检查：优先用 4lw 的 ruok（轻量，不碰磁盘），失败再退回 zkServer.sh status
set -u
if command -v nc >/dev/null 2>&1; then
  out="$(echo ruok | nc -w 2 127.0.0.1 2181 2>/dev/null || true)"
  [ "$out" = "imok" ] && exit 0
fi
# 兜底：zkServer.sh status 会检查是否处于 leader/follower 状态
if zkServer.sh status >/dev/null 2>&1; then exit 0; fi
exit 1
