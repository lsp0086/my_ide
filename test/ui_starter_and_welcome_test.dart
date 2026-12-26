import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/file_preview.dart';

/// UI 第一轮检索迭代回归（任务清单 1.0.7 轮 UI-1 / UI-2 / UI-3）：
/// - UI-1 主聊天空态 prompt starters（源码口径——空态在私有 part 内，
///   与 ui_panel_regression_test 既定「源码口径」校验方式一致）；
/// - UI-2 编辑器欢迎页快捷键速查卡（EmptyEditorPane 公开，真交互校验）；
/// - UI-3 空态规格收敛（version/stats/mcp 三面板改 import 统一 EmptyState）。

Future<String> readLib(String relPath) async {
  // 整库口径：主文件 + 同名 `_` 前缀 part 拼接（库拆分后断言不漂移）。
  final base = File('lib/$relPath');
  var out = await base.readAsString();
  final stem = relPath.split('/').last.replaceAll('.dart', '');
  final parts = base.parent.listSync().whereType<File>().where((f) {
    final name = f.uri.pathSegments.last;
    return name.startsWith('${stem}_') && name.endsWith('.dart');
  }).toList()..sort((a, b) => a.path.compareTo(b.path));
  for (final f in parts) {
    out += await f.readAsString();
  }
  return out;
}

Widget welcomeApp(Widget child) {
  return MaterialApp(
    theme: buildIdeTheme(Brightness.dark),
    home: ThemeScope(
      controller: ThemeController(),
      child: Scaffold(body: child),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('UI-1 主聊天空态 prompt starters（源码口径）', () {
    test('空会话空态含 4 个快捷任务与回填接线', () async {
      final src = await readLib('ui/ide_shell_chat_build.dart');
      // 四个 starter 文案（i18n getter）与组件/回填扩展均在库内。
      for (final prompt in const [
        'chatStarterExplain',
        'chatStarterBugs',
        'chatStarterTests',
        'chatStarterReview',
        'chatStartersTitle',
      ]) {
        expect(src, contains(prompt));
      }
      expect(src, contains('_ChatStarterChip'));
      expect(src, contains('_fillComposerDraft'));
      // 回填只置控制器+聚焦，不自动发送（无会话发送由 _sendMessage 自建）。
      expect(src, contains('_controller.text = text;'));
      expect(src, contains('_focusNode.requestFocus();'));
    });

    test('starter 文案接入 i18n', () async {
      final src = await readLib('i18n/app_strings.dart');
      expect(src, contains('解释项目结构'));
      expect(src, contains('找出可能的 bug 风险'));
      expect(src, contains('给核心模块补测试'));
      expect(src, contains('审查最近的改动'));
    });
  });

  group('UI-2 编辑器欢迎页快捷键速查卡', () {
    testWidgets('有工作区时渲染 7 行且点击分发全部命令', (tester) async {
      final dispatched = <WelcomeCommand>[];
      await tester.pumpWidget(
        welcomeApp(
          EmptyEditorPane(
            hasWorkspace: true,
            onRunCommand: dispatched.add,
          ),
        ),
      );
      expect(find.text('快捷键速查'), findsOneWidget);
      expect(find.text('快速打开文件'), findsOneWidget);
      expect(find.text('切换标签页'), findsOneWidget);
      // 行名与 hint 文本有同名字符串（如"命令面板"），按每行唯一图标点击。
      // 7 行超过底栏可视高度，点击前先滚到该行（原 5 行时代刚好可见）。
      final listScrollable = find.descendant(
        of: find.byType(ListView),
        matching: find.byType(Scrollable),
      );
      for (final icon in const [
        Icons.keyboard_command_key_rounded,
        Icons.save_rounded,
        Icons.description_outlined,
        Icons.tab_rounded,
        Icons.add_comment_rounded,
        Icons.terminal_rounded,
        Icons.public_rounded,
      ]) {
        await tester.scrollUntilVisible(
          find.byIcon(icon),
          40,
          scrollable: listScrollable,
        );
        await tester.tap(find.byIcon(icon));
        await tester.pump();
      }
      expect(dispatched, equals([
        WelcomeCommand.palette,
        WelcomeCommand.save,
        WelcomeCommand.quickOpen,
        WelcomeCommand.nextTab,
        WelcomeCommand.newChat,
        WelcomeCommand.terminal,
        WelcomeCommand.console,
      ]));
    });

    testWidgets('无工作区时不渲染速查卡（只留打开项目入口）', (tester) async {
      await tester.pumpWidget(
        welcomeApp(
          EmptyEditorPane(
            hasWorkspace: false,
            onOpenFolder: () {},
            onRunCommand: _safeNoop,
          ),
        ),
      );
      expect(find.text('快捷键速查'), findsNothing);
      expect(find.text('打开项目'), findsOneWidget);
    });

    testWidgets('280px 窄宽下速查卡不溢出', (tester) async {
      await tester.pumpWidget(
        welcomeApp(
          Center(
            child: SizedBox(
              width: 280,
              height: 560,
              child: EmptyEditorPane(
                hasWorkspace: true,
                onRunCommand: (_) {},
              ),
            ),
          ),
        ),
      );
      // RenderFlex overflow 会以异常失败本用例；能 pump 完即通过。
      expect(find.text('快捷键速查'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('UI-3 空态规格收敛（统一 EmptyState）', () {
    test('version/stats/mcp 三面板 import 并使用 EmptyState', () async {
      for (final rel in const [
        'ui/version_panel.dart',
        'ui/stats_panel.dart',
        'ui/mcp_settings_panel.dart',
      ]) {
        final src = await readLib(rel);
        expect(src, contains("import 'empty_state.dart';"), reason: rel);
        expect(src, contains('EmptyState('), reason: rel);
      }
    });

    test('手写空态残迹已清（旧规格文本不再出现）', () async {
      final version = await readLib('ui/version_panel.dart');
      expect(version.contains('U5.1：空态升级 D5 规格'), isFalse);
      final stats = await readLib('ui/stats_panel.dart');
      expect(stats.contains('E17：空态加图标'), isFalse);
      final mcp = await readLib('ui/mcp_settings_panel.dart');
      // A5-11 手写容器（panelHover 底 + 圆角边框卡）已删除，改走统一组件。
      expect(mcp.contains('withValues(alpha: 0.4)'), isFalse);
    });
  });
}

void _safeNoop(WelcomeCommand _) {}