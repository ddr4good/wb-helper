#!/bin/bash
# WorkBuddy 成长中心自动补签
# 原理：读取 streak 与 heatmap，选择本月内可补的漏签日期，有补签卡时自动使用。
# 用法: checkin_makeup.sh [verify]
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

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [自动补签] $*" | tee -a "$LOG"; }

notify() {
  [ "${WB_DISABLE_NOTIFY:-0}" = "1" ] && return 0
  if command -v osascript >/dev/null 2>&1; then
    osascript -e "display notification \"$1\" with title \"WorkBuddy 自动补签\"" 2>/dev/null || true
  elif command -v powershell.exe >/dev/null 2>&1; then
    powershell.exe -NoProfile -Command "[void][Windows.UI.Notifications.ToastNotificationManager,Windows.UI.Notifications,ContentType=WindowsRuntime];\$x=[Windows.UI.Notifications.ToastNotificationManager]::GetTemplateContent(1);\$x.GetElementsByTagName('text')[0].AppendChild(\$x.CreateTextNode('WorkBuddy 自动补签'))|Out-Null;\$x.GetElementsByTagName('text')[1].AppendChild(\$x.CreateTextNode('$1'))|Out-Null;[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('WorkBuddy').Show([Windows.UI.Notifications.ToastNotification]::new(\$x))" >/dev/null 2>&1 || true
  fi
}

fail() { log "ERROR: $1"; notify "补签失败：$1"; exit 1; }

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

STREAK=$(api GET "/streak") || fail "无法读取成长连登状态"
HEATMAP=$(api GET "/heatmap") || fail "无法读取活跃地图"
STATE=$("$PY" -c "
import sys, json, datetime
streak_body = json.loads(sys.argv[1])
heatmap_body = json.loads(sys.argv[2])
if streak_body.get('code') not in (0, 200, '0', '200'):
    raise SystemExit('streak API error: %s' % streak_body.get('msg', 'unknown'))
if heatmap_body.get('code') not in (0, 200, '0', '200'):
    raise SystemExit('heatmap API error: %s' % heatmap_body.get('msg', 'unknown'))
sd = streak_body.get('data') or {}
hd = heatmap_body.get('data') or {}
streak = sd.get('streak') or {}
today_raw = hd.get('today')
if isinstance(today_raw, dict):
    today_raw = today_raw.get('date')
try:
    today = datetime.date.fromisoformat(str(today_raw)[:10])
except Exception:
    today = datetime.date.today()
launch_raw = sd.get('launch_date')
try:
    launch = datetime.date.fromisoformat(str(launch_raw)[:10])
except Exception:
    launch = today.replace(day=1)
start = max(today.replace(day=1), launch)
made_up = set(streak.get('makeup_dates') or [])
cards_raw = sd.get('makeup_cards')
if isinstance(cards_raw, dict):
    cards = int(cards_raw.get('balance') or 0)
elif isinstance(cards_raw, (int, float, str)):
    cards = int(cards_raw or 0)
else:
    cards = int(sd.get('makeup_card_count') or 0)
candidates = []
for cell in hd.get('cells') or []:
    try:
        day = datetime.date.fromisoformat(str(cell.get('date'))[:10])
    except Exception:
        continue
    score = cell.get('score')
    if start <= day < today and score == 0 and day.isoformat() not in made_up:
        candidates.append(day.isoformat())
print(json.dumps({
    'cards': cards,
    'days': int(streak.get('days') or 0),
    'candidates': sorted(set(candidates), reverse=True)
}, ensure_ascii=False))
" "$STREAK" "$HEATMAP") || fail "补签状态解析失败"

CARDS=$(printf '%s' "$STATE" | "$PY" -c "import sys,json; print(json.load(sys.stdin)['cards'])")
DAYS=$(printf '%s' "$STATE" | "$PY" -c "import sys,json; print(json.load(sys.stdin)['days'])")
CANDIDATES=$(printf '%s' "$STATE" | "$PY" -c "import sys,json; print(' '.join(json.load(sys.stdin)['candidates']))")
if [ -z "$CANDIDATES" ]; then
  log "无漏签，无需补签（当前活跃连签 $DAYS 天）"
  exit 0
fi
if [ "$CARDS" -le 0 ]; then
  log "WARN: 发现可补日期（$CANDIDATES），但没有补签卡"
  notify "发现漏签，但补签卡不足"
  exit 0
fi

MAX_PER_RUN="${WB_MAKEUP_MAX_PER_RUN:-1}"
case "$MAX_PER_RUN" in ''|*[!0-9]*) MAX_PER_RUN=1 ;; esac
[ "$MAX_PER_RUN" -lt 1 ] && MAX_PER_RUN=1
[ "$MAX_PER_RUN" -gt 10 ] && MAX_PER_RUN=10
USE_COUNT=$CARDS
[ "$USE_COUNT" -gt "$MAX_PER_RUN" ] && USE_COUNT=$MAX_PER_RUN
for target in $CANDIDATES; do
  [ "$USE_COUNT" -le 0 ] && break
  RESP=$(api POST "/makeup-cards/use" "{\"target_date\":\"$target\"}") || fail "补签 $target 网络请求失败"
  PARSED=$(printf '%s' "$RESP" | "$PY" -c "
import sys, json
d = json.load(sys.stdin)
print('OK' if d.get('code') in (0, 200, '0', '200') else 'ERR|%s' % d.get('msg', 'unknown'))
" 2>/dev/null) || fail "补签 $target 响应解析失败"
  if [ "$PARSED" != "OK" ]; then
    fail "补签 $target 失败：${PARSED#ERR|}"
  fi
  log "补签成功：$target"
  USE_COUNT=$((USE_COUNT - 1))
done

FRESH=$(api GET "/streak") || fail "补签后无法刷新连登状态"
NEW_DAYS=$(printf '%s' "$FRESH" | "$PY" -c "
import sys, json
d = json.load(sys.stdin)
print(int(((d.get('data') or {}).get('streak') or {}).get('days') or 0))
" 2>/dev/null) || NEW_DAYS="$DAYS"
log "补签完成，当前活跃连签 $NEW_DAYS 天"
notify "补签完成，活跃连签 $NEW_DAYS 天"
exit 0
