#!/usr/bin/env bash
# 桌面发布：本机可编的平台 → dist/ 扁平打包 → 默认清理 build 与 .dart_tool/flutter_build（--no-clean 跳过；保留 .dart_tool 其余内容避免引用飘红）
# 依赖 packages/clipboard（path），Windows 可直接 flutter build，无需再 patch。
# 用法：
#   ./scripts/release_desktop.command
#   ./scripts/release_desktop.command --no-clean
#   ./scripts/release_desktop.command --skip-check
#   OUT_DIR=artifacts ./scripts/release_desktop.command
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
# 稳定签名身份：固定证书 → designated requirement 不随构建变化，TCC 授权可持续。
source "$ROOT/scripts/macos_sign_identity.sh"
NO_CLEAN=0
SKIP_CHECK=0
for arg in "$@"; do
  case "$arg" in
    --no-clean) NO_CLEAN=1 ;;
    --skip-check) SKIP_CHECK=1 ;;
    -h|--help)
      sed -n '2,8p' "$0"
      exit 0
      ;;
  esac
done
# C1：清理必须在参数解析之后并由 --no-clean 保护——此前无条件先删
# build，--no-clean/--help 也会清空构建缓存。
if (( ! NO_CLEAN )); then
  rm -rf build .dart_tool/flutter_build
  echo "===> 清理旧的build"
fi

if ! command -v flutter >/dev/null 2>&1; then
  echo "错误：找不到 flutter，请先配置 PATH" >&2
  exit 1
fi

VERSION_LINE="$(grep -E '^version:' pubspec.yaml | head -1 | awk '{print $2}')"
VERSION="${VERSION_LINE%%+*}"
BUILD_NUM="${VERSION_LINE##*+}"
APP_NAME="$(grep -E '^name:' pubspec.yaml | head -1 | awk '{print $2}')"
HOST="$(uname -s | tr '[:upper:]' '[:lower:]')"
ARCH="$(uname -m)"
STAMP="$(date +%Y%m%d-%H%M%S)"
OUT_DIR="${OUT_DIR:-$ROOT/dist}"
if [[ "$OUT_DIR" != /* ]]; then
  OUT_DIR="$ROOT/$OUT_DIR"
fi
mkdir -p "$OUT_DIR"

echo "==> 项目: $APP_NAME  版本: $VERSION+$BUILD_NUM  主机: $HOST/$ARCH"
echo "==> 输出目录: $OUT_DIR"
echo

ok=()
skip=()
fail=()

zip_dir() {
  local src="$1"
  local dest_zip="$2"
  local parent base
  parent="$(dirname "$src")"
  base="$(basename "$src")"
  rm -f "$dest_zip"
  (cd "$parent" && zip -qry "$dest_zip" "$base")
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$dest_zip" > "${dest_zip}.sha256"
  else
    shasum -a 256 "$dest_zip" > "${dest_zip}.sha256"
  fi
  echo "    已生成: $dest_zip"
  echo "    已生成: ${dest_zip}.sha256"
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

build_macos() {
  local app_path zip_path
  echo "--> 构建 macOS Release..."
  # --no-clean 重复打包：上次后补的浅 framework 若留在 Products，下一次
  # Xcode 会在本函数执行前拒绝它（macOS 期望 Versions/Current/Resources）。
  # 仅清这个生成物，构建后由 bundle_macos_native_assets 重新封装。
  rm -rf "build/macos/Build/Products/Release/${APP_NAME}.app/Contents/Frameworks/objective_c.framework"
  # Flutter 3.38.6 thinFramework bug：xcode_backend 把 ARCHS="arm64 x86_64"
  # 透传给 lipo -verify_arch 多架构（lipo 一次只接受单架构），必报
  # does not contain architectures。Release 走通用 destination 本机单架构即可。
  FLUTTER_XCODE_ARCHS="$ARCH" FLUTTER_XCODE_ONLY_ACTIVE_ARCH=YES \
    flutter build macos --release || return 1
  app_path="build/macos/Build/Products/Release/${APP_NAME}.app"
  if [[ ! -d "$app_path" ]]; then
    # 少数工程显示名与 package name 不一致，取唯一 .app
    app_path="$(find build/macos/Build/Products/Release -maxdepth 1 -name '*.app' | head -1 || true)"
  fi
  if [[ -z "${app_path:-}" || ! -d "$app_path" ]]; then
    echo "    找不到 .app 产物" >&2
    return 1
  fi
  bundle_macos_native_assets "$ROOT/$app_path" || return 1
  strip_language_bundles "$ROOT/$app_path"
  # 误报兜底：set -e 在 if "$fn" 调用的函数体内失效，flutter 失败仍会
  # 走到这里打空包。校验可执行文件与包体积，不合格即标记失败。
  if [[ ! -x "$app_path/Contents/MacOS/${APP_NAME}" ]] && [[ -z "$(find "$app_path/Contents/MacOS" -maxdepth 1 -type f | head -1)" ]]; then
    echo "    .app 内无可执行文件，视为构建失败" >&2
    return 1
  fi
  zip_path="$OUT_DIR/${APP_NAME}-${VERSION}-macos-${ARCH}.zip"
  zip_dir "$ROOT/$app_path" "$zip_path"
  local zip_size
  zip_size="$(stat -f%z "$zip_path" 2>/dev/null || stat -c%s "$zip_path" 2>/dev/null || echo 0)"
  if [[ "${zip_size:-0}" -lt 1048576 ]]; then
    echo "    产物 zip 仅 ${zip_size}B（<1MB），视为构建失败" >&2
    return 1
  fi
}

build_linux() {
  echo "--> 构建 Linux Release..."
  flutter build linux --release
  local bundle="build/linux/x64/release/bundle"
  if [[ ! -d "$bundle" ]]; then
    bundle="$(find build/linux -type d -path '*/release/bundle' | head -1 || true)"
  fi
  if [[ -z "${bundle:-}" || ! -d "$bundle" ]]; then
    echo "    找不到 linux bundle" >&2
    return 1
  fi
  strip_language_bundles "$ROOT/$bundle"
  local zip_path="$OUT_DIR/${APP_NAME}-${VERSION}-linux-x64.zip"
  zip_dir "$ROOT/$bundle" "$zip_path"
}

build_windows() {
  echo "--> 构建 Windows Release..."
  flutter build windows --release
  local runner="build/windows/x64/runner/Release"
  if [[ ! -d "$runner" ]]; then
    runner="$(find build/windows -type d -path '*/runner/Release' | head -1 || true)"
  fi
  if [[ -z "${runner:-}" || ! -d "$runner" ]]; then
    echo "    找不到 windows Release 目录" >&2
    return 1
  fi
  strip_language_bundles "$ROOT/$runner"
  local zip_path="$OUT_DIR/${APP_NAME}-${VERSION}-windows-x64.zip"
  zip_dir "$ROOT/$runner" "$zip_path"
}

try_platform() {
  local name="$1"
  local dir="$2"
  local fn="$3"
  if [[ ! -d "$dir" ]]; then
    skip+=("$name(无 $dir 工程)")
    return
  fi
  if "$fn"; then
    ok+=("$name")
  else
    fail+=("$name")
  fi
}

echo "==> flutter pub get"
flutter pub get
echo

if [[ "$SKIP_CHECK" -eq 0 ]]; then
  echo "==> flutter analyze --no-fatal-infos"
  flutter analyze --no-fatal-infos
  echo
  # 暂时不跑测试，需要放开时取消下面三行注释即可
  # echo "==> flutter test"
  # flutter test
  # echo
else
  echo "==> 已跳过 analyze/test (--skip-check)"
  echo
fi

case "$HOST" in
  darwin)
    try_platform "macos" "macos" build_macos
    # Flutter 官方不支持在 macOS 上交叉编译 Windows/Linux 桌面产物
    if [[ -d windows ]]; then
      skip+=("windows(需在 Windows 主机执行本脚本)")
    fi
    if [[ -d linux ]]; then
      skip+=("linux(需在 Linux 主机执行本脚本)")
    fi
    ;;
  linux)
    try_platform "linux" "linux" build_linux
    if [[ -d macos ]]; then
      skip+=("macos(需在 macOS 主机执行本脚本)")
    fi
    if [[ -d windows ]]; then
      skip+=("windows(需在 Windows 主机执行本脚本)")
    fi
    ;;
  msys*|mingw*|cygwin*|windows*)
    try_platform "windows" "windows" build_windows
    if [[ -d macos ]]; then
      skip+=("macos(需在 macOS 主机执行本脚本)")
    fi
    if [[ -d linux ]]; then
      skip+=("linux(需在 Linux 主机执行本脚本)")
    fi
    ;;
  *)
    echo "未识别主机: $HOST" >&2
    exit 1
    ;;
esac

echo
cat > "$OUT_DIR/BUILD_INFO-${STAMP}.txt" <<INFO
app=$APP_NAME
version=$VERSION+$BUILD_NUM
host=$HOST/$ARCH
built_at=$STAMP
ok=${ok[*]:-}
skip=${skip[*]:-}
fail=${fail[*]:-}
INFO

echo "==> 发布结果"
echo "  成功: ${ok[*]:-无}"
echo "  跳过: ${skip[*]:-无}"
echo "  失败: ${fail[*]:-无}"
echo "  产物目录: $OUT_DIR"
ls -lh "$OUT_DIR" | sed 's/^/  /'
echo

if [[ "$NO_CLEAN" -eq 0 ]]; then
  echo "==> 清理 build 与 .dart_tool/flutter_build（保留 .dart_tool 其余内容避免引用飘红）"
  cd "$ROOT"
  rm -rf build .dart_tool/flutter_build
  echo "完成。"
else
  echo "==> 已跳过清理 build 与 flutter_build (--no-clean)"
fi

if [[ ${#fail[@]} -gt 0 ]]; then
  exit 1
fi
