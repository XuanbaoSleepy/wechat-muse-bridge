#!/usr/bin/env bash
#
# wechat-reply-watchdog.sh — 微信入站回复兜底看门狗
#
# 背景：桥（bridge.js）收到用户的微信消息后写入 inbox.jsonl，
# 由 wechat-inbox hook 唤醒的中继 worker 读 inbox、把回复写进 outbox.jsonl，桥负责发出。
# 若中继 worker 卡住/挂掉（2026-10-02 seq 6 实测：两次唤醒均超时未回复，
# 靠主 agent 手动接管才发出），消息会一直躺在那里没人回。
#
# 本脚本只检测不修复：发现"已入站超过阈值还没人写回复"的消息时，
# 输出 FALLBACK_NEEDED 供定时任务上报主 agent 接管生成回复。
#
# 覆盖判定：seq <= replied_watermark（已发）或已有 outbox 条目引用该 seq
# （回复已写好、哪怕还没发出去）都算有人管，不触发接管。
#
# 升级节流：同一条卡住消息最多上报 MAX_ESCALATIONS 次，
# 每次至少间隔 RE_ESCALATE_S 秒，避免接管方也故障时反复上报。
#
# 输出（首行前缀）：
#   NONE ...                 无需接管（无消息 / 太新 / 已覆盖 / 节流中 / 上报次数用尽）
#   SKIP bridge_status=...   桥状态非 ok（掉线/绑定/重启），链路层自检负责，这里不插手
#   FALLBACK_NEEDED ...      需要接管，其后附 MSG 行（seq + 原文）
#
# 测试覆盖（不碰生产状态）：
#   WCRW_BASE=状态目录  WCRW_THRESHOLD_S=阈值秒  WCRW_RE_ESCALATE_S=再报间隔  WCRW_MAX_ESCALATIONS=最多上报次数
set -euo pipefail

BASE="${WCRW_BASE:-$HOME/workspace/wechat-clawbot/state}"
THRESHOLD_S="${WCRW_THRESHOLD_S:-240}"
RE_ESCALATE_S="${WCRW_RE_ESCALATE_S:-600}"
MAX_ESCALATIONS="${WCRW_MAX_ESCALATIONS:-3}"

STATUSF="$BASE/status.json"
INBOX="$BASE/inbox.jsonl"
OUTBOX="$BASE/outbox.jsonl"
WATERMARK="$BASE/replied_watermark.txt"
STATEF="$BASE/reply_watchdog_state.json"

now=$(date +%s)

# 桥状态非 ok：掉线、扫码、重启都归链路层自检管，本看门狗不插手
st=$(jq -r '.status // ""' "$STATUSF" 2>/dev/null || echo "")
if [ "$st" != "ok" ]; then
  echo "SKIP bridge_status=$st"
  exit 0
fi

wm=0
if [ -f "$WATERMARK" ]; then
  wm=$(tr -dc '0-9' <"$WATERMARK" 2>/dev/null || echo 0)
fi
[ -n "$wm" ] || wm=0

# 已被回复覆盖到的最大 seq：水位与 outbox 引用取大者
covered=$wm
if [ -f "$OUTBOX" ]; then
  m=$(jq -s 'map(.reply_to_seq // 0) | max // 0' "$OUTBOX" 2>/dev/null || echo 0)
  [ "$m" -gt "$covered" ] && covered=$m
fi

if [ ! -f "$INBOX" ]; then
  echo "NONE no_inbox"
  exit 0
fi

# 未覆盖的入站消息（seq > covered），文件顺序即 seq 升序，最多取前 5 条
pending=$(jq -c --argjson c "$covered" 'select(.seq > $c)' "$INBOX" 2>/dev/null | head -5 || true)
if [ -z "$pending" ]; then
  echo "NONE all_covered wm=$wm covered=$covered"
  exit 0
fi

first=$(printf '%s\n' "$pending" | head -1)
oldest_seq=$(printf '%s' "$first" | jq -r '.seq')
oldest_ts_ms=$(printf '%s' "$first" | jq -r '.ts // 0')
age_s=$(( now - oldest_ts_ms / 1000 ))
[ "$age_s" -ge 0 ] || age_s=0
if [ "$age_s" -lt "$THRESHOLD_S" ]; then
  echo "NONE pending_young oldest_seq=$oldest_seq age_s=$age_s threshold=$THRESHOLD_S"
  exit 0
fi

# 升级节流：同一 oldest_seq 的上报计数与上次时间
count=0
last_ts=0
if [ -f "$STATEF" ]; then
  st_seq=$(jq -r '.seq // 0' "$STATEF" 2>/dev/null || echo 0)
  if [ "$st_seq" = "$oldest_seq" ]; then
    count=$(jq -r '.count // 0' "$STATEF" 2>/dev/null || echo 0)
    last_ts=$(jq -r '.last_ts // 0' "$STATEF" 2>/dev/null || echo 0)
  fi
fi
if [ "$count" -ge "$MAX_ESCALATIONS" ]; then
  echo "NONE escalation_exhausted oldest_seq=$oldest_seq count=$count age_s=$age_s"
  exit 0
fi
if [ "$count" -gt 0 ] && [ $((now - last_ts)) -lt "$RE_ESCALATE_S" ]; then
  echo "NONE throttled oldest_seq=$oldest_seq count=$count age_s=$age_s"
  exit 0
fi

jq -n --argjson s "$oldest_seq" --argjson c $((count + 1)) --argjson t "$now" \
  '{seq:$s,count:$c,last_ts:$t}' >"$STATEF.tmp" && mv "$STATEF.tmp" "$STATEF"

echo "FALLBACK_NEEDED oldest_seq=$oldest_seq age_s=$age_s escalation=$((count + 1)) watermark=$wm"
printf '%s\n' "$pending" | while IFS= read -r line; do
  seq=$(printf '%s' "$line" | jq -r '.seq')
  txt=$(printf '%s' "$line" | jq -r '.text // "" | gsub("\n"; " ")' | head -c 600)
  printf 'MSG seq=%s text=%s\n' "$seq" "$txt"
done
