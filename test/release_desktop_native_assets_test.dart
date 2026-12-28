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
    // 签名走固定身份（scripts/macos_sign_identity.sh），不再 ad-hoc 签名
    // —— ad-hoc 每次 cdhash 都变，TCC 把新包认成另一个程序，辅助功能/
    // 屏幕录制授权每次打包都要重弹。
    final signer = File('scripts/macos_sign_identity.sh').readAsStringSync();
    expect(
      script,
      contains(r'source "$ROOT/scripts/macos_sign_identity.sh"'),
    );
    expect(script, contains(r'my_ide_sign_framework "$framework"'));
    expect(script, contains(r'my_ide_sign_app "$app_path"'));
    expect(signer, contains(r'codesign --force --sign "$id" "$path"'));
    expect(
      signer,
      contains('--preserve-metadata=entitlements,requirements,flags,runtime'),
    );
    expect(
      signer,
      isNot(contains(r'codesign --force --sign - ')),
      reason: '固定身份签名后不得回退 ad-hoc（否则 TCC 授权跨构建失效）',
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
    // 发布编译已按三端拆成独立 workflow，macOS 侧在 release-macos.yml。
    final workflow = File(
      '.github/workflows/release-macos.yml',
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

  test('发布编译三端各自独立 workflow，互不取消（防回退到单 matrix）', () {
    final dir = Directory('.github/workflows');
    final names = dir
        .listSync()
        .whereType<File>()
        .map((f) => f.uri.pathSegments.last)
        .toList();

    // 旧的三端共用矩阵文件必须不存在，否则一次触发三端同 run、互相取消。
    expect(names, isNot(contains('release-desktop.yml')));

    for (final os in ['macos', 'windows', 'linux']) {
      final file = File('.github/workflows/release-$os.yml');
      expect(file.existsSync(), isTrue, reason: '缺少 release-$os.yml');
      final src = file.readAsStringSync();
      expect(
        src,
        contains('group: release-$os-\${{ github.ref }}'),
        reason: '每端必须有独立 concurrency group，否则一端重跑会取消另一端',
      );
      expect(
        src,
        contains('cancel-in-progress: false'),
        reason: '重复触发应排队而不是掐掉正在跑的发布编译',
      );
      expect(src, contains("flutter-version: '3.38.6'"));
    }
  });
  test('release_desktop --no-clean 在参数解析后生效（源码口径）', () {
    final script = File('scripts/release_desktop.command').readAsStringSync();
    final parse = script.indexOf('for arg in "\$@"; do');
    final noCleanFlag = script.indexOf('--no-clean) NO_CLEAN=1');
    final guard = script.indexOf('if (( ! NO_CLEAN )); then');
    final cleanBuild = script.indexOf('rm -rf build');
    expect(parse, greaterThanOrEqualTo(0));
    expect(noCleanFlag, greaterThan(parse));
    expect(guard, greaterThan(noCleanFlag));
    expect(
      cleanBuild,
      greaterThan(guard),
      reason: '清理此前无条件执行在参数解析前，--no-clean/--help 也会毁缓存',
    );
    expect(
      script,
      contains('rm -rf build .dart_tool/flutter_build'),
      reason: '默认清理需覆盖 build 与 .dart_tool/flutter_build，同时保留 package_config/hooks_runner',
    );
    expect(
      script,
      isNot(contains('flutter clean')),
      reason: 'release 脚本不得全量删除 .dart_tool；全量清理由 clean_cache --dart-tool 或安装脚本显式负责',
    );
    expect(
      script,
      isNot(contains('rm -rf .dart_tool\n')),
      reason: '不得删除整个 .dart_tool，避免 IDE 引用飘红与依赖重取',
    );
  });

  test('clean_cache 默认不清理全局缓存，--global 才置位（源码口径）', () {
    final script = File('scripts/clean_cache.command').readAsStringSync();
    expect(
      script,
      contains('GLOBAL=0'),
      reason: '默认 1 会把 ~/.pub-cache/Gradle/DerivedData 一起删掉',
    );
    expect(script, contains('--global) GLOBAL=1'));
    final defaultIdx = script.indexOf('GLOBAL=0');
    final parseIdx = script.indexOf('for arg in "\$@"; do');
    expect(defaultIdx, lessThan(parseIdx));
  });
}
