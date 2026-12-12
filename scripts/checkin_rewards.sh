#!/bin/bash
# WorkBuddy 成长中心每月活跃地图奖励兑换（profile/growth-center → 兑换奖励）
# 作用：查询 streak 接口的 redemption_status，凡状态为 available 的梯队（7d/14d/28d）
#       自动 POST /activity/growth/redeem 完成兑换（积分/能量/补签卡/抽奖机会）。
#       无显式"签到"动作，纯增量：全部 locked/claimed 时静默记日志退出 0。
# 用法: checkin_rewards.sh          检查并兑换（定时任务用）
#       checkin_rewards.sh verify   晚间核验：语义相同（兑换本身幂等，可安全重复跑）
# 凭证：本 skill config/token（有效期约 30 天，到期自动续期）
set -u

MODE="${1:-claim}"
# 解析脚本自身真实路径（兼容软链接、任意 cwd 调用）：沙盒/本机安装路径各不相同，
# 一律以脚本实际所在位置推导 skill 根目录，凭证因此必然落在 skill 自身的持久化目录内
SELF="${BASH_SOURCE[0]:-$0}"
while [ -L "$SELF" ]; do SELF="$(readlink "$SELF")"; done
DIR="$(cd "$(dirname "$SELF")/.." && pwd)" || { echo "无法定位 skill 根目录" >&2; exit 1; }
CONFIG_DIR="${WB_CONFIG_DIR:-$DIR/config}"
TOKEN_FILE="$CONFIG_DIR/token"
UID_FILE="$CONFIG_DIR/user_id"
LOG_DIR="$DIR/logs"
LOG="$LOG_DIR/checkin.log"
BASE="https://www.workbuddy.cn"

mkdir -p "$LOG_DIR" "$CONFIG_DIR"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [奖励兑换] $*" | tee -a "$LOG"; }

# 跨平台：macOS 用 osascript 弹通知；Windows（Git Bash）用 PowerShell Toast；都没有就只记日志
notify() {
  [ "${WB_DISABLE_NOTIFY:-0}" = "1" ] && return 0
  if command -v osascript >/dev/null 2>&1; then
    osascript -e "display notification \"$1\" with title \"WorkBuddy 活跃地图奖励\"" 2>/dev/null || true
  elif command -v powershell.exe >/dev/null 2>&1; then
    powershell.exe -NoProfile -Command "[void][Windows.UI.Notifications.ToastNotificationManager,Windows.UI.Notifications,ContentType=WindowsRuntime];\$x=[Windows.UI.Notifications.ToastNotificationManager]::GetTemplateContent(1);\$x.GetElementsByTagName('text')[0].AppendChild(\$x.CreateTextNode('WorkBuddy 活跃地图奖励'))|Out-Null;\$x.GetElementsByTagName('text')[1].AppendChild(\$x.CreateTextNode('$1'))|Out-Null;[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('WorkBuddy').Show([Windows.UI.Notifications.ToastNotification]::new(\$x))" >/dev/null 2>&1 || true
  fi
}

# 跨平台：macOS 是 BSD date（-r 秒），Linux/Git Bash 是 GNU date（-d @秒）
fmtdate() { date -r "$1" '+%Y-%m-%d' 2>/dev/null || date -d "@$1" '+%Y-%m-%d'; }

# Windows 上 python 命令名可能是 python / py
PY="$(command -v python3 || command -v python || command -v py)"
[ -n "$PY" ] || { echo "需要 python3/python/py，请先安装 Python 3" >&2; exit 1; }

fail() { log "ERROR: $1"; notify "活跃地图奖励兑换失败：$1"; exit 1; }

[ -f "$TOKEN_FILE" ] || { log "未找到凭证，跳过（由积分签到分支负责初始化）"; exit 0; }
TOKEN=$(cat "$TOKEN_FILE")
WB_UID=$(cat "$UID_FILE" 2>/dev/null || true)
[ -n "$WB_UID" ] || fail "缺少 $UID_FILE"

# 本地预检 token 过期时间（JWT payload 的 exp）
EXP=$("$PY" -c "
import json, base64
p = '$TOKEN'.split('.')[1]
p += '=' * (-len(p) % 4)
print(json.loads(base64.urlsafe_b64decode(p))['exp'])
" 2>/dev/null) || fail "token 格式异常，请重新提取"
NOW=$(date +%s)
# token 已过期或 3 天内将过期：自动续期
# 优先用保存的 refresh token 直接调接口（不碰 App）；失败才走 extract_token.sh 读本地凭证文件兜底
EXTRACT="$DIR/scripts/extract_token.sh"
REFRESH="$DIR/scripts/refresh_token.sh"
if [ $((EXP - NOW)) -lt 259200 ]; then
  if [ "${WB_REFRESH_TRIED:-0}" != "1" ]; then
    log "token 将于 $(fmtdate "$EXP") 过期，尝试自动续期..."
    if [ -f "$REFRESH" ] && bash "$REFRESH" >>"$LOG" 2>&1; then
      log "已通过 refresh token 续期"
      exec env WB_REFRESH_TRIED=1 bash "$0" "$@"
    fi
    if [ -f "$EXTRACT" ] && bash "$EXTRACT" >>"$LOG" 2>&1; then
      log "凭证重建成功"
      exec env WB_REFRESH_TRIED=1 bash "$0" "$@"
    fi
    fail "token 自动续期失败，请打开 WorkBuddy 确认登录态后手动运行 scripts/extract_token.sh"
  fi
  fail "token 已过期（$(fmtdate "$EXP")），请运行 scripts/extract_token.sh 重新提取"
fi

api() { # $1=path（GET）；网络失败/5xx 重试 3 次，业务错误不重试
  local path="$1" attempt http_code body hdr result
  # 敏感鉴权头写入临时文件，避免凭证出现在 curl 进程 argv
  hdr=$(mktemp) || { log "无法创建临时 header 文件" >&2; return 1; }
  chmod 600 "$hdr"
  printf 'Authorization: Bearer %s\nX-User-Id: %s\nX-Domain: www.workbuddy.cn\n' "$TOKEN" "$WB_UID" > "$hdr"
  result=""
  for attempt in 1 2 3; do
    body=$(curl -s --noproxy '*' "$BASE$path" \
      -H @"$hdr" \
      -H "Accept: application/json" \
      --max-time 20 -w $'\n%{http_code}') || body=""
    http_code=$(echo "$body" | tail -n1)
    body=$(echo "$body" | sed '$d')
    if [ "${http_code:0:1}" = "2" ] && [ -n "$body" ]; then
      result="$body"; break
    fi
    if [ "${http_code:0:1}" = "4" ] && [ -n "$body" ]; then
      result="$body"; break
    fi
    log "请求 $path 失败（HTTP ${http_code:-无响应}），第 $attempt/3 次" >&2
    [ "$attempt" -lt 3 ] && sleep $((attempt * 10 - 5))
  done
  rm -f "$hdr"
  if [ -n "$result" ]; then echo "$result"; return 0; fi
  return 1
}

api_post() { # $1=path $2=json body（POST）；重试策略同 api()
  local path="$1" payload="$2" attempt http_code body hdr result
  hdr=$(mktemp) || { log "无法创建临时 header 文件" >&2; return 1; }
  chmod 600 "$hdr"
  printf 'Authorization: Bearer %s\nX-User-Id: %s\nX-Domain: www.workbuddy.cn\nContent-Type: application/json\n' "$TOKEN" "$WB_UID" > "$hdr"
  result=""
  for attempt in 1 2 3; do
    body=$(curl -s --noproxy '*' -X POST "$BASE$path" \
      -H @"$hdr" \
      -H "Accept: application/json" \
      --data "$payload" \
      --max-time 20 -w $'\n%{http_code}') || body=""
    http_code=$(echo "$body" | tail -n1)
    body=$(echo "$body" | sed '$d')
    if [ "${http_code:0:1}" = "2" ] && [ -n "$body" ]; then
      result="$body"; break
    fi
    if [ "${http_code:0:1}" = "4" ] && [ -n "$body" ]; then
      result="$body"; break
    fi
    log "请求 $path 失败（HTTP ${http_code:-无响应}），第 $attempt/3 次" >&2
    [ "$attempt" -lt 3 ] && sleep $((attempt * 10 - 5))
  done
  rm -f "$hdr"
  if [ -n "$result" ]; then echo "$result"; return 0; fi
  return 1
}

# 读取 redemption_status：输出每个梯队一行 "tier|status|credit|energy|cards|chances"
# token 失效（业务层提示）时输出 "ERR|<msg>"，供上层走续期链路
parse_streak() {
  "$PY" -c "
import sys, json
d = json.load(sys.stdin)
if d.get('code') != 0:
    print('ERR|%s' % d.get('msg', 'unknown')); sys.exit(0)
r = d['data'].get('redemption_status') or {}
tiers = {t['tier']: t for t in (r.get('tiers') or []) if isinstance(t, dict)}
for tier in ('7d', '14d', '28d'):
    st = r.get('tier_%s_status' % tier) or 'unknown'
    t = tiers.get(tier) or {}
    print('%s|%s|%s|%s|%s|%s' % (tier, st, t.get('credit', 0), t.get('energy', 0), t.get('cards', 0), t.get('chances', 0)))
"
}

handle_err() { # $1=错误消息；识别 token 失效走续期链路，其余直接失败
  local msg="$1"
  if echo "$msg" | grep -qiE "token|auth|登录|401"; then
    if [ "${WB_REFRESH_TRIED:-0}" != "1" ]; then
      log "服务端判定 token 失效（${msg}），尝试自动续期..."
      if [ -f "$REFRESH" ] && bash "$REFRESH" >>"$LOG" 2>&1; then
        exec env WB_REFRESH_TRIED=1 bash "$0" "$@"
      fi
      if [ -f "$EXTRACT" ] && bash "$EXTRACT" >>"$LOG" 2>&1; then
        exec env WB_REFRESH_TRIED=1 bash "$0" "$@"
      fi
      fail "token 失效且自动续期失败，请打开 WorkBuddy 确认登录态后手动运行 scripts/extract_token.sh"
    fi
    fail "token 已失效（${msg}），请运行 scripts/extract_token.sh 重新提取"
  fi
  fail "查询奖励状态失败：$msg"
}

STREAK=$(api "/activity/growth/streak") || fail "网络请求失败，已重试 3 次（streak）"
ROWS=$(echo "$STREAK" | parse_streak) || fail "streak 接口返回异常（非 JSON 响应）"
if echo "$ROWS" | head -n1 | grep -q '^ERR|'; then
  handle_err "$(echo "$ROWS" | head -n1 | cut -d'|' -f2-)"
fi

TODAY=$(date '+%Y%m%d')
REDEEMED_SUMMARY=""
PENDING_SUMMARY=""
REDEEM_FAILED=""

while IFS='|' read -r TIER ST CREDIT ENERGY CARDS CHANCES; do
  [ -n "$TIER" ] || continue
  [ "$ST" = "available" ] || continue
  REWARD_DESC="积分 ${CREDIT} / 能量 ${ENERGY} / 补签卡 ${CARDS} / 抽奖机会 ${CHANCES}"
  # client_token 按 日期+梯队 确定生成：同一天内重试复用同一 token，服务端可去重，防重复发放
  RESP=$(api_post "/activity/growth/redeem" "{\"tier\":\"$TIER\",\"client_token\":\"redeem-wbhelper-$TODAY-$TIER\"}") \
    || { REDEEM_FAILED="$REDEEM_FAILED $TIER(网络)"; continue; }
  CODE=$(echo "$RESP" | "$PY" -c "import sys,json; print(json.load(sys.stdin).get('code'))" 2>/dev/null || echo "parse_error")
  if [ "$CODE" = "0" ]; then
    GRANTED=$(echo "$RESP" | "$PY" -c "
import sys, json
d = json.load(sys.stdin).get('data') or {}
print('积分 %s / 能量 %s / 补签卡 %s / 抽奖机会 %s' % (
    d.get('credit_granted', 0), d.get('energy_granted', 0),
    d.get('cards_granted', 0), d.get('chances_granted', 0)))
" 2>/dev/null || echo "$REWARD_DESC")
    REDEEMED_SUMMARY="$REDEEMED_SUMMARY $TIER($GRANTED)"
    continue
  fi
  # 业务失败：可能是并发下已被兑换（其他端先点了），重新查状态确认
  MSG=$(echo "$RESP" | "$PY" -c "import sys,json; print(json.load(sys.stdin).get('msg',''))" 2>/dev/null || true)
  FRESH=$(api "/activity/growth/streak" | "$PY" -c "
import sys, json
d = json.load(sys.stdin)
r = (d.get('data') or {}).get('redemption_status') or {}
print(r.get('tier_${TIER}_status') or 'unknown')
" 2>/dev/null || echo "unknown")
  if [ "$FRESH" = "claimed" ]; then
    log "$TIER 兑换返回「${MSG}」，但复查状态已为 claimed（其他端已兑换），视为成功"
    REDEEMED_SUMMARY="$REDEEMED_SUMMARY $TIER(已由他端兑换)"
  else
    REDEEM_FAILED="$REDEEM_FAILED $TIER(${MSG:-code=$CODE})"
  fi
done <<< "$ROWS"

# 汇总未解锁/已兑换状态，便于日志一眼看全
while IFS='|' read -r TIER ST CREDIT ENERGY CARDS CHANCES; do
  [ -n "$TIER" ] || continue
  case "$ST" in
    locked)   PENDING_SUMMARY="$PENDING_SUMMARY $TIER(未解锁)" ;;
    claimed)  PENDING_SUMMARY="$PENDING_SUMMARY $TIER(已兑换)" ;;
    available) : ;; # 上面已处理
  esac
done <<< "$ROWS"

if [ -n "$REDEEM_FAILED" ]; then
  fail "兑换失败：$REDEEM_FAILED ｜ 已成功：${REDEEMED_SUMMARY:-无} ｜ 其余：${PENDING_SUMMARY:-无}"
fi
if [ -n "$REDEEMED_SUMMARY" ]; then
  log "兑换成功：$REDEEMED_SUMMARY ｜ 其余：${PENDING_SUMMARY:-无}"
  notify "活跃地图奖励已兑换：$REDEEMED_SUMMARY"
else
  # 无可兑换奖励是常态（未解锁/已兑换），静默记日志即可
  log "无可兑换奖励（${PENDING_SUMMARY:-全部未解锁}）"
fi
exit 0
