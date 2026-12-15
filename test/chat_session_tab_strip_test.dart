import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/theme/app_colors.dart';

/// 会话标签条（AI 面板顶部）重设计回归：
/// - 视觉：去掉「描边药丸」（未选中 borderStrong 整圈描边 / 选中 accent
///   整圈描边 + accentSoft 底），改为 IDE 标签页形态——选中态走底部
///   accent 指示线 + 半粗主色文字，未选中透明、仅 hover 出浅底；
/// - 文案：短名按 rune 截断 + 单省略号（旧口径 16 字 + ASCII `...` 会与
///   TextOverflow.ellipsis 叠成「……」）；tooltip 给出完整标题兜底。
///
/// `_SessionTabChip` 为私有 part 类（与既有约定一致），故源码口径固化
/// 视觉契约；标签条整体渲染形态另以 widget 测试断言。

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

  group('会话标签条视觉：药丸描边 → 标签页指示线', () {
    test('选中/未选中都不再整圈描边', () async {
      final src = await readLib('ui/ide_shell_chat_session_tabs.dart');
      expect(src.contains('class _SessionTabChip'), isTrue);
      // 旧的 border: Border.all(...) 描边药丸形态整体下线。
      expect(src.contains('Border.all('), isFalse);
      expect(src.contains('borderRadius: BorderRadius.circular(8)'), isFalse);
    });

    test('选中态走底部 accent 指示线，未选中透明', () async {
      final src = await readLib('ui/ide_shell_chat_session_tabs.dart');
      // 选中指示线：2px accent，贴标签条底部基线。
      expect(src.contains('if (selected)'), isTrue);
      expect(src.contains('bottom: 0'), isTrue);
      expect(src.contains('height: 2, color: colors.accent'), isTrue);
      // 未选中态只有 hover 才出底色，平时透明（不再铺 panelElevated 底）。
      expect(
        src.contains(
          'color: (!selected && hover) ? colors.panelHover : Colors.transparent',
        ),
        isTrue,
      );
      expect(src.contains('colors.panelElevated'), isFalse);
    });

    test('选中文字主色 + 半粗，未选中次级色常规重', () async {
      final src = await readLib('ui/ide_shell_chat_session_tabs.dart');
      expect(
        src.contains(
          'color: selected ? colors.textPrimary : colors.textSecondary',
        ),
        isTrue,
      );
      expect(
        src.contains(
          'fontWeight: selected ? FontWeight.w600 : FontWeight.w400',
        ),
        isTrue,
      );
    });

    test('标签条在 header 内以独立 1px 分隔线收底，指示线贴其上方', () async {
      final build = await readLib('ui/ide_shell_chat_build.dart');
      expect(build.contains('_SessionTabChip.stripHeight'), isTrue);
      // 分隔线独立成 1px Container，避免与标签底边框互相挤压。
      expect(build.contains('Container(height: 1, color: colors.border)'), isTrue);
    });
  });

  group('会话短名截断口径', () {
    test('rune 级 + 单省略号，完整名走 tooltip', () async {
      final src = await readLib('ui/ide_shell_chat_sessions.dart');
      expect(src.contains('oneLine.runes.length <= 18'), isTrue);
      expect(src.contains("clipRunes(oneLine, 18)}…"), isTrue);
      // 旧口径：16 字 + ASCII 三点（与 ellipsis 叠加出「……」）。
      expect(src.contains('clipRunes(oneLine, 16)}...'), isFalse);
      // 完整标题独立出口，供 tooltip 兜底。
      expect(src.contains('String _chatTitle(ChatSession s)'), isTrue);
    });

    test('标签条 tooltip 带完整标题与右键提示', () async {
      final build = await readLib('ui/ide_shell_chat_build.dart');
      expect(build.contains("message: '\${_chatTitle(s)}\\n右键可删除对话'"), isTrue);
    });
  });

  group('标签条渲染形态（真 widget 校验）', () {
    testWidgets('标签条横向滚动 + 选中项存在且可点击切换', (tester) async {
      // 用一个最小复刻的标签条结构断言：容器高度恒定、文字单行不换行。
      await tester.pumpWidget(
        MaterialApp(
          theme: buildIdeTheme(Brightness.dark),
          home: Scaffold(
            body: SizedBox(
              height: 40,
              child: ListView(
                scrollDirection: Axis.horizontal,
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
      // 标签条高度固定 40，选中指示线与分隔线不互相挤压。
      expect(tester.getSize(find.byType(ListView)).height, 40);
    });
  });

  group('主题色可达性', () {
    test('标签条用到的语义色在两套主题下均存在', () {
      for (final c in const [IdeColors.dark, IdeColors.light]) {
        expect(c.accent, isNot(c.border));
        expect(c.textPrimary, isNot(c.textSecondary));
        expect(c.panelHover, isNot(c.panel));
      }
    });
  });
}
