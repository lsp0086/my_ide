// 终端面板空态三态回归：真失败态渲染指引文案、首帧未尝试态留白不误报失败、
// 源码口径保持极简留白（不 reintroduce EmptyState）。含失败/成功两个假后端。
// 按功能域从自检回归集归位（原 D7）。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/i18n/app_strings.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/ui/terminal_panel.dart';

String src(String path) => File(path).readAsStringSync();

/// 失败后端：create 即抛（验证终端失败态）。
class _FailBackend implements TerminalPanelBackend {
  @override
  Future<String> create() async => throw StateError('boom');
  @override
  String poll(String id) => '';
  @override
  Future<void> write(String id, String input) async {}
  @override
  bool isFinished(String id) => true;
  @override
  int? exitCodeOf(String id) => null;
  @override
  String? stateHintOf(String id) => null;
  @override
  String? cwdOf(String id) => null;
  @override
  String? writeGate(String input) => null;
  @override
  Future<bool> kill(String id) async => true;
  @override
  Future<void> disposeAll() async {}
}

/// 成功后端：create 返回自增 id（验证首帧未尝试态）。
class _OkBackend implements TerminalPanelBackend {
  int seq = 0;
  @override
  Future<String> create() async => 'ok-${seq++}';
  @override
  String poll(String id) => '';
  @override
  Future<void> write(String id, String input) async {}
  @override
  bool isFinished(String id) => false;
  @override
  int? exitCodeOf(String id) => null;
  @override
  String? stateHintOf(String id) => null;
  @override
  String? cwdOf(String id) => null;
  @override
  String? writeGate(String input) => null;
  @override
  Future<bool> kill(String id) async => true;
  @override
  Future<void> disposeAll() async {}
}

void main() {
  group('终端空态三态（widget + 源码）', () {
    testWidgets('真失败态：渲染指引文案（极简留白设计，无 EmptyState）', (tester) async {
      final b = _FailBackend();
      final m = TerminalPanelModel(backend: b);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildIdeTheme(Brightness.dark),
          home: StringsScope(
            strings: const AppStrings('zh'),
            child: Scaffold(
              body: SizedBox(height: 320, child: TerminalPanel(model: m)),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(m.tabs, isEmpty);
      expect(m.errorKind, TerminalPanelErrorKind.createFailed);
      expect(
        find.text('终端创建失败，点击标题栏 + 新建会话重试'),
        findsOneWidget,
        reason: '真失败态渲染指引文案（错误条另承载具体原因）',
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });

    testWidgets('首帧未尝试态不误报「终端创建失败」（留白）', (tester) async {
      final b = _OkBackend();
      final m = TerminalPanelModel(backend: b);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildIdeTheme(Brightness.dark),
          home: StringsScope(
            strings: const AppStrings('zh'),
            child: Scaffold(
              body: SizedBox(height: 320, child: TerminalPanel(model: m)),
            ),
          ),
        ),
      );
      // 单帧：自动建会话在 postFrame 才发起，首帧渲染的是未尝试态（留白）。
      expect(find.text('终端创建失败，点击标题栏 + 新建会话重试'), findsNothing,
          reason: '首帧未尝试不得误报失败');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });

    test('源码口径：保持极简留白、不引入 EmptyState', () {
      final s = src('lib/ui/terminal_panel.dart');
      expect(s.contains("import 'empty_state.dart';"), isFalse,
          reason: '保持既有极简留白设计（ui_panel_polish_test 锁定），勿 reintroduce EmptyState');
      expect(s.contains('EmptyState('), isFalse);
      expect(
        s.contains('model.errorKind == TerminalPanelErrorKind.createFailed'),
        isTrue,
        reason: '指引文案仅真失败态渲染',
      );
      expect(s.contains('return const SizedBox.shrink();'), isTrue,
          reason: '未尝试首帧留白');
      expect(s.contains('_buildStartingOrBlank'), isTrue);
    });
  });
}
