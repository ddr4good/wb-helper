#!/bin/bash
# WorkBuddy 成长中心自动抽奖
# 原理：查询剩余抽奖次数，按上限自动抽完；实物奖提示填写收货地址。
# 用法: checkin_lottery.sh [verify]
set -u

MODE="${1:-claim}"
SELF="${BASH_SOURCE[0]:-$0}"
while [ -L "$SELF" ]; do SELF="$(readlink "$SELF")"; done
DIR="$(cd "$(dirname "$SELF")/.." && pwd)" || { echo "无法定位 skill 根目录" >&2; exit 1; }
CONFIG_DIR="${WB_CONFIG_DIR:-$DIR/config}"
TOKEN_FILE="$CONFIG_DIR/token"
UID_FILE="$CONFIG_DIR/user_id"
LOG_DIR="$DIR/logs"
LOG="$LOG_DIR/checkin.log"
BASE="https://www.workbuddy.cn"
mkdir -p "$LOG_DIR"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [自动抽奖] $*" | tee -a "$LOG"; }

notify() {
  [ "${WB_DISABLE_NOTIFY:-0}" = "1" ] && return 0
  if command -v osascript >/dev/null 2>&1; then
    osascript -e "display notification \"$1\" with title \"WorkBuddy 自动抽奖\"" 2>/dev/null || true
  elif command -v powershell.exe >/dev/null 2>&1; then
    powershell.exe -NoProfile -Command "[void][Windows.UI.Notifications.ToastNotificationManager,Windows.UI.Notifications,ContentType=WindowsRuntime];\$x=[Windows.UI.Notifications.ToastNotificationManager]::GetTemplateContent(1);\$x.GetElementsByTagName('text')[0].AppendChild(\$x.CreateTextNode('WorkBuddy 自动抽奖'))|Out-Null;\$x.GetElementsByTagName('text')[1].AppendChild(\$x.CreateTextNode('$1'))|Out-Null;[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('WorkBuddy').Show([Windows.UI.Notifications.ToastNotification]::new(\$x))" >/dev/null 2>&1 || true
  fi
}

fail() { log "ERROR: $1"; notify "抽奖失败：$1"; exit 1; }

PY="$(command -v python3 || command -v python || command -v py)"
[ -n "$PY" ] || fail "需要 python3/python/py，请先安装 Python 3"

if [ ! -s "$TOKEN_FILE" ]; then
  log "未找到凭证，跳过（由积分签到分支负责初始化）"
  exit 0
fi
TOKEN=$(cat "$TOKEN_FILE")
WB_UID=$(cat "$UID_FILE" 2>/dev/null || true)
[ -n "$WB_UID" ] || fail "缺少 config/user_id"

EXP=$("$PY" -c "
import sys, json, base64
try:
    tok = open(sys.argv[1]).read().strip()
    p = tok.split('.')[1]
    p += '=' * (-len(p) % 4)
    print(json.loads(base64.urlsafe_b64decode(p))['exp'])
except Exception:
    print(0)
" "$TOKEN_FILE" 2>/dev/null)
NOW=$(date +%s)
if [ "${EXP:-0}" -le $((NOW + 86400)) ]; then
  if [ "${WB_REFRESH_TRIED:-0}" != "1" ] && bash "$DIR/scripts/refresh_token.sh" >>"$LOG" 2>&1; then
    exec env WB_REFRESH_TRIED=1 bash "$0" "$@"
  fi
  fail "凭据已过期或续期失败，请重新获取凭证"
fi

HDR=$(mktemp) || fail "无法创建临时 header 文件"
chmod 600 "$HDR"
printf 'Authorization: Bearer %s\nX-User-Id: %s\nX-Domain: www.workbuddy.cn\n' "$TOKEN" "$WB_UID" > "$HDR"
trap 'rm -f "$HDR"' EXIT

request_raw() {
  local method="$1" path="$2" body="${3:-}" attempt http_code resp result
  result=""
  for attempt in 1 2 3; do
    if [ "$method" = "POST" ]; then
      resp=$(curl -s --noproxy '*' -X POST "$BASE$path" -H @"$HDR" \
        -H "Content-Type: application/json" -H "Accept: application/json" \
        -d "$body" --max-time 20 -w $'\n%{http_code}') || resp=""
    else
      resp=$(curl -s --noproxy '*' "$BASE$path" -H @"$HDR" \
        -H "Accept: application/json" --max-time 20 -w $'\n%{http_code}') || resp=""
    fi
    http_code=$(printf '%s\n' "$resp" | tail -n1)
    resp=$(printf '%s\n' "$resp" | sed '$d')
    if [ "${http_code:0:1}" = "2" ] && [ -n "$resp" ]; then
      result="$resp"; break
    fi
    if [ "${http_code:0:1}" = "4" ] && [ -n "$resp" ]; then
      result="$resp"; break
    fi
    [ "$attempt" -lt 3 ] && sleep $((attempt * 10 - 5))
  done
  [ -n "$result" ] || return 1
  printf '%s\n%s\n' "$http_code" "$result"
}

api() {
  local method="$1" path="$2" body="${3:-}" prefix out code payload
  for prefix in "/v2/activity/growth" "/activity/growth"; do
    out=$(request_raw "$method" "$prefix$path" "$body") || continue
    code=$(printf '%s\n' "$out" | head -n1)
    payload=$(printf '%s\n' "$out" | tail -n +2)
    if [ "$code" = "404" ]; then
      continue
    fi
    printf '%s\n' "$payload"
    return 0
  done
  return 1
}

CHANCES=""
if CHANCES_RESP=$(api GET "/lottery/chances"); then
  CHANCES=$(printf '%s' "$CHANCES_RESP" | "$PY" -c "
import sys, json
d = json.load(sys.stdin)
if d.get('code') not in (0, 200, '0', '200'):
    raise SystemExit(1)
data = d.get('data') or {}
print(int(data.get('balance', data.get('chances', data.get('remaining', 0))) or 0))
" 2>/dev/null) || CHANCES=""
fi
if [ -z "$CHANCES" ]; then
  SUMMARY=$(api GET "/lottery/summary") || fail "无法读取抽奖次数（chances 与 summary 接口均失败）"
  CHANCES=$(printf '%s' "$SUMMARY" | "$PY" -c "
import sys, json
d = json.load(sys.stdin)
if d.get('code') not in (0, 200, '0', '200'):
    raise SystemExit(1)
data = d.get('data') or {}
print(int(data.get('chances', data.get('balance', 0)) or 0))
" 2>/dev/null) || fail "抽奖次数响应解析失败"
fi
if [ "$CHANCES" -le 0 ]; then
  log "无抽奖次数"
  exit 0
fi

MAX_PER_RUN="${WB_LOTTERY_MAX_PER_RUN:-10}"
case "$MAX_PER_RUN" in ''|*[!0-9]*) MAX_PER_RUN=10 ;; esac
[ "$MAX_PER_RUN" -lt 1 ] && MAX_PER_RUN=1
[ "$MAX_PER_RUN" -gt 50 ] && MAX_PER_RUN=50
DRAW_COUNT=$CHANCES
[ "$DRAW_COUNT" -gt "$MAX_PER_RUN" ] && DRAW_COUNT=$MAX_PER_RUN
PRIZES=""
DRAW_INDEX=0
while [ "$DRAW_INDEX" -lt "$DRAW_COUNT" ]; do
  DRAW_INDEX=$((DRAW_INDEX + 1))
  CLIENT_TOKEN=$("$PY" -c 'import uuid; print("draw-wbhelper-" + uuid.uuid4())' 2>/dev/null) || CLIENT_TOKEN="draw-wbhelper-$(date +%s)-$$-$DRAW_INDEX"
  RESP=$(api POST "/lottery/draw" "{\"client_token\":\"$CLIENT_TOKEN\"}") || fail "第 $DRAW_INDEX 次抽奖网络请求失败"
  PARSED=$(printf '%s' "$RESP" | "$PY" -c "
import sys, json
d = json.load(sys.stdin)
if d.get('code') not in (0, 200, '0', '200'):
    print('ERR|%s' % d.get('msg', 'unknown'))
else:
    data = d.get('data') or {}
    prize = str(data.get('prize_name', data.get('name', '未知奖励')))
    if data.get('prize_type') == 'physical':
        prize += '（实物奖，请在成长中心填写收货地址）'
    print('OK|%s' % prize)
" 2>/dev/null) || fail "第 $DRAW_INDEX 次抽奖响应解析失败"
  if [ "${PARSED%%|*}" != "OK" ]; then
    fail "第 $DRAW_INDEX 次抽奖失败：${PARSED#ERR|}"
  fi
  PRIZE="${PARSED#OK|}"
  PRIZES="${PRIZES}${PRIZES:+、}$PRIZE"
  log "抽奖成功：$PRIZE"
  [ "$DRAW_INDEX" -lt "$DRAW_COUNT" ] && sleep 1
done

log "抽奖完成，共 $DRAW_COUNT 次：$PRIZES"
notify "抽奖完成：$PRIZES"
exit 0
