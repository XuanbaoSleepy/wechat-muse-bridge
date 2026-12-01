#!/usr/bin/env bash
# 示例脚本：Muse 平台 hook 轮询脚本，需 hook 运行时（HATCH_HOOK_RUNTIME）才能用；
# 非 Muse 环境请改用 cron（见 docs/stable-guide-v2.md §6.4 降级方案）。
# wechat-reply-fallback-hook.sh — 微信入站回复兜底的 hook 轮询脚本
#
# 每 5 分钟跑一次 wechat-reply-watchdog.sh（只检测不修复），平时保持 silent，
# 只有 FALLBACK_NEEDED（有消息超 4 分钟无人回）时才 wake，让 worker 上报主 agent 接管。
# 替代旧 cron wechat-reply-fallback：检测频率、阈值、升级节流全部不变，
# 只是健康时不再每次起一个 agent。
set -euo pipefail
source "$HATCH_HOOK_RUNTIME"

WATCHDOG="${WECHAT_BRIDGE_HOME:-$HOME/workspace/wechat-clawbot}/bridge/wechat-reply-watchdog.sh"

if out=$("$WATCHDOG" 2>&1); then
  first=$(printf '%s\n' "$out" | head -n1)
  if [[ "$first" == FALLBACK_NEEDED* ]]; then
    msgs=$(printf '%s\n' "$out" | tail -n +2 | jq -R -s 'split("\n") | map(select(length > 0))')
    payload=$(jq -n --arg first "$first" --argjson msgs "$msgs" '{first: $first, messages: $msgs}')
    wake "fallback_needed" "$payload"
  else
    silent "$first" '{}'
  fi
else
  payload=$(jq -n --arg output "$out" '{output: $output}')
  wake "watchdog_failed" "$payload"
fi
