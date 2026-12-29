#!/bin/bash
# rel51 退出收割真机验收——外部独立终端监督脚本
#
# 为什么必须在 my_ide 之外的系统终端（Terminal.app / iTerm）运行：
#   rel51 要 ⌘Q 退出的 my_ide，正是承载 Agent 会话与其命令 shell 的宿主
#   （Agent run_command 的祖先进程就是 my_ide 主进程）。若本脚本由 my_ide
#   内置终端或 Agent 命令启动，它是 my_ide 的子进程，⌘Q 退出时会被
#   child_process_registry 的退出收割一起杀掉，无法在 app 死后 ps、也无法重开。
#   脚本会沿祖先链自检：发现自己在 my_ide 进程树内（内置终端/Agent shell）会
#   直接拒绝并提示改到系统 Terminal/iTerm；只有父进程是 Terminal/launchd 的
#   外部独立终端才继续（REL51_DETECT_ONLY 自检档豁免此守卫，供 Agent 在 app 内
#   验证检测/收集/落盘逻辑）。
#
# 为什么不用 pgrep -f 检测主进程：
#   在本机（macOS bash 3.2 + hardened runtime 签名的 my_ide 主进程）实测
#   `pgrep -x my_ide` 与 `pgrep -f MacOS/my_ide` 都匹配不到明明存活的主进程
#   （ps 能看到完整 args，pgrep -P <ppid> 也能列子进程，唯独按名/按参数匹配
#   主进程返回空）。因此全部进程发现统一走 `ps -axo ... + awk + grep 字符类`，
#   这条路径在 app 内派生 shell 与外部 Terminal 都稳定一致；grep 模式用
#   [x] 字符类（如 '[M]acOS/my_ide'）让 grep 自身进程不被匹配。
#
# 时序（关键）：先在 app 里把样本都造好 → 回终端回车 → 脚本拍退出前 PID 快照
#   （此时 chrome/MCP/sleep300/长命令/caffeinate/LSP 全在，按具体 PID 记录，
#   退出后逐个 kill -0 核对，精准不误伤 Doubao 等其他 app 的 node/mcp）→ 再 ⌘Q。
#   若启动就拍快照，用户后造的样本不在快照里，而 MCP node / agent 长命令没有
#   唯一命令行模式可兜底，会漏验收。setsid 脱离 PPID 树的少数残留另由模式兜底。
#
# 用法（在系统 Terminal/iTerm，不是 my_ide 内置终端面板）：
#   bash /Users/mir002/liuyang/my_ide/scripts/rel51_external_verify.sh
#
# 自检（不 read 等待、不退出 app、不杀进程、不重开，只验证检测/收集/落盘）：
#   REL51_DETECT_ONLY=1 bash /Users/mir002/liuyang/my_ide/scripts/rel51_external_verify.sh

set -u

# 强制 UTF-8：调用方终端可能 LANG/LC_ALL 未设（C/POSIX），bash 3.2 会把
# "$VAR" 后紧跟的中文多字节字符并入变量名导致 unbound variable；所有插值再用
# ${VAR} 花括号定界，双保险。macOS 自带 en_US.UTF-8。
export LC_ALL="${LC_ALL:-en_US.UTF-8}"
export LANG="${LANG:-en_US.UTF-8}"

PROJ="/Users/mir002/liuyang/my_ide"
APP="/Applications/my_ide.app"
OUT="/tmp/rel51_verify.txt"
BEFORE_PIDS_FILE="/tmp/rel51_before_pids.txt"

# 匹配 my_ide app 主进程可执行路径；监督脚本自身 argv 是 bash <脚本路径>，
# 脚本路径含 my_ide/scripts 但不含 MacOS/my_ide，故不会自匹配；[M] 字符类
# 让这条 grep 进程自身的命令行（含字面 [M]acOS...）不被正则匹配。
MAIN_GREP='[M]acOS/my_ide'

: > "${OUT}"
: > "${BEFORE_PIDS_FILE}"

log(){ echo "[$(date '+%F %T')] $*" | tee -a "${OUT}"; }

# 列出某 PPID 的直接子进程 PID（纯 ps+awk，不依赖 pgrep）。
children_of(){
  local parent="$1"
  ps -axo pid=,ppid= 2>/dev/null | awk -v pp="${parent}" '$2==pp {print $1}'
}

# 递归收集某进程的所有后代 PID 到 BEFORE_PIDS_FILE。
collect_descendants(){
  local parent="$1"
  local child
  for child in $(children_of "${parent}"); do
    echo "${child}" >> "${BEFORE_PIDS_FILE}"
    collect_descendants "${child}"
  done
}

# 找 my_ide app 主进程 PID（可能多个：多实例/多窗口进程）。
find_main_pids(){
  ps -axo pid=,args= 2>/dev/null | grep "${MAIN_GREP}" | awk '{print $1}'
}

# 按命令行正则找 PID；调用方需在模式里用 [x] 字符类防 grep 自匹配，
# 例如 find_pids_by_grep '[m]yide-cdp'。
find_pids_by_grep(){
  local pat="$1"
  ps -axo pid=,args= 2>/dev/null | grep -E "${pat}" | awk '{print $1}'
}

# 本脚本是否运行在 my_ide 进程树内（my_ide 内置终端 / Agent 命令 shell）。
# 沿父进程向上找 app 主进程：找到=在树内（return 0）；到 launchd/根都没遇到=
# 在系统 Terminal/iTerm 或 launchd 独立树（return 1）。真实交互验收只允许后者：
# 前者 ⌘Q 时会被 child_process_registry 退出收割连同监督脚本一起杀掉，无法外部观察。
in_my_ide_tree(){
  local pid="${$}"
  local i=0
  while [ -n "${pid}" ] && [ "${pid}" != "0" ] && [ "${pid}" != "1" ] && [ "${i}" -lt 12 ]; do
    local ppid args
    ppid="$(ps -o ppid= -p "${pid}" 2>/dev/null | tr -d ' ')"
    args="$(ps -o args= -p "${pid}" 2>/dev/null)"
    if printf '%s' "${args}" | grep -qE "${MAIN_GREP}"; then
      return 0
    fi
    [ -z "${ppid}" ] && break
    pid="${ppid}"
    i=$((i+1))
  done
  return 1
}

# 拍退出前快照：主进程 + 递归后代 PID/命令行。真实外部运行时在用户造好
# chrome/MCP/sleep300/长命令样本并回车后才调用，保证这些后造样本也进 PID 快照。
take_snapshot(){
  : > "${BEFORE_PIDS_FILE}"
  for mp in ${MAIN_PIDS}; do
    echo "${mp}" >> "${BEFORE_PIDS_FILE}"
    collect_descendants "${mp}"
  done
  sort -u "${BEFORE_PIDS_FILE}" > "${BEFORE_PIDS_FILE}.tmp" && mv "${BEFORE_PIDS_FILE}.tmp" "${BEFORE_PIDS_FILE}"
  PID_COUNT="$(wc -l < "${BEFORE_PIDS_FILE}" | tr -d ' ')"
  log "---- 退出前进程快照（主进程 + 后代，共 ${PID_COUNT} 个 PID）----"
  while read -r p; do
    [ -z "${p}" ] && continue
    ps -o pid=,ppid=,command= -p "${p}" 2>/dev/null
  done < "${BEFORE_PIDS_FILE}" | tee -a "${OUT}"
  log "------------------------------------------------"
}

MAIN_PIDS="$(find_main_pids | tr '\n' ' ' | sed 's/  */ /g;s/^ //;s/ $//')"
if [ -z "${MAIN_PIDS}" ]; then
  log "未检测到正在运行的 my_ide 主进程（ps+grep ${MAIN_GREP} 为空）。"
  log "若 app 已退出，可直接重开：open -a ${APP} --args ${PROJ} ；重开后回会话让 Agent 读 ${OUT} 。"
  log "RESULT=ABORT_NO_RUNNING_APP"
  exit 1
fi

log "rel51 外部监督启动：监督脚本 PID=${$}，父进程 PID=$(ps -o ppid= -p ${$} | tr -d ' ')"
log "  父进程若为 1 或 Terminal/iTerm（而非 my_ide）即正确：本脚本不在 my_ide 进程树内，不会被退出收割。"
log "  结果文件：${OUT}"
log "检测到 my_ide 主进程 PID：${MAIN_PIDS}（当前已有 caffeinate 与 dart LSP 等子进程）。"

# 自检档：检测主进程 + 递归收集当前后代 + 落盘即退出，不 read 等待、不退出 app、不重开。
# 自检本就由 Agent 在 app 内发起，故豁免“必须在外部终端”的进程树守卫。
if [ "${REL51_DETECT_ONLY:-0}" = "1" ]; then
  take_snapshot
  log "DETECT_ONLY=1：主进程检测/后代递归收集/结果落盘自检完成，不等待退出、不重开。MAIN_PIDS=${MAIN_PIDS} DESCENDANT_PID_COUNT=${PID_COUNT}"
  log "RESULT=DETECT_OK"
  exit 0
fi

# 真实交互验收（非自检）：必须在 my_ide 进程树之外的系统 Terminal/iTerm 运行。
# 在 my_ide 内置终端 / Agent shell 里跑，⌘Q 退出时监督脚本是 app 后代会被一起收割，
# 无法在 app 死后查残留/自动重开——直接拒绝并给出正确入口，避免白跑与无结果。
if in_my_ide_tree; then
  log "已拒绝：本脚本运行在 my_ide 进程树内（祖先含 app 主进程 ${MAIN_PIDS}），应是用 my_ide 内置终端或 Agent 命令 shell 启动。"
  log "在这里 ⌘Q 退出 my_ide 时，退出收割会把监督脚本作为 app 子进程一起结束，无法完成退出后残留检查与自动重开。"
  log "请改到【系统 Terminal.app 或 iTerm】（不要用 my_ide 内置终端面板）运行同一条命令："
  log "  bash ${PROJ}/scripts/rel51_external_verify.sh"
  log "系统 Terminal 的父进程是 Terminal/launchd（不含 my_ide），⌘Q 后监督继续，才会写 ${OUT} 并自动重开 app。"
  log "RESULT=ABORT_IN_APP_TREE"
  exit 4
fi

# 真实外部运行：第一步先造样本，回车后才拍快照（保证后造的 chrome/MCP/sleep/长命令进快照）。
log "【第一步·造样本】请先回到 my_ide 把要验收的后台都拉起来：开一个浏览器页（起 headless chrome）、连一个 MCP server、在内置终端跑 sleep 300、让 Agent 跑一条长命令。"
log "样本都起来后，回到本终端按【回车】拍退出前快照（记下这些进程的具体 PID，退出后按 PID 核对，精准不误伤 Doubao 等其他 app 的 node/mcp）。"
if ! read -r _confirm; then
  log "RESULT=ABORT_NO_TTY：真实验收必须在系统 Terminal/iTerm 交互运行（需要回车确认）；非交互自检用 REL51_DETECT_ONLY=1。"
  exit 3
fi

# 回车后重新确认主进程仍在（用户可能已退出），刷新 MAIN_PIDS 再拍快照。
MAIN_PIDS="$(find_main_pids | tr '\n' ' ' | sed 's/  */ /g;s/^ //;s/ $//')"
if [ -z "${MAIN_PIDS}" ]; then
  log "回车时已检测不到 my_ide 主进程（可能已退出）。请在 app 运行时启动本脚本、造好样本回车后再 ⌘Q；本次未拍快照。"
  log "RESULT=ABORT_APP_GONE_BEFORE_SNAPSHOT"
  exit 1
fi
take_snapshot

# 第二步：⌘Q 退出，脚本在 app 外等待并查残留、重开。
log "【第二步·退出】快照已记录上面 ${PID_COUNT} 个 PID。现在回到 my_ide 用 ⌘Q（或关窗）完全退出；监督脚本自动等待、查残留并重开，无需再操作本终端（最多等 300s）。"

waited=0
while [ "${waited}" -lt 300 ]; do
  if [ -z "$(find_main_pids)" ]; then
    log "检测到 my_ide 主进程已全部退出（等待约 ${waited}s）。"
    break
  fi
  sleep 1
  waited=$((waited+1))
done

if [ -n "$(find_main_pids)" ]; then
  log "超时：300s 内 my_ide 仍未退出，监督结束，未执行重开。请确认是 ⌘Q 完全退出（不是只关窗口仍留进程）后重跑本脚本。"
  log "RESULT=TIMEOUT_STILL_RUNNING"
  exit 2
fi

# 等收割完成（SIGTERM→宽限→SIGKILL 升级 + 进程 reparent 到 launchd）
sleep 6

log "================ 退出后残留检查 ================"
residual=0

log "-- ① 退出前快照里的后代 PID 逐个 kill -0 核对（仍存活=疑似收割残留；主进程自身已消失不计；若命令行与快照不符则是 PID 复用，不算残留）--"
alive_children=0
while read -r p; do
  [ -z "${p}" ] && continue
  is_main=0
  for mp in ${MAIN_PIDS}; do
    [ "${p}" = "${mp}" ] && is_main=1
  done
  if [ "${is_main}" -eq 0 ] && kill -0 "${p}" 2>/dev/null; then
    cmd="$(ps -o command= -p "${p}" 2>/dev/null)"
    log "  [残留?] 后代 PID ${p} 退出后仍存活，当前命令行：${cmd}（请与上方快照比对：一致=残留，完全不同=PID 复用）"
    residual=$((residual+1))
    alive_children=$((alive_children+1))
  fi
done < "${BEFORE_PIDS_FILE}"
[ "${alive_children}" -eq 0 ] && log "  退出前所有 app 后代 PID 均已消失（含 caffeinate/LSP/终端命令等）。"

log "-- ② myide-cdp chrome 残留进程数（期望 0；my_ide 专用 profile，不碰其他浏览器）--"
cdp_pids="$(find_pids_by_grep '[m]yide-cdp' | tr '\n' ' ' | sed 's/  */ /g;s/^ //;s/ $//')"
cdp_count="$(echo "${cdp_pids}" | tr ' ' '\n' | grep -c . | tr -d ' ')"
log "  myide-cdp 进程数=${cdp_count}"
if [ "${cdp_count}" -ne 0 ]; then
  ps -axo pid=,args= | grep '[m]yide-cdp' | tee -a "${OUT}"
  residual=$((residual+cdp_count))
fi

log "-- ③ sleep 300 残留（期望无；若你没在 my_ide 终端起过则本来就没有，不算失败）--"
sl_pids="$(find_pids_by_grep '[s]leep 300' | tr '\n' ' ' | sed 's/  */ /g;s/^ //;s/ $//')"
if [ -n "${sl_pids}" ]; then
  log "  [残留 sleep] PID ${sl_pids}"
  residual=$((residual+1))
else
  log "  无 sleep 300。"
fi

log "-- ④ my_ide dart LSP language-server 残留（期望无；按 flutter_3.38.6 路径精准过滤，不碰 Doubao 的 node/mcp）--"
lsp_pids="$(ps -axo pid=,args= 2>/dev/null | grep '[l]anguage-server' | grep 'flutter_3[.]38[.]6' | awk '{print $1}' | tr '\n' ' ' | sed 's/  */ /g;s/^ //;s/ $//')"
if [ -n "${lsp_pids}" ]; then
  log "  [残留 LSP] PID ${lsp_pids}"
  residual=$((residual+1))
else
  log "  无 my_ide LSP language-server。"
fi

log "-- ⑤ 全部 my_ide 主进程（期望无，随后自动重开）--"
main_after="$(find_main_pids | tr '\n' ' ' | sed 's/  */ /g;s/^ //;s/ $//')"
if [ -n "${main_after}" ]; then
  log "  仍有 my_ide 主进程：${main_after}"
else
  log "  无 my_ide 主进程。"
fi

log "==============================================="
if [ "${residual}" -eq 0 ]; then
  log "退出收割检查：PASS（退出前后代均已收割，无 chrome/sleep/LSP 残留）。"
else
  log "退出收割检查：发现 ${residual} 处退出后仍存活的快照 PID 或模式命中，见上方 [残留?]/[残留] 行；需结合命令行与快照比对是否 PID 复用，最终由重开会话后的 Agent 读 ${OUT} 复核。"
fi

log "================ 重开 app 验证 ================"
log "open -a ${APP} --args ${PROJ}"
open -a "${APP}" --args "${PROJ}"
sleep 10
NEW="$(find_main_pids | tr '\n' ' ' | sed 's/  */ /g;s/^ //;s/ $//')"
if [ -n "${NEW}" ]; then
  log "重开成功，新 my_ide 主进程 PID：${NEW}（收割未误杀自身、可正常重启起新进程）。"
  if [ "${residual}" -eq 0 ]; then
    log "RESULT=PASS 收割无残留且正常重开。请在重开后的 app 里回到本会话，让 Agent 读 ${OUT} ，并在最新二进制上继续 rel50 对话流选区/复制真机验收。"
  else
    log "RESULT=CHECK_RESIDUAL 重开正常，但退出后有 ${residual} 处待复核残留，详见 ${OUT} 。"
  fi
else
  log "RESULT=FAIL_REOPEN 重开后 10s 未检测到 my_ide 进程，请手动 open -a ${APP} 确认。"
fi
log "监督结束。"
