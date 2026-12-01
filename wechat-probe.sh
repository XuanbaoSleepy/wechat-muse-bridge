#!/usr/bin/env bash
#
# wechat-probe.sh — 微信收发链路自检（每 30 分钟由定时任务调用）
#
# 做什么：
#   1. 检查桥接进程是否存活、接收轮询是否新鲜（被动证据）
#   2. 主动调一次微信接口(getconfig)验证 token/网络/会话（用户无感知）
#   3. 发一次"正在输入"脉冲再取消，验证真实发送通路（对方手机闪一下"正在输入"约2秒，
#      无消息、无通知、无痕迹）
#   4. 检查待发队列是否堆积不推进
#   发现中断 → 自动重启桥接（不丢排队消息）→ 复查；修不好才报 NEEDS_USER，
#   同一轮故障只告警一次，恢复后计数清零。
#
# 输出：以 VERDICT= 开头的一行 + 若干 DIAG= 诊断行；同时追加 state/probe.log。
#   VERDICT=OK                        一切正常
#   VERDICT=OK_SKIP                   无需动作的状态（等用户扫码等，已有其它监控负责提醒）
#   VERDICT=OK_SOFT                   轻微异常一次，继续观察（不打扰）
#   VERDICT=RECOVERED                 发现故障并已自动修好
#   VERDICT=NEEDS_USER                自动修不好，需要通知用户（本轮第一次）
#   VERDICT=NEEDS_USER_ALREADY_ALERTED 自动修不好，但本轮已通知过，保持静默
#
# 测试覆盖（不碰生产路径）：
#   WCP_BASE=状态目录  WCP_BRIDGE_CTL=启停脚本
set -euo pipefail

BASE="${WCP_BASE:-$HOME/workspace/wechat-clawbot/state}"
CTL="${WCP_BRIDGE_CTL:-$(cd "$(dirname "$0")" && pwd)/start-bridge.sh}"
PIDF="$BASE/bridge.pid"
STATUSF="$BASE/status.json"
INBOX="$BASE/inbox.jsonl"
OUTBOX="$BASE/outbox.jsonl"
OUTBOX_SENT="$BASE/outbox_sent.txt"
CRED="$BASE/credentials.json"
PROBE="$BASE/probe.json"
PLOG="$BASE/probe.log"

now=$(date +%s)
verdict="OK"
diag=""

plog() { echo "$(date -u +%FT%TZ) [probe] $*" >>"$PLOG"; }

# ---------- probe 状态 ----------
probe_get() { jq -r "$1 // $2" "$PROBE" 2>/dev/null || echo "$2"; }
if [ ! -f "$PROBE" ]; then
  echo '{"last_ok_ts":0,"consec_fail":0,"consec_soft":0,"incident_seq":0,"cur_incident":0,"alerted_incident":0,"last_restart_ts":0,"last_restart_ok":true,"last_pending":-1,"last_pending_ts":0}' >"$PROBE"
fi
consec_fail=$(probe_get '.consec_fail' 0)
consec_soft=$(probe_get '.consec_soft' 0)
incident_seq=$(probe_get '.incident_seq' 0)
cur_incident=$(probe_get '.cur_incident' 0)
alerted_incident=$(probe_get '.alerted_incident' 0)
last_pending=$(probe_get '.last_pending' -1)
last_pending_ts=$(probe_get '.last_pending_ts' 0)

probe_set() {
  local tmp="$PROBE.tmp"
  jq --argjson cf "$consec_fail" --argjson cs "$consec_soft" \
     --argjson is "$incident_seq" --argjson ci "$cur_incident" \
     --argjson ai "$alerted_incident" --argjson lo "$1" \
     --argjson rt "$2" --argjson rok "$3" \
     --argjson lp "$last_pending" --argjson lpt "$last_pending_ts" \
     '.consec_fail=$cf|.consec_soft=$cs|.incident_seq=$is|.cur_incident=$ci|.alerted_incident=$ai
      |.last_ok_ts=$lo|.last_restart_ts=$rt|.last_restart_ok=$rok
      |.last_pending=$lp|.last_pending_ts=$lpt' "$PROBE" >"$tmp" && mv "$tmp" "$PROBE"
}
# 持久化（last_ok_ts / last_restart_* 由调用处传入当前值）
save_probe() { # $1=last_ok_ts $2=last_restart_ts $3=last_restart_ok(true/false)；空=保持原值
  local lo="${1:-$(probe_get '.last_ok_ts' 0)}"
  local rt="${2:-$(probe_get '.last_restart_ts' 0)}"
  local rok="$3"
  [ -n "$rok" ] || rok=$(probe_get '.last_restart_ok' true)
  probe_set "$lo" "$rt" "$rok"
}
new_incident() {
  incident_seq=$((incident_seq + 1)); cur_incident=$incident_seq; alerted_incident=0
}
resolve_incident() { cur_incident=0; consec_fail=0; consec_soft=0; }
need_user_verdict() { # 同一轮故障只告警一次
  if [ "$alerted_incident" = "$cur_incident" ] && [ "$cur_incident" != "0" ]; then
    verdict="NEEDS_USER_ALREADY_ALERTED"
  else
    verdict="NEEDS_USER"; alerted_incident=$cur_incident
  fi
}

# ---------- 基础检查 ----------
proc_alive() {
  [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF" 2>/dev/null)" 2>/dev/null
}
st_status() { jq -r '.status // ""' "$STATUSF" 2>/dev/null || echo ""; }
poll_age() {
  local lp; lp=$(jq -r '.last_poll // ""' "$STATUSF" 2>/dev/null || echo "")
  [ -z "$lp" ] && echo 999999 && return
  local t; t=$(date -d "$lp" +%s 2>/dev/null || echo 0)
  echo $((now - t))
}
pending_count() {
  local total=0 sent=0
  [ -f "$OUTBOX" ] && total=$(grep -c . "$OUTBOX" 2>/dev/null || echo 0)
  [ -f "$OUTBOX_SENT" ] && sent=$(tr -dc '0-9' <"$OUTBOX_SENT" 2>/dev/null || echo 0)
  [ -z "$sent" ] && sent=0
  echo $((total - sent))
}
healthy() {
  proc_alive || return 1
  [ "$(st_status)" = "ok" ] || return 1
  [ "$(poll_age)" -le 150 ] || return 1
  return 0
}

do_restart() { # $1=原因 → 设置 verdict=RECOVERED 或 NEEDS_USER*
  local reason="$1"
  plog "restart: $reason"
  # 同一轮故障只建一个 incident：恢复前重复探测不再建新 incident，避免重复告警
  if [ "$cur_incident" = "0" ]; then new_incident; fi
  local rc=0
  "$CTL" restart >/dev/null 2>&1 || rc=$?
  sleep 45
  if [ "$rc" -eq 0 ] && healthy; then
    verdict="RECOVERED"; diag="曾中断（${reason}），已自动重启恢复"
    resolve_incident
    save_probe "$now" "$now" true
    plog "recovered: $reason"
  else
    consec_fail=$((consec_fail + 1))
    diag="中断（${reason}），自动重启后仍未恢复（连续${consec_fail}次）"
    need_user_verdict
    save_probe "" "$now" false
    plog "unrecovered: $reason"
  fi
}

# ---------- 主动 API 探测（用户无感知的 getconfig + 2 秒输入脉冲） ----------
api_call() { # $1=endpoint $2=json body → 输出响应体；返回值：0=成功 2=网络失败 3=HTTP错误
  local resp http
  resp=$(curl -s -m 12 -w '\n%{http_code}' -X POST "$1" \
    -H 'Content-Type: application/json' \
    -H 'AuthorizationType: ilink_bot_token' \
    -H "Authorization: Bearer $TOKEN" \
    -H 'iLink-App-Id: bot' -H 'iLink-App-ClientVersion: 132105' \
    -H "X-WECHAT-UIN: $(head -c4 /dev/urandom | od -An -tu4 | tr -d ' \n' | base64)" \
    -d "$2" 2>/dev/null) || return 2
  http=$(tail -n1 <<<"$resp")
  resp=$(sed '$d' <<<"$resp")
  [ "$http" -ge 200 ] && [ "$http" -lt 300 ] || return 3
  echo "$resp"
}

# ---------- systemd 自愈层自修复 ----------
# wechat-bridge.service 只在 /etc 下存在时才生效，而 /etc 在 VM 替换/重启后会丢失；
# unit 备份放在 bridge 目录（随 home 持久化）。缺失时自动重装，保证秒级拉起层一直在线。
# 本函数只做"重装+纳入监管"，不改变主流程的健康判断与重启逻辑。
ensure_systemd_unit() {
  local unit=/etc/systemd/system/wechat-bridge.service
  [ -f "$unit" ] && return 0
  [ "$(id -u)" = "0" ] || return 0
  local src; src="$(dirname "$CTL")/wechat-bridge.service"
  [ -f "$src" ] || return 0
  command -v systemctl >/dev/null 2>&1 || return 0
  cp "$src" "$unit" 2>/dev/null || return 0
  systemctl daemon-reload >/dev/null 2>&1 || true
  systemctl enable wechat-bridge.service >/dev/null 2>&1 || true
  # 桥接活着则纳入监管（start 脚本有"已在运行"保护，不会双起）；
  # 若已死，主流程的 do_restart 会负责拉起。
  systemctl start wechat-bridge.service >/dev/null 2>&1 || true
  plog "systemd unit reinstalled"
}

# ================= 主流程 =================
ensure_systemd_unit
ST=$(st_status)
case "$ST" in
  token_expired|need_verifycode|bind_waiting|bind_failed)
    verdict="OK_SKIP"; diag="状态=${ST}，需用户扫码，已有其它监控负责提醒"
    save_probe "$now" "" ""
    plog "skip: $ST"
    echo "VERDICT=$verdict"; echo "DIAG=$diag"; exit 0 ;;
esac

# --- A. 硬故障：进程死 / 状态异常 / 轮询停滞 ---
reason=""
if ! proc_alive; then reason="桥接进程不在"
elif [ "$ST" != "ok" ]; then reason="状态异常(${ST})"
elif [ "$(poll_age)" -gt 150 ]; then reason="接收轮询停滞$(poll_age)秒"
fi

# --- B. 发件箱堆积 ---
PEND=$(pending_count)
if [ "$PEND" -gt 0 ]; then
  if [ "$last_pending" = "$PEND" ] && [ $((now - last_pending_ts)) -gt 1500 ]; then
    reason="待发消息${PEND}条超过25分钟未推进"
  fi
fi
if [ "$PEND" != "$last_pending" ]; then last_pending=$PEND; last_pending_ts=$now; fi

if [ -n "$reason" ]; then
  do_restart "$reason"
  echo "VERDICT=$verdict"; echo "DIAG=$diag"; exit 0
fi

# --- C. 进程与轮询正常 → 主动验证接口与发送通路 ---
if [ ! -f "$CRED" ] || [ ! -f "$INBOX" ]; then
  verdict="OK"; diag="缺少探测所需的会话信息，本轮只做被动检查"
  save_probe "$now" "" ""
  plog "ok (passive only)"
  echo "VERDICT=$verdict"; echo "DIAG=$diag"; exit 0
fi
TOKEN=$(jq -r '.bot_token // ""' "$CRED" 2>/dev/null || echo "")
BASE_URL=$(jq -r '.base_url // ""' "$CRED" 2>/dev/null || echo "")
ILINK_UID=$(jq -r '.ilink_user_id // ""' "$CRED" 2>/dev/null || echo "")
CTX=$(tail -n1 "$INBOX" 2>/dev/null | jq -r '.context_token // ""' 2>/dev/null || echo "")
if [ -z "$TOKEN" ] || [ -z "$CTX" ]; then
  verdict="OK"; diag="无可用会话凭证，本轮只做被动检查"
  save_probe "$now" "" ""
  plog "ok (no ctx)"
  echo "VERDICT=$verdict"; echo "DIAG=$diag"; exit 0
fi

soft_fail() { # $1=原因
  consec_soft=$((consec_soft + 1))
  if [ "$consec_soft" -ge 2 ]; then
    consec_soft=0
    do_restart "接口探测连续失败($1)"
  else
    verdict="OK_SOFT"; diag="接口探测一次异常($1)，继续观察"
    save_probe "$now" "" ""
    plog "soft fail: $1"
  fi
}

rc=0
CFG=$(api_call "$BASE_URL/ilink/bot/getconfig" \
  "{\"ilink_user_id\":\"$ILINK_UID\",\"context_token\":\"$CTX\",\"base_info\":{\"channel_version\":\"2.4.9\",\"bot_agent\":\"Muse/1.0\"}}") || rc=$?
if [ $rc -eq 2 ]; then
  do_restart "微信服务连接失败"
  echo "VERDICT=$verdict"; echo "DIAG=$diag"; exit 0
elif [ $rc -eq 3 ]; then
  soft_fail "getconfig HTTP异常"; echo "VERDICT=$verdict"; echo "DIAG=$diag"; exit 0
fi
if echo "$CFG" | grep -q '"ret":-14'; then
  verdict="OK_SKIP"; diag="token 已过期，需用户扫码，已有其它监控负责提醒"
  save_probe "$now" "" ""
  plog "skip: token -14"
  echo "VERDICT=$verdict"; echo "DIAG=$diag"; exit 0
fi
TICKET=$(echo "$CFG" | jq -r '.typing_ticket // ""' 2>/dev/null || echo "")
if [ -z "$TICKET" ]; then
  soft_fail "getconfig 无 typing_ticket"; echo "VERDICT=$verdict"; echo "DIAG=$diag"; exit 0
fi

# 输入脉冲：显示"正在输入"约2秒后取消（无消息、无通知、无痕迹）
PULSE_OK=true
api_call "$BASE_URL/ilink/bot/sendtyping" \
  "{\"ilink_user_id\":\"$ILINK_UID\",\"typing_ticket\":\"$TICKET\",\"status\":1,\"base_info\":{\"channel_version\":\"2.4.9\",\"bot_agent\":\"Muse/1.0\"}}" >/dev/null || PULSE_OK=false
sleep 2
api_call "$BASE_URL/ilink/bot/sendtyping" \
  "{\"ilink_user_id\":\"$ILINK_UID\",\"typing_ticket\":\"$TICKET\",\"status\":2,\"base_info\":{\"channel_version\":\"2.4.9\",\"bot_agent\":\"Muse/1.0\"}}" >/dev/null || true
if [ "$PULSE_OK" = false ]; then
  soft_fail "输入脉冲发送失败"; echo "VERDICT=$verdict"; echo "DIAG=$diag"; exit 0
fi

# --- 全通过 ---
verdict="OK"; diag="进程/轮询/接口/发送通路全部正常"
if [ "$cur_incident" != "0" ]; then resolve_incident; fi
save_probe "$now" "" ""
plog "ok"
echo "VERDICT=$verdict"; echo "DIAG=$diag"
