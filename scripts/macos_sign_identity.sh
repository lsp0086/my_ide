#!/usr/bin/env bash
# 稳定代码签名身份（供 install_macos.command / release_desktop.command source）
#
# 为什么需要：Flutter/Xcode 默认给未配置开发者团队的本机构建做 ad-hoc 签名
# （CODE_SIGN_IDENTITY = "-"）。ad-hoc 签名没有证书，designated requirement 只能
# 退化成 `cdhash H"…"`——每次重新构建 cdhash 都变，于是 TCC（辅助功能/屏幕录制/
# 自动化等）把新包认成"另一个程序"，授权记录失效、每次都要重新弹窗。
#
# 社区通行的开源做法（Hammerspoon / yabai / AeroSpace / Karabiner 等需要辅助功能
# 权限的项目文档里都提到）：用一张**固定证书**签名，让 designated requirement 变成
#   identifier "com.example.myIde" and certificate leaf[subject.CN] = "<固定 CN>"
# 该表达式只跟 bundle id + 证书主体有关，跨构建不变 → TCC 授权可以一直沿用。
#
# 身份解析顺序：
#   1. $MY_IDE_SIGN_ID（显式指定，可写证书全名或 SHA-1）
#   2. 钥匙串里现成的 "Apple Development" 身份（本机已有，零额外配置）
#   3. 自签名证书 "my_ide Local Signing"（没有开发者证书的机器，首次自动创建）
#
# 用法（在脚本里）：
#   source "$ROOT/scripts/macos_sign_identity.sh"
#   my_ide_sign_framework "$framework"   # 先签内嵌 framework
#   my_ide_sign_app "$app_path"          # 再签整个 .app（保留 entitlements）
#
# 诊断：
#   bash scripts/macos_sign_identity.sh --print   # 只打印将使用的身份与当前 DR
set -uo pipefail

MY_IDE_SIGN_IDENTITY_NAME="my_ide Local Signing"

# 解析签名身份；找不到且无法创建时返回非 0。
my_ide_resolve_sign_identity() {
  if [[ -n "${MY_IDE_SIGN_ID:-}" ]]; then
    printf '%s\n' "$MY_IDE_SIGN_ID"
    return 0
  fi

  local found
  found="$(security find-identity -v -p codesigning 2>/dev/null \
    | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -1)"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi

  # 自签名证书可能显示 CSSMERR_TP_NOT_TRUSTED，-v 会将其过滤；codesign
  # 实际仍可使用该 identity，因此固定名称查找不能加 -v。
  found="$(security find-identity -p codesigning 2>/dev/null \
    | sed -n "s/.*\"\\($MY_IDE_SIGN_IDENTITY_NAME\\)\".*/\\1/p" | head -1)"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi

  my_ide_create_self_signed_identity || return 1
  printf '%s\n' "$MY_IDE_SIGN_IDENTITY_NAME"
}

# 首次创建自签名代码签名证书并导入登录钥匙串（幂等：已存在直接返回）。
my_ide_create_self_signed_identity() {
  local name="$MY_IDE_SIGN_IDENTITY_NAME"
  local keychain="${HOME}/Library/Keychains/login.keychain-db"
  [[ -f "$keychain" ]] || keychain="${HOME}/Library/Keychains/login.keychain"

  local tmp
  tmp="$(mktemp -d)" || return 1

  openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
    -keyout "$tmp/key.pem" -out "$tmp/cert.pem" \
    -subj "/CN=${name}/O=my_ide Local" \
    -addext "basicConstraints=critical,CA:false" \
    -addext "keyUsage=critical,digitalSignature" \
    -addext "extendedKeyUsage=critical,codeSigning" \
    -addext "subjectKeyIdentifier=hash" >/dev/null 2>&1 || {
    echo "错误：openssl 生成自签名证书失败" >&2
    return 1
  }
  openssl pkcs12 -export -inkey "$tmp/key.pem" -in "$tmp/cert.pem" \
    -name "$name" -out "$tmp/id.p12" -passout pass:myide >/dev/null 2>&1 || {
    echo "错误：打包 p12 失败" >&2
    return 1
  }
  # -T 授权 codesign 使用该私钥，避免每次签名弹钥匙串访问框。
  local import_err
  if ! import_err="$(security import "$tmp/id.p12" -k "$keychain" -P myide \
      -T /usr/bin/codesign -T /usr/bin/security 2>&1 1>/dev/null)"; then
    echo "错误：导入自签名证书到钥匙串失败" >&2
    [[ -n "$import_err" ]] && printf '%s\n' "$import_err" >&2
    return 1
  fi
  # 让 codesign 无需交互即可取用私钥（失败不致命，最多首次签名弹一次授权框）。
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s \
    -k "" "$keychain" >/dev/null 2>&1 || true

  # 不能用 -v：自签名证书未加入系统信任时也会被算作 0 valid，但 codesign
  # 仍能使用证书与私钥完成签名。
  security find-identity -p codesigning 2>/dev/null | grep -q "$name" || {
    rm -rf "$tmp"
    echo "错误：自签名证书导入后未找到签名身份（需同时包含证书和私钥）" >&2
    return 1
  }
  rm -rf "$tmp"
  echo "    已创建稳定自签名身份：$name" >&2
}

# 签内嵌 framework（先内后外，避免外层签名被内层改动打回 ad-hoc）。
my_ide_sign_framework() {
  local path="$1"
  local id
  id="$(my_ide_resolve_sign_identity)" || return 1
  codesign --force --sign "$id" "$path"
}

# 签整个 .app，保留构建期 entitlements / 运行时声明。
my_ide_sign_app() {
  local path="$1"
  local id
  id="$(my_ide_resolve_sign_identity)" || return 1
  codesign --force --sign "$id" \
    --preserve-metadata=entitlements,requirements,flags,runtime \
    "$path"
}

# 打印签名身份与 designated requirement，便于核对"跨构建是否稳定"。
my_ide_print_signature() {
  local app="$1"
  local id
  id="$(my_ide_resolve_sign_identity)" || return 1
  echo "==> 签名身份：$id"
  echo "==> designated requirement："
  codesign -d -r- "$app" 2>&1 | sed -n 's/^#\{0,1\} *designated => /    /p'
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  case "${1:-}" in
    --print)
      app="${2:-/Applications/my_ide.app}"
      [[ -d "$app" ]] || { echo "错误：找不到 $app" >&2; exit 1; }
      my_ide_print_signature "$app"
      ;;
    -h|--help)
      sed -n '2,30p' "$0"
      ;;
    *)
      echo "用法：bash $0 --print [/Applications/my_ide.app]" >&2
      exit 1
      ;;
  esac
fi
