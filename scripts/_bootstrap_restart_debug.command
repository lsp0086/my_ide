#!/bin/bash
# 临时自举交付脚本（Agent 生成，可在交付确认后删除）。
# 在 my_ide 进程树之外由 Terminal.app 执行：quit 宿主 82899 不会杀本脚本
# （本脚本祖先是 Terminal/launchd，不是 my_ide）。完成遗留6最后一英里：
# 退出旧实例 -> 等进程消失 -> 清项目内 .my_ide 冷启动态 -> open 新签名包。
set -u

PROJ="/Users/mir002/liuyang/my_ide"
APP="/Applications/my_ide.app"
BUNDLE="com.example.myIde"
MATCH="[/]Applications/my_ide.app/Contents/MacOS/my_ide"

echo "=== [1/5] 优雅退出当前 my_ide（含 Agent 宿主 82899）==="
osascript -e "tell application id \"$BUNDLE\" to quit" 2>/dev/null || true

echo "=== [2/5] 等待主进程退出（最多约 25s）==="
gone=0
for i in $(seq 1 50); do
  if ! ps -axo comm= | grep -q "$MATCH"; then
    echo "主进程已退出（约 $((i/2))s）"
    gone=1
    break
  fi
  sleep 0.5
done
if [ "$gone" != "1" ]; then
  echo "仍在运行，pkill -f TERM 兜底（[/] 字符类自排除，不匹配本脚本/grep）..."
  pkill -f "$MATCH" 2>/dev/null || true
  sleep 2
fi

echo "=== [3/5] 残留主进程检查 ==="
if ps -axo pid=,comm= | grep "$MATCH"; then
  echo "警告：仍有主进程残留；若有未保存弹窗请在界面处理后重跑本脚本。"
else
  echo "无残留主进程。"
fi

echo "=== [4/5] 清项目内运行态 .my_ide（AGENTS.md 冷启动重测口径；不碰源码/my_ide_readme/~/.my_ide socket）==="
rm -rf "$PROJ/.my_ide" && echo "已删除 $PROJ/.my_ide"

echo "=== [5/5] 启动新安装实例（帧守卫 FrameSafeEditingControllerDelegate 修复包，固定签名）==="
open -a "$APP" --args "$PROJ" && echo "open 已发出。"
sleep 4
echo "--- 新进程 ---"
ps -axo pid=,lstart=,comm= | grep "$MATCH" || echo "（尚未枚举到，可能仍在启动；可在程序坞/应用程序手动打开）"

echo ""
echo "=== 交付重启完成。请在新实例目检：==="
echo "  1) 不一次弹两个窗口（单实例闸门；第二实例只激活旧窗后退出）"
echo "  2) 启动为空态"
echo "  3) 文件树展开/折叠记忆正常"
echo "  4) 设置页 窗口/网络/Markdown 三组文案 en 无中文残留"
echo "  5) 控制台不再现 setState()/markNeedsBuild during build"
echo "目检通过后可关闭本 Terminal 窗口，并在新对话告知 Agent 清空任务清单。"
