#!/usr/bin/env bash
# 示例脚本：Muse 平台 hook 轮询脚本，需 hook 运行时（HATCH_HOOK_RUNTIME）才能用；
# 非 Muse 环境请改用 cron（见 docs/stable-guide-v2.md §6.4 降级方案）。
# wechat-inbox-watch: 轮询微信 bridge 的 inbox，发现 用户 的新消息或 token 过期时唤醒 worker。
set -euo pipefail
source "$HATCH_HOOK_RUNTIME"

BASE="${WECHAT_BRIDGE_STATE:-$HOME/workspace/wechat-clawbot/state}"
INBOX="$BASE/inbox.jsonl"
WATERMARK="$BASE/replied_watermark.txt"
STATUS="$BASE/status.json"
HOOK_STATE="$HOME/hooks/state/wechat"
LOCK="$HOOK_STATE/worker.lock"
mkdir -p "$HOOK_STATE"
now=$(date +%s)

# ---- 1. 需要 用户 操作 / 绑定成功：每个（状态，周期）只通知一次 ----
if [ -f "$STATUS" ]; then
  st=$(jq -r '.status // ""' "$STATUS" 2>/dev/null || echo "")
  if [ "$st" = "token_expired" ] || [ "$st" = "need_verifycode" ]; then
    epoch=$(jq -r '.since // .updated_at // ""' "$STATUS" 2>/dev/null || echo "")
    key="${st}:${epoch}"
    notified=$(cat "$HOOK_STATE/action_notified" 2>/dev/null || echo "")
    if [ -n "$epoch" ] && [ "$notified" != "$key" ]; then
      printf '%s' "$key" > "$HOOK_STATE/action_notified"
      wake "wechat_action_needed" "$(jq -n --arg s "$st" --arg e "$epoch" '{status: $s, since: $e}')"
    fi
    silent "$st since $epoch, waiting for user action"
  fi
  if [ "$st" = "ok" ]; then
    bound_at=$(jq -r '.bound_at // ""' "$STATUS" 2>/dev/null || echo "")
    if [ -n "$bound_at" ]; then
      key="bound:${bound_at}"
      notified=$(cat "$HOOK_STATE/bound_notified" 2>/dev/null || echo "")
      if [ "$notified" != "$key" ]; then
        printf '%s' "$key" > "$HOOK_STATE/bound_notified"
        wake "wechat_bound" "$(jq -n --arg b "$bound_at" '{bound_at: $b}')"
      fi
    fi
  fi
fi

# ---- 2. 新消息：watermark 之后还有未回复的 seq ----
[ -f "$INBOX" ] || silent "no inbox yet"
wm=0
[ -f "$WATERMARK" ] && wm=$(cat "$WATERMARK" 2>/dev/null | tr -dc '0-9' || echo 0)
[ -z "$wm" ] && wm=0
latest=$(jq -s 'map(.seq // 0) | max // 0' "$INBOX" 2>/dev/null || echo 0)
[ "$latest" -gt "$wm" ] || silent "no new messages (latest=$latest wm=$wm)"

# ---- 3. worker 锁：防止重复唤醒（锁过期 180s 则视为 worker 挂了）----
if [ -f "$LOCK" ]; then
  lock_ts=$(cat "$LOCK" 2>/dev/null | tr -dc '0-9' || echo 0)
  [ -z "$lock_ts" ] && lock_ts=0
  if [ $(( now - lock_ts )) -lt 180 ]; then
    silent "worker active (lock age $(( now - lock_ts ))s), latest=$latest wm=$wm"
  fi
  log "stale lock, re-waking"
fi
printf '%s' "$now" > "$LOCK"
wake "wechat_new_message" "$(jq -n --argjson f "$wm" --argjson t "$latest" '{from_seq: $f, to_seq: $t}')"
