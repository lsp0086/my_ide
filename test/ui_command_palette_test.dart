import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/ui/command_palette.dart';

/// A25 测试覆盖缺口补齐：CommandPalette widget 回归——键盘全流程
/// （↑↓ 移动选中 / Enter 执行 / Esc 关闭）、无匹配空态、遮罩点击关闭。

Widget _wrap(Widget child) => MaterialApp(
      theme: buildIdeTheme(Brightness.dark),
      home: Scaffold(body: Center(child: child)),
    );

void main() {
  testWidgets('键盘全流程：↓↑ 移选中、Enter 执行、Esc 关闭', (tester) async {
    final ran = <String>[];
    var closed = 0;
    await tester.pumpWidget(
      _wrap(
        CommandPalette(
          onRun: ran.add,
          onClose: () => closed++,
        ),
      ),
    );
    await tester.pump();

    // 默认选中第一条（全局搜索为第二项，先 ↓ 一次再 Enter）。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(ran, ['panel:search'],
        reason: '↓ 后 Enter 执行第二项（全局搜索）');
    expect(closed, 0, reason: 'Enter 不关闭面板');

    // ↑ 回到第一项后 Enter。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(ran, ['panel:search', 'panel:explorer']);

    // Esc 关闭。
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(closed, 1);
  });

  testWidgets('过滤输入后 Enter 执行首个匹配；无匹配显示空态', (tester) async {
    final ran = <String>[];
    await tester.pumpWidget(
      _wrap(CommandPalette(onRun: ran.add, onClose: () {})),
    );
    await tester.pump();
    await tester.enterText(find.byType(TextField), '统计');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(ran, hasLength(1));
    expect(
      kCommandPaletteActions
          .firstWhere((a) => a.title.contains('统计'))
          .id,
      ran.first,
      reason: 'Enter 执行过滤后的首个匹配',
    );

    // 无匹配空态。
    await tester.enterText(find.byType(TextField), 'zzz不存在的命令xyz');
    await tester.pump();
    expect(find.text('无匹配命令'), findsOneWidget,
        reason: '空态应显式呈现而非空白列表');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(ran, hasLength(1), reason: '空匹配 Enter 不执行任何命令');
  });

  testWidgets('遮罩点击关闭，弹层内部点击不关闭', (tester) async {
    var closed = 0;
    await tester.pumpWidget(
      _wrap(CommandPalette(onRun: (_) {}, onClose: () => closed++)),
    );
    await tester.pump();
    // 点击弹层内部（搜索框区域）不关闭。
    await tester.tap(find.byType(TextField), warnIfMissed: false);
    await tester.pump();
    expect(closed, 0);
    // 点击屏幕角落（遮罩）关闭。
    await tester.tapAt(const Offset(5, 5));
    await tester.pump();
    expect(closed, 1);
  });
}
