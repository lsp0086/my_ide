#!/usr/bin/env bash
# 一键构建 macOS 并安装到 /Applications：build 产物 .app 复制覆盖到应用程序目录，
# 便于直接从启动台 / Applications 启动，免手动拖放。
#
# （native assets objective_c 补齐、剥离语言包、架构/签名/可执行文件校验），
# 区别仅在于：不打 zip、不生成 dist/BUILD_INFO，产物直接装到 /Applications。
#
# 构建配置固定 release（不提供 debug 切换）；安装完成后不自动启动应用。
#
# 用法：
#   ./scripts/install_macos.command              # analyze + build release → 复制到 /Applications
#   ./scripts/install_macos.command --no-analyze  # 跳过 analyze 直接 build
#   ./scripts/install_macos.command --no-clean   # 跳过开头/结尾的全量清理（保留 build 与 .dart_tool）
#   ./scripts/install_macos.command -h           # 帮助
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
# 稳定签名身份：固定证书 → designated requirement 不随构建变化，TCC 授权可持续。
source "$ROOT/scripts/macos_sign_identity.sh"

DO_ANALYZE=1
NO_CLEAN=0
for arg in "$@"; do
  case "$arg" in
    --no-analyze) DO_ANALYZE=0 ;;
    --no-clean) NO_CLEAN=1 ;;
    -h|--help)
      sed -n '2,16p' "$0"
      exit 0
      ;;
    *) echo "未知参数: ${arg}（用 -h 查看用法）" >&2; exit 1 ;;
  esac
done

# PATH 兜底：本机 flutter SDK 与 Homebrew ruby（脚本可双击直接跑，不依赖外部 shell 环境）。
export PATH="/opt/homebrew/opt/ruby/bin:/Users/mir002/liuyang/flutter_3.38.6/bin:$PATH"
if ! command -v flutter >/dev/null 2>&1; then
  echo "错误：找不到 flutter，请先配置 PATH" >&2
  exit 1
fi

APP_NAME="$(grep -E '^name:' pubspec.yaml | head -1 | awk '{print $2}')"
[[ -n "$APP_NAME" ]] || { echo "错误：pubspec.yaml 缺少 name" >&2; exit 1; }
ARCH="$(uname -m)"
# 构建固定 release，产物目录固定 Release。
PRODUCT_SUBDIR="Release"
DEST="/Applications/${APP_NAME}.app"

echo "==> 应用: $APP_NAME  配置: release  架构: $ARCH"

clean_workspace() {
  # 安装打包使用更彻底的全量清理：删旧 build、flutter clean、清 .dart_tool。
  # release_desktop 默认只清 build 与 flutter_build；本脚本面向 /Applications 覆盖安装，
  # 开头（构建前）与结尾（安装后）各执行一次全量清理；--no-clean 跳过。
  rm -rf build
  flutter clean
  rm -rf .dart_tool
}

strip_language_bundles() {
  # Zed 式：安装包不预置语言服务，首次打开再询问下载。
  local root="$1"
  rm -rf "$root/language_archives" "$root/languages" \
         "$root/Contents/Resources/language_archives" \
         "$root/Contents/Resources/languages" \
         "$root/data/language_archives" \
         "$root/data/languages" 2>/dev/null || true
}

bundle_macos_native_assets() {
  # Flutter 3.38.6 + path_provider_foundation 2.6：AOT 已通过 native assets
  # hook 生成 objective_c 动态库，但 xcode_backend 未把 framework 装进 .app。
  # 缺库时运行到 path_provider 等 Objective-C 绑定即抛 DOBJC_initializeApi
  # 无法解析；打包阶段显式按标准版本化 framework 补齐、重签并硬校验，不打空包。
  local app_path="$1"
  local fw_name="objective_c"
  local framework="$app_path/Contents/Frameworks/${fw_name}.framework"

  # hook 产物路径不固定：.dart_tool/hooks_runner/shared/objective_c/build/<hash>/
  # objective_c.dylib，hash 随架构/配置变化。按目标架构 $ARCH 筛选后取最新一个；
  # 兼容旧版 .dart_tool/lib 布局。找不到必须失败，绝不能静默打缺库包。
  local candidates=()
  local d archs src
  for d in "$ROOT"/.dart_tool/hooks_runner/shared/objective_c/build/*/objective_c.dylib; do
    [[ -f "$d" ]] || continue
    archs="$(lipo -archs "$d" 2>/dev/null || true)"
    if echo "$archs" | tr ' ' '\n' | grep -qx "$ARCH"; then
      candidates+=("$d")
    fi
  done
  if [[ ${#candidates[@]} -eq 0 && -f "$ROOT/.dart_tool/lib/objective_c.dylib" ]]; then
    candidates+=("$ROOT/.dart_tool/lib/objective_c.dylib")
  fi
  if [[ ${#candidates[@]} -eq 0 ]]; then
    echo "    找不到 $ARCH 的 objective_c.dylib（native assets hook 未产出？）" >&2
    return 1
  fi
  src="$(ls -t "${candidates[@]}" | head -1)"
  echo "    补齐 objective_c.framework <- ${src#"$ROOT"/}"

  # 清掉旧的浅/版本化 framework，按 macOS 标准版本化结构重建（与 Flutter
  # copyNativeCodeAssetsMacOS 一致），否则 Xcode/codesign/Gatekeeper 校验不过。
  rm -rf "$framework" || return 1
  local versions_dir="$framework/Versions"
  local version_a="$versions_dir/A"
  local resources_dir="$version_a/Resources"
  mkdir -p "$resources_dir" || return 1
  cp "$src" "$version_a/$fw_name" || return 1

  # Versions/Current -> A；根目录 objective_c、Resources -> Versions/Current/...
  ln -s "A" "$versions_dir/Current" || return 1
  ln -s "Versions/Current/$fw_name" "$framework/$fw_name" || return 1
  ln -s "Versions/A/Resources" "$framework/Resources" || return 1

  cat > "$resources_dir/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>objective_c</string>
  <key>CFBundleIdentifier</key><string>io.flutter.flutter.native_assets.objective-c</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>objective_c</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleSignature</key><string>????</string>
  <key>CFBundleVersion</key><string>1.0</string>
</dict>
</plist>
PLIST

  # dylib 原始 install name 是 hooks_runner 下的绝对路径，改成 @rpath 相对名，
  # 与主程序 @executable_path/../Frameworks 的 rpath 对应。
  install_name_tool -id "@rpath/${fw_name}.framework/${fw_name}" \
    "$version_a/$fw_name" || return 1

  # 先签 framework，再重签整个 app，同时保留原有 entitlements/运行时声明。
  my_ide_sign_framework "$framework" || return 1
  my_ide_sign_app "$app_path" || return 1

  # 硬校验：文件（经符号链接解析）存在、架构匹配、签名有效，缺一即视为失败。
  local bin="$framework/$fw_name"
  if [[ ! -f "$bin" ]]; then
    echo "    objective_c.framework 未进入 .app，视为构建失败" >&2
    return 1
  fi
  if ! lipo -archs "$bin" 2>/dev/null | tr ' ' '\n' | grep -qx "$ARCH"; then
    echo "    objective_c 架构不含 $ARCH：$(lipo -archs "$bin" 2>/dev/null)" >&2
    return 1
  fi
  if ! codesign --verify --strict "$framework" 2>/dev/null; then
    echo "    objective_c.framework 签名校验失败" >&2
    return 1
  fi
  if ! codesign --verify --deep --strict "$app_path" 2>/dev/null; then
    echo "    .app 重签后整体校验失败" >&2
    return 1
  fi
  echo "    objective_c.framework 已嵌入并签名"
}

if [[ "$NO_CLEAN" -eq 0 ]]; then
  echo "==> 构建前清理旧 build 与 .dart_tool"
  clean_workspace
  echo
fi

if [[ "$DO_ANALYZE" -eq 1 ]]; then
  echo "==> flutter analyze"
  flutter analyze --no-fatal-infos
  echo
fi

echo "==> flutter build macos --release"
# --no-clean 重复打包：上次后补的浅 framework 若留在 Products，下一次
# Xcode 会在本函数执行前拒绝它（macOS 期望 Versions/Current/Resources）。
# 仅清这个生成物，构建后由 bundle_macos_native_assets 重新封装。
rm -rf "build/macos/Build/Products/Release/${APP_NAME}.app/Contents/Frameworks/objective_c.framework"
# Flutter 3.38.6 thinFramework bug：xcode_backend 把 ARCHS="arm64 x86_64"
# 透传给 lipo -verify_arch 多架构（lipo 一次只接受单架构），必报
# does not contain architectures。Release 走通用 destination 本机单架构即可。
FLUTTER_XCODE_ARCHS="$ARCH" FLUTTER_XCODE_ONLY_ACTIVE_ARCH=YES \
  flutter build macos --release

# 定位产物 .app：Products/Release 下唯一 .app（少数工程显示名与 package name 不一致时取第一个）。
PRODUCT_DIR="build/macos/Build/Products/$PRODUCT_SUBDIR"
APP_PATH="$(find "$PRODUCT_DIR" -maxdepth 1 -name '*.app' 2>/dev/null | head -1 || true)"
if [[ -z "${APP_PATH:-}" || ! -d "$APP_PATH" ]]; then
  echo "错误：在 $PRODUCT_DIR 找不到 .app 产物" >&2
  exit 1
fi
echo "==> 产物: $APP_PATH"

# 后处理对齐 release_desktop：补齐 native assets、剥离语言包，再校验可执行文件。
bundle_macos_native_assets "$ROOT/$APP_PATH"
strip_language_bundles "$ROOT/$APP_PATH"
# 误报兜底：set -e 在函数体内失效，flutter 失败仍会走到这里打空包。
# 校验可执行文件存在，不合格即标记失败。
if [[ ! -x "$APP_PATH/Contents/MacOS/${APP_NAME}" ]] && [[ -z "$(find "$APP_PATH/Contents/MacOS" -maxdepth 1 -type f | head -1)" ]]; then
  echo "错误：.app 内无可执行文件，视为构建失败" >&2
  exit 1
fi

# 退出正在运行的同名实例：已加载进内存的旧进程不影响替换，避免 .app 包内文件占用导致复制/重签失败。
echo "==> 退出运行中的 ${APP_NAME}（若在跑）"
osascript -e "quit app \"$APP_NAME\"" 2>/dev/null || true
sleep 1

# 覆盖安装：先清掉目标旧包，再 ditto 保留资源/权限完整复制。
echo "==> 安装到 $DEST"
rm -rf "$DEST"
ditto "$ROOT/$APP_PATH" "$DEST"

# 跨目录复制后 ad-hoc 重签（保留 entitlements/运行时声明），规避 Gatekeeper 对改动包的校验拦截。
my_ide_sign_app "$DEST" || { echo "错误：重签 $DEST 失败" >&2; exit 1; }

# 硬校验：Info.plist 可执行文件存在且有执行权限，不打空包/坏包。
EXEC_NAME="$(/usr/libexec/PlistBuddy -c 'Print CFBundleExecutable' "$DEST/Contents/Info.plist" 2>/dev/null || true)"
if [[ -z "${EXEC_NAME:-}" || ! -x "$DEST/Contents/MacOS/$EXEC_NAME" ]]; then
  echo "错误：$DEST 内无可执行文件（${EXEC_NAME}），视为安装失败" >&2
  exit 1
fi

echo "==> 安装完成: $DEST"
echo "    可从启动台或 /Applications 打开 ${APP_NAME}"

if [[ "$NO_CLEAN" -eq 0 ]]; then
  echo "==> 安装后清理 build 与 .dart_tool"
  clean_workspace
  echo "完成。"
fi
