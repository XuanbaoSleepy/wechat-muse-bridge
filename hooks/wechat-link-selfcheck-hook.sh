#!/usr/bin/env bash
# 示例脚本：Muse 平台 hook 轮询脚本，需 hook 运行时（HATCH_HOOK_RUNTIME）才能用；
# 非 Muse 环境请改用 cron（见 docs/stable-guide-v2.md §6.4 降级方案）。
# wechat-link-selfcheck-hook.sh — 微信收发链路自检的 hook 轮询脚本
#
# 每 10 分钟跑一次 wechat-probe.sh（自检 + 自动重启恢复都在脚本内完成），
# 只有 NEEDS_USER（自动修不好）时才 wake；OK / OK_SKIP / OK_SOFT /
# RECOVERED / NEEDS_USER_ALREADY_ALERTED 一律 silent。
# 替代旧 cron wechat-link-selfcheck：检测频率与自愈逻辑全部不变，
# 只是健康时不再每次起一个 agent。
# 脚本本身跑失败（无 VERDICT 行或非零退出）时 wake 上报，绝不静默吞掉故障。
set -euo pipefail
source "$HATCH_HOOK_RUNTIME"

PROBE="${WECHAT_BRIDGE_HOME:-$HOME/workspace/wechat-clawbot}/bridge/wechat-probe.sh"

if out=$("$PROBE" 2>&1); then
  verdict=$(printf '%s\n' "$out" | grep '^VERDICT=' | cut -d= -f2 || true)
  diag=$(printf '%s\n' "$out" | grep '^DIAG=' | cut -d= -f2- || true)
  if [ -z "$verdict" ]; then
    payload=$(jq -n --arg output "$out" '{output: $output}')
    wake "probe_no_verdict" "$payload"
  elif [ "$verdict" = "NEEDS_USER" ]; then
    payload=$(jq -n --arg diag "$diag" '{diag: $diag}')
    wake "needs_user" "$payload"
  else
    silent "verdict=$verdict" '{}'
  fi
else
  payload=$(jq -n --arg output "$out" '{output: $output}')
  wake "probe_failed" "$payload"
fi
