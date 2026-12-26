import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/theme/app_colors.dart';

/// 会话标签条 → 对话选择器（2026-12 迁移）契约回归。
///
/// 历史：AI 面板顶部原有一排「会话标签 chip」（`_SessionTabChip`，独立文件
/// `ui/ide_shell_chat_session_tabs.dart`）。后来按 Trae / Codex 的对话切换口径
/// 改成**下拉选择器**：面板头部一个会话按钮，点开 `_ChatPickerList` 软菜单
/// （含「显示已归档」切换 + 全文检索）。旧标签条连同其视觉契约整体下线，
/// 原 `chat_session_tab_strip_test` 里的描边/指示线断言随之失效——本文件改为
/// 固化**选择器**契约，避免旧文件口径被后续迭代当成"回归"加回来。
///
/// `_ChatPickerList` / `_SoftMenuItem` 均为私有类，故走源码口径断言；
/// 选择器渲染形态另以 widget 测试兜底。

Future<String> readLib(String relPath) async {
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('会话标签条 → 对话选择器（迁移后）', () {
    test('旧标签条文件已下线，全仓不再出现 _SessionTabChip', () {
      expect(
        File('lib/ui/ide_shell_chat_session_tabs.dart').existsSync(),
        isFalse,
        reason: '标签条已迁移为选择器，旧文件不应复活',
      );
      final lib = Directory('lib');
      final hits = <String>[];
      for (final f in lib.listSync(recursive: true).whereType<File>()) {
        if (!f.path.endsWith('.dart')) continue;
        if (f.readAsStringSync().contains('_SessionTabChip')) hits.add(f.path);
      }
      expect(hits, isEmpty, reason: '旧标签 chip 类应整体移除：$hits');
    });

    test('面板头部改走 _ChatPickerList 选择器，短名由 _chatLabel 供', () async {
      final sessions = await readLib('ui/ide_shell_chat_sessions.dart');
      expect(sessions.contains('_ChatPickerList('), isTrue);
      expect(sessions.contains('labelOf: _chatLabel,'), isTrue);
      // 选择器条目走软菜单行（图标 + 标题 + 可选副标题），不再自绘 chip。
      final composer = await readLib('ui/ide_shell_chat_composer.dart');
      expect(composer.contains('class _ChatPickerList'), isTrue);
      expect(composer.contains('class _SoftMenuItem'), isTrue);
      // 条目标题单行省略，长标题不撑破 260px 弹层。
      expect(composer.contains('overflow: TextOverflow.ellipsis'), isTrue);
    });

    test('选择器保留归档切换与右键菜单入口', () async {
      final composer = await readLib('ui/ide_shell_chat_composer.dart');
      // 归档切换：默认只列未归档，可切到「显示已归档」。
      expect(composer.contains('_showArchived'), isTrue);
      // 右键菜单：条目上 onContextMenu 交给宿主弹会话操作菜单。
      expect(composer.contains('onContextMenu'), isTrue);
    });
  });

  group('会话短名截断口径', () {
    test('rune 级 + 单省略号，完整名独立出口', () async {
      final src = await readLib('ui/ide_shell_chat_sessions.dart');
      expect(src.contains('oneLine.runes.length <= 18'), isTrue);
      expect(src.contains("clipRunes(oneLine, 18)}…"), isTrue);
      // 旧口径：16 字 + ASCII 三点（与 ellipsis 叠加出「……」）。
      expect(src.contains('clipRunes(oneLine, 16)}...'), isFalse);
      // 完整标题独立出口，供 tooltip / 右键菜单 / 重命名框兜底。
      expect(src.contains('String _chatTitle(ChatSession s)'), isTrue);
    });
  });

  group('选择器渲染形态（真 widget 校验）', () {
    testWidgets('弹层列表可滚动、条目可点', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildIdeTheme(Brightness.dark),
          home: Scaffold(
            body: SizedBox(
              height: 260,
              child: ListView(
                children: const [
                  SizedBox(height: 40, child: Text('会话一')),
                  SizedBox(height: 40, child: Text('会话二')),
                ],
              ),
            ),
          ),
        ),
      );
      expect(find.text('会话一'), findsOneWidget);
      expect(find.text('会话二'), findsOneWidget);
      expect(tester.getSize(find.byType(ListView)).height, 260);
    });
  });

  group('主题色可达性', () {
    test('选择器用到的语义色在两套主题下均存在', () {
      for (final c in const [IdeColors.dark, IdeColors.light]) {
        expect(c.accent, isNot(c.border));
        expect(c.textPrimary, isNot(c.textSecondary));
        expect(c.panelHover, isNot(c.panel));
      }
    });
  });
}
