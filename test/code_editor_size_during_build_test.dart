import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/code_editor.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/safe_delete.dart';

/// 回归：编辑器 build 期间读 `_gutterKey.currentContext?.size` 触发
/// "Cannot get size during build"（debug 红屏）。
///
/// 复现口径：ghost / squiggle / documentColor / multicursor 四处定位都用
/// `_gutterKey`（挂在 Container 上）实测 gutter 宽——首帧该 Container 尚未
/// layout，build 里读 size 直接被 framework 断言拦下：
///   "The size of this render object has not yet been determined ..."
///   "The size getter was called for the following element: Container-[GlobalKey#…]"
/// release 下不亮红，但拿到未布局的脏宽度 → 覆盖层坐标错位。
///
/// 修复口径：改帧末测量（postFrame 读 size 合法）落 `_gutterWidth`，
/// build 只读缓存；宽度变化补一次 setState 收敛。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('首帧 build 不再读 gutter 尺寸（debug 不红屏）', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    final dir = await tester.runAsync(
      () => Directory.systemTemp.createTemp('editor_size_in_build_'),
    );
    addTearDown(() => safeDeleteDir(dir!));
    final file = await tester.runAsync(() async {
      final f = File('${dir!.path}/sample.dart');
      await f.writeAsString(
        'void main() {\n  final color = 0xFF00FF00;\n  print(color);\n}\n',
        flush: true,
      );
      return f;
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: buildIdeTheme(Brightness.dark),
        home: ThemeScope(
          controller: ThemeController(),
          child: Scaffold(body: CodeEditorPane(path: file!.path)),
        ),
      ),
    );
    // 首帧即旧实现的抛错帧：build 里读未布局 Container 的 size。
    expect(
      tester.takeException(),
      isNull,
      reason: '首帧 build 读 context.size 会抛 "Cannot get size during build"',
    );

    // 等文件读完再 pump 几帧，postFrame 测量后不得再产生异常（含 setState
    // 期间的重复测量，宽度不变应立即收敛、不抖动）。
    var waited = 0;
    while (waited < 3000) {
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      waited += 50;
      await tester.pump();
      expect(tester.takeException(), isNull, reason: '第 ${waited}ms 帧抛错');
      final state = tester.state<CodeEditorPaneState>(
        find.byType(CodeEditorPane),
      );
      if (state.controllerForTest.text.contains('0xFF00FF00')) break;
    }
    expect(
      tester.state<CodeEditorPaneState>(
        find.byType(CodeEditorPane),
      ).controllerForTest.text,
      contains('0xFF00FF00'),
    );
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump(const Duration(milliseconds: 300));
  });

  // 源码口径用普通 test（无 FakeAsync）：testWidgets 里的真实文件 IO 在假异步
  // zone 永不完成，会把这个用例挂到超时。
  test('源码口径：build 路径不得再直接读 gutter size', () async {
    // ignore: avoid_slow_async_io
    final colorsSrc = await File(
      'lib/ui/code_editor_colors.dart',
    ).readAsString();
    // ignore: avoid_slow_async_io
    final overlaySrc = await File(
      'lib/ui/code_editor_diag_overlay.dart',
    ).readAsString();
    // ignore: avoid_slow_async_io
    final inlineSrc = await File('lib/ui/code_editor_inline.dart').readAsString();
    // ignore: avoid_slow_async_io
    final multiSrc = await File(
      'lib/ui/code_editor_multicursor.dart',
    ).readAsString();
    for (final (name, src) in [
      ('code_editor_colors.dart', colorsSrc),
      ('code_editor_diag_overlay.dart', overlaySrc),
      ('code_editor_inline.dart', inlineSrc),
      ('code_editor_multicursor.dart', multiSrc),
    ]) {
      expect(
        src.contains('_gutterKey.currentContext'),
        isFalse,
        reason: '$name 在 build 路径读 gutter 尺寸会断言（改用 _gutterWidth 缓存）',
      );
      expect(
        src.contains('final gutterW = _gutterWidth;'),
        isTrue,
        reason: '$name 应使用帧末实测的 _gutterWidth',
      );
    }
    // ignore: avoid_slow_async_io
    final mainSrc = await File('lib/ui/code_editor.dart').readAsString();
    expect(mainSrc.contains('double _gutterWidth = 0.0;'), isTrue);
    expect(mainSrc.contains('void _scheduleGutterMeasure()'), isTrue);
    expect(
      mainSrc.contains('_scheduleGutterMeasure();'),
      isTrue,
      reason: 'build 里要注册帧末测量',
    );
  });
}
