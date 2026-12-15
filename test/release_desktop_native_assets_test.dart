import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 锁定 macOS 发布脚本对 objective_c 原生库的装订与硬校验契约：
/// Flutter 3.38.6 + path_provider_foundation 的 AOT 产物未进 .app 时，
/// 脚本必须按目标架构找到 dylib、重建成标准 versioned framework、重签并
/// 校验，缺库即失败，不得静默打空包。断言对齐脚本当前实现（hook 产物为
/// hooks_runner hash 目录，兼容旧 .dart_tool/lib 布局）。
void main() {
  test('macOS 发布包装订并校验 objective_c 原生库', () {
    final script = File('scripts/release_desktop.command').readAsStringSync();

    // 装订函数与原生库来源探测：hash 目录按架构筛选 + 旧布局兜底 + 取最新。
    expect(script, contains('bundle_macos_native_assets()'));
    expect(
      script,
      contains(
        '.dart_tool/hooks_runner/shared/objective_c/build/*/objective_c.dylib',
      ),
    );
    expect(script, contains(r'grep -qx "$ARCH"'));
    expect(
      script,
      contains(r'candidates+=("$ROOT/.dart_tool/lib/objective_c.dylib")'),
    );
    expect(script, contains(r'src="$(ls -t "${candidates[@]}" | head -1)"'));

    // 标准 versioned framework + plist + install name + 重签。
    expect(script, contains(r'cp "$src" "$version_a/$fw_name"'));
    expect(script, contains('io.flutter.flutter.native_assets.objective-c'));
    expect(
      script,
      contains(r'<key>CFBundlePackageType</key><string>FMWK</string>'),
    );
    expect(
      script,
      contains(
        r'install_name_tool -id "@rpath/${fw_name}.framework/${fw_name}"',
      ),
    );
    expect(script, contains(r'codesign --force --sign - "$framework"'));
    expect(
      script,
      contains('--preserve-metadata=entitlements,requirements,flags,runtime'),
    );

    // 硬校验：缺库/架构/签名/整体校验失败都必须报错。
    expect(script, contains('objective_c.framework 未进入 .app，视为构建失败'));
    expect(script, contains(r'codesign --verify --deep --strict "$app_path"'));

    // 顺序：先清旧 framework → flutter build → 装订 → 打包 zip。
    final preClean = script.indexOf(
      r'rm -rf "build/macos/Build/Products/Release/${APP_NAME}.app/Contents/Frameworks/objective_c.framework"',
    );
    final flutterBuild = script.indexOf('flutter build macos --release');
    final bundleCall = script.indexOf(
      r'bundle_macos_native_assets "$ROOT/$app_path" || return 1',
    );
    final zipCall = script.indexOf(r'zip_dir "$ROOT/$app_path" "$zip_path"');
    expect(preClean, greaterThan(0));
    expect(flutterBuild, greaterThan(preClean));
    expect(bundleCall, greaterThan(flutterBuild));
    expect(zipCall, greaterThan(bundleCall));

    // thinFramework 兼容：Release 只编本机单架构。
    expect(script, contains('FLUTTER_XCODE_ONLY_ACTIVE_ARCH=YES'));
  });

  test('macOS CI 复用本地发布脚本的原生库装订契约', () {
    final workflow = File(
      '.github/workflows/release-desktop.yml',
    ).readAsStringSync();
    final start = workflow.indexOf('- name: Build and Package macOS');
    final end = workflow.indexOf('- name: Generate SHA256 checksums', start);
    expect(start, greaterThanOrEqualTo(0));
    expect(end, greaterThan(start));
    final mac = workflow.substring(start, end);

    expect(mac, contains('bash scripts/release_desktop.command --skip-check'));
    expect(mac, contains(r'OUT_DIR="$GITHUB_WORKSPACE/dist"'));
    expect(
      mac,
      isNot(contains('flutter build macos --release')),
      reason: 'CI 不得绕过脚本直接构建后 zip，否则缺 objective_c.framework',
    );
    expect(mac, isNot(contains('zip -qry')));
  });
}
