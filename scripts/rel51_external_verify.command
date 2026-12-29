#!/bin/bash
# rel51 外部验收双击/`open` 启动器（macOS）。
#
# 为什么有这个 .command：直接用 osascript `tell Terminal to do script` 会触发
# “my_ide 想要控制 Terminal”的自动化授权（AppleEvents TCC），未授权时会阻塞超时。
# .command 经 LaunchServices 以“双击文档”方式让 Terminal 自己执行，不发
# AppleEvents 控制命令；Terminal 由 launchd 托管（ppid=1），监督脚本不在
# my_ide 进程树内，rel51_external_verify.sh 的祖先链守卫会合法放行（在 my_ide
# 内置终端/Agent shell 里直接跑 .sh 仍会被判 ABORT_IN_APP_TREE 拒绝）。
#
# 用法：在 Finder 双击本文件，或由 Agent `open scripts/rel51_external_verify.command`。
# 后续按 Terminal 窗口里的提示：回 my_ide 造样本 → 回终端回车拍快照 → ⌘Q 退出。

cd /Users/mir002/liuyang/my_ide || exit 1
exec /bin/bash /Users/mir002/liuyang/my_ide/scripts/rel51_external_verify.sh
