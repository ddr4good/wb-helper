#!/bin/bash
# WorkBuddy 每日签到入口：依次执行六个签到分支
#   分支1 checkin_credits.sh  — Buddy加油站每日签到（领积分）
#   分支2 checkin_growth.sh   — 成长计划每日打卡（profile/growth-center）
#   分支3 checkin_travel.sh   — 猫猫旅行（派出/领取积分礼物，每天 1 次）
#   分支4 checkin_makeup.sh    — 自动补签（按活跃日历使用补签卡）
#   分支5 checkin_rewards.sh   — 活跃地图连续天数奖励兑换（7d/14d/28d）
#   分支6 checkin_lottery.sh   — 自动抽奖（消耗剩余抽奖次数）
# 用法: checkin.sh          正常执行六个分支（定时任务用）
#       checkin.sh verify   晚间核验模式
# 任一分支失败不影响其他分支；任一分支失败即整体返回非 0，并推送失败汇总。
set -u

MODE="${1:-claim}"
SELF="${BASH_SOURCE[0]:-$0}"
while [ -L "$SELF" ]; do SELF="$(readlink "$SELF")"; done
DIR="$(cd "$(dirname "$SELF")" && pwd)" || { echo "无法定位 skill 目录" >&2; exit 1; }

notify() {
  [ "${WB_DISABLE_NOTIFY:-0}" = "1" ] && return 0
  if command -v osascript >/dev/null 2>&1; then
    osascript -e "display notification \"$1\" with title \"WorkBuddy 签到汇总\"" 2>/dev/null || true
  elif command -v powershell.exe >/dev/null 2>&1; then
    powershell.exe -NoProfile -Command "[void][Windows.UI.Notifications.ToastNotificationManager,Windows.UI.Notifications,ContentType=WindowsRuntime];\$x=[Windows.UI.Notifications.ToastNotificationManager]::GetTemplateContent(1);\$x.GetElementsByTagName('text')[0].AppendChild(\$x.CreateTextNode('WorkBuddy 签到汇总'))|Out-Null;\$x.GetElementsByTagName('text')[1].AppendChild(\$x.CreateTextNode('$1'))|Out-Null;[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('WorkBuddy').Show([Windows.UI.Notifications.ToastNotification]::new(\$x))" >/dev/null 2>&1 || true
  fi
}

branch_name() {
  case "$1" in
    checkin_credits.sh) echo "积分签到" ;;
    checkin_growth.sh) echo "成长打卡" ;;
    checkin_travel.sh) echo "猫猫旅行" ;;
    checkin_makeup.sh) echo "自动补签" ;;
    checkin_rewards.sh) echo "活跃地图奖励" ;;
    checkin_lottery.sh) echo "自动抽奖" ;;
    *) echo "$1" ;;
  esac
}

FAIL=0
FAILED_LIST=""
FAILED_NAMES=""
TOTAL=0
for branch in checkin_credits.sh checkin_growth.sh checkin_travel.sh checkin_makeup.sh checkin_rewards.sh checkin_lottery.sh; do
  TOTAL=$((TOTAL + 1))
  if ! bash "$DIR/$branch" "$MODE"; then
    FAIL=$((FAIL + 1))
    FAILED_LIST="$FAILED_LIST $branch"
    FAILED_NAMES="$FAILED_NAMES $(branch_name "$branch")"
  fi
done

if [ "$FAIL" -gt 0 ]; then
  MESSAGE="签到未完全成功：$FAIL/$TOTAL 个分支失败（${FAILED_NAMES# }）——详见 logs/checkin.log"
  echo "==> $MESSAGE" >&2
  notify "$MESSAGE"
  exit 1
fi
exit 0
