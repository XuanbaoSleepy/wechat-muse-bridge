#!/usr/bin/env bash
# wechat clawbot bridge 启停脚本（pidfile 方式，避免 pgrep 自匹配坑）
set -euo pipefail
# DIR 取脚本所在目录（不再硬编码 $HOME/...，clone 到哪都能跑）；
# ST 默认是 DIR 的上一级/state，也可用 WECHAT_BRIDGE_STATE 覆盖。
DIR="$(cd "$(dirname "$0")" && pwd)"
ST="${WECHAT_BRIDGE_STATE:-$(dirname "$DIR")/state}"
PIDF="$ST/bridge.pid"
LOG="$ST/bridge.log"
mkdir -p "$ST"

alive() { [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF")" 2>/dev/null; }

case "${1:-start}" in
  start)
    if alive; then echo "already running pid=$(cat "$PIDF")"; exit 0; fi
    # 起新进程前先清理残留（pidfile 丢失时防双进程）
    pkill -9 -f "node bridg[e].js" 2>/dev/null || true
    sleep 1
    rm -f "$PIDF"
    cd "$DIR"
    nohup node bridge.js >>"$LOG" 2>&1 &
    echo $! > "$PIDF"
    echo "started pid=$!"
    ;;
  stop)
    if [ -f "$PIDF" ]; then
      pid="$(cat "$PIDF" 2>/dev/null || true)"
      if [ -n "${pid:-}" ] && kill -0 "$pid" 2>/dev/null; then
        kill "$pid" 2>/dev/null || true
        # 等进程真正退出（SIGTERM 只是置标志位，in-flight 的退避 sleep 可能要几十秒）
        for _ in $(seq 1 15); do
          kill -0 "$pid" 2>/dev/null || break
          sleep 1
        done
        if kill -0 "$pid" 2>/dev/null; then
          echo "process $pid did not exit on SIGTERM, kill -9"
          kill -9 "$pid" 2>/dev/null || true
          sleep 1
        fi
      fi
      rm -f "$PIDF"
    fi
    # 兜底：清理任何残留的 bridge 进程（防双进程抢 outbox）
    pkill -9 -f "node bridg[e].js" 2>/dev/null || true
    echo "stopped"
    ;;
  restart) "$0" stop; sleep 1; "$0" start ;;
  status)
    if alive; then echo "running pid=$(cat "$PIDF") started=$(ps -o lstart= -p "$(cat "$PIDF")" 2>/dev/null || echo ?)"
    else echo "not running"; fi
    ;;
  log) tail -n "${2:-50}" "$LOG" ;;
esac
