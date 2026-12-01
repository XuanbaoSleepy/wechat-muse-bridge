#!/usr/bin/env bash
#
# wechat-stall-watchdog.sh — DRAFT（尚未接入任何定时任务，需用户批准后启用）
#
# 背景（2026-10-05 实测）：9-29 至 10-05 共 44 次"接收轮询停滞"，
# 44/44 次都紧跟在 "systemd unit reinstalled" 之后——
# 环境抖动（VM 替换）会删掉 /etc/systemd/system 下的 unit，
# systemd 秒级拉起层失效，桥就卡死，直到 10 分钟一轮的 wechat-probe.sh 来兜底。
# 实测盲区：平均 412 秒（约 7 分钟），最长 1406 秒（约 23 分钟）；一旦被探测到，约 48 秒即恢复。
#
# 本脚本只做"被动三检查"（进程存活 / status.json=ok / 轮询新鲜度），
# 不做 getconfig / typing 脉冲（后者会让对方手机频繁闪"正在输入"，3 分钟一轮太扰）。
# 发现停滞 → 走 start-bridge.sh restart → 45 秒后复查；15 分钟冷却期内不再重复重启。
#
# 输出：VERDICT= 行 + 追加 $BASE/probe.log（[watchdog] 标记）。
# 测试覆盖（不碰生产路径）：
#   WCP_BASE=状态目录  WCP_BRIDGE_CTL=启停脚本  WCP_COOLDOWN_SEC=冷却秒数
set -euo pipefail

BASE="${WCP_BASE:-$HOME/workspace/wechat-clawbot/state}"
CTL="${WCP_BRIDGE_CTL:-$(cd "$(dirname "$0")" && pwd)/start-bridge.sh}"
COOLDOWN="${WCP_COOLDOWN_SEC:-900}"
PIDF="$BASE/bridge.pid"
STATUSF="$BASE/status.json"
STATEF="$BASE/stall-watchdog.json"
PLOG="$BASE/probe.log"

now=$(date +%s)
verdict="OK"; diag=""

plog() { echo "$(date -u +%FT%TZ) [watchdog] $*" >>"$PLOG"; }

[ -f "$STATEF" ] || echo '{"last_restart_ts":0,"restarts_today":0}' >"$STATEF"
last_restart_ts=$(jq -r '.last_restart_ts // 0' "$STATEF" 2>/dev/null || echo 0)
set_restart_ts() {
  jq --argjson t "$1" '.last_restart_ts=$t' "$STATEF" >"$STATEF.tmp" && mv "$STATEF.tmp" "$STATEF"
}

proc_alive() {
  [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF" 2>/dev/null)" 2>/dev/null
}
poll_age() {
  local lp; lp=$(jq -r '.last_poll // ""' "$STATUSF" 2>/dev/null || echo "")
  [ -z "$lp" ] && echo 999999 && return
  local t; t=$(date -d "$lp" +%s 2>/dev/null || echo 0)
  echo $((now - t))
}
st_status() { jq -r '.status // ""' "$STATUSF" 2>/dev/null || echo ""; }
healthy() {
  proc_alive || return 1
  [ "$(st_status)" = "ok" ] || return 1
  [ "$(poll_age)" -le 180 ] || return 1
  return 0
}

# ---------- 主流程 ----------
reason=""
if ! proc_alive; then reason="桥接进程不在"
elif [ "$(st_status)" != "ok" ]; then reason="状态异常($(st_status))"
elif [ "$(poll_age)" -gt 180 ]; then reason="接收轮询停滞$(poll_age)秒"
fi

if [ -z "$reason" ]; then
  verdict="OK"; diag="进程/状态/轮询均正常"
  echo "VERDICT=$verdict"; echo "DIAG=$diag"; exit 0
fi

# 冷却：15 分钟内已重启过则只记录，不重复拉（防止重启风暴）
if [ $((now - last_restart_ts)) -lt "$COOLDOWN" ]; then
  verdict="OK_SOFT"; diag="停滞（${reason}），距上次重启不足15分钟，跳过"
  plog "cooldown skip: $reason"
  echo "VERDICT=$verdict"; echo "DIAG=$diag"; exit 0
fi

plog "restart: $reason"
rc=0
"$CTL" restart >/dev/null 2>&1 || rc=$?
sleep 45
set_restart_ts "$now"
if [ "$rc" -eq 0 ] && healthy; then
  verdict="RECOVERED"; diag="曾中断（${reason}），已自动重启恢复"
  plog "recovered: $reason"
else
  verdict="NEEDS_USER"; diag="中断（${reason}），自动重启后仍未恢复"
  plog "unrecovered: $reason"
fi
echo "VERDICT=$verdict"; echo "DIAG=$diag"
