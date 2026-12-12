#!/bin/bash
# 沙盒端定时任务的一键入口：完整性自检 → 凭证拉取 → 执行签到
# 用法: sandbox_run.sh [verify]   参数原样透传给 checkin.sh（verify 为晚间核验模式）
# 自包含、无状态（手册 §6.10.1）：每次运行假设是全新沙箱，不依赖任何上次残留；
# 本体损坏自检靠 check_integrity.sh（缺失时不自行重装，那是 Agent 的职责）；
# 凭证跨实例持久靠资料库（fetch_creds_from_library.sh 按需拉取）
set -u

# 解析脚本自身真实路径（兼容软链接、任意 cwd 调用）
SELF="${BASH_SOURCE[0]:-$0}"
while [ -L "$SELF" ]; do SELF="$(readlink "$SELF")"; done
DIR="$(cd "$(dirname "$SELF")/.." && pwd)" || { echo "无法定位 skill 根目录" >&2; exit 1; }
CONFIG_DIR="${WB_CONFIG_DIR:-$DIR/config}"
LOG_FILE="$DIR/logs/sandbox_run.log"
mkdir -p "$DIR/logs"

# 带时间戳的日志：终端可见 + 落 sandbox_run.log
log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG_FILE"; }

# 运行子命令并同时写入日志；返回子命令自身的退出码（tee 不掩盖真实状态）
runlog() {
  local rc=0
  "$@" 2>&1 | tee -a "$LOG_FILE"
  rc=${PIPESTATUS[0]}
  return "$rc"
}

# 凭证回写资料库（签到跑完后调用，统一发起并收尾）
# 软失败模式（WB_PUSHBACK_SOFTFAIL=1）下 push 脚本退出码恒为 0、无法靠退出码分辨成败，
# 成败以 .rt_snapshot 是否已与 refresh_token 对齐为准——push 脚本只在"上传 + node-info 复查通过"后
# 才会更新快照，因此快照对齐 ⇔ 回写成功（fetch_creds_from_library.sh 导入时写入同一快照，约定一致）
pushback() {
  runlog env WB_PUSHBACK_SOFTFAIL=1 bash "$DIR/scripts/push_creds_to_library.sh"
  if [ -s "$CONFIG_DIR/.rt_snapshot" ] && [ "$(cat "$CONFIG_DIR/refresh_token")" = "$(cat "$CONFIG_DIR/.rt_snapshot")" ]; then
    log "凭证已回写资料库，.rt_snapshot 已与当前 refresh_token 对齐"
  else
    log "WARN: 凭证回写未完成——资料库中的凭证不会更新，长效凭证（refresh token）到期后需人工在本机重新生成上传；下次运行将自动重试"
  fi
}

log "==== sandbox_run 开始（参数: $*） ===="

# 1. 完整性自检：不通过即报错退出；不自行重装（重装是 Agent 的职责）
if ! runlog bash "$DIR/scripts/check_integrity.sh"; then
  log "ERROR: skill 本体缺失或损坏（check_integrity.sh 未通过），需重新安装；缺损清单见上方输出"
  echo "==> skill 本体缺失或损坏，需重新安装（本脚本不会自动重装）" >&2
  exit 1
fi

# 2. 凭证就绪：config/token 已存在直接跑（续期由各签到脚本内部自动处理）；
#    缺失则从资料库拉取，拉不到则报错退出并提示检查资料库
if [ -f "$CONFIG_DIR/token" ]; then
  log "config/token 存在，直接运行签到（凭证续期由各签到脚本内部自动处理）"
else
  log "config/token 不存在，从资料库拉取凭证..."
  if ! runlog bash "$DIR/scripts/fetch_creds_from_library.sh"; then
    log "ERROR: 从资料库拉取凭证失败，请检查资料库"
    echo "==> 凭证拉取失败：请检查资料库（我的资料）中是否存在 sandbox-creds-WB1.txt" >&2
    exit 1
  fi
  log "凭证拉取并导入成功"
fi

# 3. 执行签到，透传退出码
log "执行签到: checkin.sh $*"
runlog bash "$DIR/scripts/checkin.sh" "$@"
RC=$?

# 4. 凭证回写资料库（签到跑完后）：若本次运行期间发生过凭证刷新（refresh_token 与导入时的快照
#    .rt_snapshot 不一致，或快照缺失——说明凭证可能刚从资料库拉取/刚被续期），就把新凭证覆盖回传
#    资料库，让长效凭证 60 天窗口滚动续期（资料库是跨实例唯一可靠持久化，手册 §6.8）。
#    回写失败只记 WARN、绝不影响本脚本退出码：签到已成功，回写失败下次运行会自动重试。
if [ "${WB_NO_LIBRARY_PUSHBACK:-}" = "1" ]; then
  log "WB_NO_LIBRARY_PUSHBACK=1：已关闭凭证回写资料库，跳过"
elif [ ! -s "$CONFIG_DIR/refresh_token" ]; then
  log "config/refresh_token 缺失，跳过凭证回写"
elif [ ! -s "$CONFIG_DIR/.rt_snapshot" ]; then
  log ".rt_snapshot 缺失（首次启用回写或快照被清），触发凭证回写..."
  pushback
elif [ "$(cat "$CONFIG_DIR/refresh_token")" != "$(cat "$CONFIG_DIR/.rt_snapshot")" ]; then
  log "检测到本次运行期间凭证已刷新（refresh_token 与快照不一致），触发凭证回写..."
  pushback
else
  log "凭证未变化，无需回写资料库"
fi

log "==== sandbox_run 结束（checkin.sh 退出码: ${RC}） ===="
exit "$RC"