#!/usr/bin/env bash
# 缓存清理：日志/.DS_Store/profraw → build/ → .dart_tool/flutter_build →（可选）全量 .dart_tool / 全局缓存
# 默认保留 .dart_tool 其余内容（package_config 等），避免 IDE 引用飘红；
# 与 release_desktop.command 的收尾清理互补，日常缓存瘦身用本脚本。
# 用法：
#   ./scripts/clean_cache.command                # 默认：项目内缓存（build、*.log、flutter_build 等）
#   ./scripts/clean_cache.command --dart-tool    # 额外删除整个 .dart_tool，并自动 flutter pub get 恢复
#   ./scripts/clean_cache.command --global       # 额外清理全局缓存（pub-cache/gradle/DerivedData/CocoaPods）
#   ./scripts/clean_cache.command --dry-run      # 仅预览将删除的内容与体积，不实际删除
#   ./scripts/clean_cache.command -h             # 帮助
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

DART_TOOL=0
# C2：默认只清项目内缓存；全局缓存必须显式 --global（此前默认 1，
# 与用法说明相反，一次日常清理会删 ~/.pub-cache、Gradle、DerivedData）。
GLOBAL=0
DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    --dart-tool) DART_TOOL=1 ;;
    --global) GLOBAL=1 ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
    *) echo "未知参数: $arg（用 -h 查看用法）" >&2; exit 1 ;;
  esac
done

ITEMS=()
FREED_KB=0

# 记录一个待删路径（存在才计入，含体积）
collect() {
  local p="$1"
  if [[ -e "$p" || -L "$p" ]]; then
    ITEMS+=("$p")
    FREED_KB=$(( FREED_KB + $(du -sk "$p" 2>/dev/null | awk '{print $1}') ))
  fi
}

human_size() {
  local kb="$1"
  if   (( kb >= 1048576 )); then printf '%.1fGB' "$(echo "scale=1; $kb/1048576" | bc)"
  elif (( kb >= 1024 ));    then printf '%.1fMB' "$(echo "scale=1; $kb/1024" | bc)"
  else printf '%dKB' "$kb"
  fi
}

echo "==> 项目: $ROOT"
echo "==> 模式: $( ((DRY_RUN)) && echo -n '预览 ' )$( ((DART_TOOL)) && echo -n '含全量.dart_tool ' )$( ((GLOBAL)) && echo -n '含全局缓存' )"
echo

# ---- 1. 项目内垃圾文件：*.log / .DS_Store / *.profraw（跳过 .git）----
while IFS= read -r f; do collect "$f"; done < <(
  find . -name .git -type d -prune \
    -o -type f \( -name '*.log' -o -name '.DS_Store' -o -name '*.profraw' \) -print
)

# ---- 2. 项目内构建目录：build / .gradle（跳过 .git）----
while IFS= read -r d; do collect "$d"; done < <(
  find . -name .git -type d -prune \
    -o -type d \( -name 'build' -o -name '.gradle' \) -print
)

# ---- 3. .dart_tool：默认只删 flutter_build 等纯构建缓存，保留 package_config ----
while IFS= read -r d; do
  if (( DART_TOOL )); then
    collect "$d"
  else
    collect "$d/flutter_build"
    collect "$d/native_assets"
    collect "$d/hooks_runner"
  fi
done < <(find . -name .git -type d -prune -o -type d -name '.dart_tool' -print)
(( DART_TOOL )) && collect "$ROOT/.flutter-plugins-dependencies"

# ---- 4. 全局缓存（--global）----
if (( GLOBAL )); then
  collect "$HOME/.pub-cache"
  collect "$HOME/.gradle/caches"
  collect "$HOME/Library/Developer/Xcode/DerivedData"
  collect "$HOME/Library/Caches/CocoaPods"
fi

# ---- 汇总 ----
if [[ ${#ITEMS[@]} -eq 0 ]]; then
  echo "没有需要清理的内容。"
  exit 0
fi

if (( DRY_RUN )); then
  echo "==> 将删除以下内容（预览，未实际删除）:"
  for p in "${ITEMS[@]}"; do
    printf '  %8s  %s\n' "$(human_size "$(du -sk "$p" 2>/dev/null | awk '{print $1}')")" "${p/#$ROOT\//}"
  done
else
  echo "==> 清理 ${#ITEMS[@]} 项..."
  for p in "${ITEMS[@]}"; do
    rm -rf "$p"
    echo "  已删: ${p/#$ROOT\//}"
  done
fi

echo
echo "==> 释放空间约: $(human_size "$FREED_KB")"

# ---- 5. 删了全量 .dart_tool 后恢复依赖，避免引用飘红 ----
if (( DART_TOOL )) && (( ! DRY_RUN )); then
  if command -v flutter >/dev/null 2>&1; then
    echo "==> flutter pub get（恢复 package_config）"
    flutter pub get
  else
    echo "警告：找不到 flutter，请手动执行 flutter pub get" >&2
  fi
fi

if (( DRY_RUN )); then
  echo "预览完成（--dry-run）。去掉该参数执行实际删除。"
else
  echo "清理完成。"
fi
