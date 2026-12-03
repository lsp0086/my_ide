import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/code_editor.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 2026-12-03 编辑器查找/替换条完整可用性回归（用户反馈：
/// "搜索栏关不掉 / 没有快捷键唤起 / 默认启用 / 替换两个输入框切不回来"）。
/// 根因：re_editor 的 findBuilder 返回值常驻渲染，查找条永远挂在编辑器
/// 顶部；且其 findMode() 的 copyWith 不透传 replaceMode，切替换后无路可回。
/// 修复口径：关闭态整条隐藏、前置 chevron toggleMode 切回、Aa/.* 开关、
/// Esc 关条、Cmd/Ctrl+F（+Alt 替换）快捷键显式接线。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // 编辑器内联补全服务构造期读设置——与既有编辑器测试同口径预置。
  setUpAll(() async {
    SharedPreferences.setMockInitialValues(const {
      'activeProviderId': 'test-provider',
      'activeModelId': 'test-model',
    });
    await SettingsStore.init();
  });

  Future<void> pumpUntil(
    WidgetTester tester,
    bool Function() condition, {
    int maxMs = 5000,
  }) async {
    var waited = 0;
    while (waited < maxMs) {
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      waited += 50;
      await tester.pump();
      if (condition()) return;
    }
    fail('pumpUntil 条件超时未满足');
  }

  void cleanupDir(Directory dir) {
    dir.delete(recursive: true).then<void>((_) {}, onError: (Object _) {});
  }

  Widget editorApp(String path) => MaterialApp(
    theme: buildIdeTheme(Brightness.dark),
    home: ThemeScope(
      controller: ThemeController(),
      child: Scaffold(body: CodeEditorPane(path: path)),
    ),
  );

  /// 查找输入框（hint '查找'）——查找条可见性的判定锚点。
  Finder findField() => find.byWidgetPredicate(
    (w) => w is TextField && (w.decoration?.hintText ?? '') == '查找',
  );

  /// 替换输入框（hint '替换为'）——替换行展开态的判定锚点。
  Finder replaceField() => find.byWidgetPredicate(
    (w) => w is TextField && (w.decoration?.hintText ?? '') == '替换为',
  );

  /// 命中计数文本（'2' 或 '1/2'，index 初值而定）。
  Finder countText() => find.byWidgetPredicate(
    (w) =>
        w is Text &&
        w.data != null &&
        RegExp(r'^[12](/2)?$').hasMatch(w.data!),
  );

  Future<CodeEditorPaneState> pumpEditor(WidgetTester tester) async {
    final dir = await tester.runAsync(
      () => Directory.systemTemp.createTemp('find_bar_'),
    );
    addTearDown(() => cleanupDir(dir!));
    final file = await tester.runAsync(() async {
      final f = File('${dir!.path}/demo.txt');
      await f.writeAsString('needle one\nplain line\nneedle two\n', flush: true);
      return f;
    });
    await tester.pumpWidget(editorApp(file!.path));
    // 加载完成判定：编辑器行不是普通 Text 组件，改按 controller 行数；
    // 文件 IO 在 runAsync 窗口内完成。
    await pumpUntil(
      tester,
      () =>
          tester
              .state<CodeEditorPaneState>(find.byType(CodeEditorPane))
              .controllerForTest
              .codeLines
              .length >=
          3,
    );
    return tester.state<CodeEditorPaneState>(find.byType(CodeEditorPane));
  }

  /// 收尾：失焦停掉 re_editor 光标闪烁 Timer（编辑器获焦即起 100ms
  /// 周期，不摘除会在测试收尾触发 "Timer is still pending" 断言），
  /// 并 pump 一段让一次性延迟 Timer 跑完。
  Future<void> finish(WidgetTester tester) async {
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump(const Duration(milliseconds: 300));
  }

  /// Aa/.* 开关激活态：label 文本祖先 Container 带 accent 描边即激活。
  bool toggleActive(WidgetTester tester, IdeColors colors, {required String label}) {
    for (final c in tester.widgetList<Container>(
      find.ancestor(of: find.text(label), matching: find.byType(Container)),
    )) {
      final deco = c.decoration;
      if (deco is BoxDecoration && deco.border != null) {
        final top = deco.border!.top.color;
        if (top == colors.accent ||
            top == colors.accent.withValues(alpha: 0.4)) {
          return true;
        }
      }
    }
    return false;
  }

  testWidgets('查找条默认隐藏：打开文件不常驻搜索栏（默认启用回归）', (
    tester,
  ) async {
    await pumpEditor(tester);
    expect(findField(), findsNothing, reason: '关闭态必须整条隐藏，不再"默认启用"挂顶');
    expect(replaceField(), findsNothing);
    await finish(tester);
  });

  testWidgets('工具栏"查找"唤起查找条', (tester) async {
    await pumpEditor(tester);
    await tester.tap(find.byTooltip('查找'));
    await tester.pump();
    expect(findField(), findsOneWidget);
    await finish(tester);
  });

  testWidgets('输入关键词显示命中计数，上一个/下一个可点', (tester) async {
    await pumpEditor(tester);
    await tester.tap(find.byTooltip('查找'));
    await tester.pump();
    await tester.enterText(findField(), 'needle');
    // 结果计算走异步 tasker：轮询到计数渲染（'2' 或 '1/2'）。
    await pumpUntil(tester, () => countText().evaluate().isNotEmpty);
    // 下一个不抛异常、查找条仍在。
    await tester.tap(find.byTooltip('下一个'));
    await tester.pump();
    expect(findField(), findsOneWidget);
    await finish(tester);
  });

  testWidgets('替换展开两个输入框，前置 chevron 可收起切回单输入框', (
    tester,
  ) async {
    await pumpEditor(tester);
    await tester.tap(find.byTooltip('查找'));
    await tester.pump();
    expect(replaceField(), findsNothing);

    // 工具栏"替换"→ 替换行展开（两个输入框）。
    await tester.tap(find.byTooltip('替换'));
    await tester.pump();
    expect(replaceField(), findsOneWidget);

    // 复刻包行为：替换态下再点工具栏"查找"也切不回（findMode 不清
    // replaceMode）——必须由查找条内的 chevron 显式收起。
    await tester.tap(find.byTooltip('查找'));
    await tester.pump();
    expect(replaceField(), findsOneWidget, reason: 'findMode 保留 replaceMode（包行为）');
    await tester.tap(find.byTooltip('收起替换'));
    await tester.pump();
    expect(replaceField(), findsNothing, reason: 'chevron toggleMode 必须把替换行收回去');
    expect(findField(), findsOneWidget, reason: '查找输入框仍在');

    // 收起后再展开（可逆）。
    await tester.tap(find.byTooltip('展开替换'));
    await tester.pump();
    expect(replaceField(), findsOneWidget);
    await finish(tester);
  });

  testWidgets('X 关闭后查找条隐藏', (tester) async {
    await pumpEditor(tester);
    await tester.tap(find.byTooltip('查找'));
    await tester.pump();
    expect(findField(), findsOneWidget);
    await tester.tap(find.byTooltip('关闭'));
    await tester.pump();
    expect(findField(), findsNothing, reason: 'X 必须真正关掉查找条');
    await finish(tester);
  });

  testWidgets('Esc 关条：焦点在查找输入框内也生效', (tester) async {
    await pumpEditor(tester);
    await tester.tap(find.byTooltip('查找'));
    await tester.pump();
    expect(findField(), findsOneWidget);
    // 焦点此时在查找输入框（findMode 会 requestFocus）——编辑器的 Esc
    // 快捷键够不着，必须由查找条自身消费。
    expect(
      tester.widget<TextField>(findField()).focusNode?.hasFocus,
      isTrue,
    );
    await tester.sendKeyDownEvent(LogicalKeyboardKey.escape);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(findField(), findsNothing, reason: 'Esc 必须关掉查找条');
    await finish(tester);
  });

  testWidgets('Cmd/Ctrl+F 快捷键唤起查找条', (tester) async {
    await pumpEditor(tester);
    expect(findField(), findsNothing);
    // 点击编辑区文本 → 编辑器获焦（Cmd+F 走本 pane 的硬件键通道）。
    await tester.tapAt(tester.getCenter(find.byType(CodeEditorPane)));
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.meta);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.meta);
    await tester.pump();
    expect(findField(), findsOneWidget, reason: 'Cmd+F 必须唤起查找条');
    await finish(tester);
  });

  testWidgets('Cmd/Ctrl+Alt+F 直接进替换态', (tester) async {
    await pumpEditor(tester);
    await tester.tapAt(tester.getCenter(find.byType(CodeEditorPane)));
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.meta);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.alt);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.alt);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.meta);
    await tester.pump();
    expect(findField(), findsOneWidget);
    expect(replaceField(), findsOneWidget, reason: '加 Alt 直接展开替换行');
    await finish(tester);
  });

  testWidgets('全部替换：两个 needle 都被替换文本替换', (tester) async {
    final state = await pumpEditor(tester);
    await tester.tap(find.byTooltip('替换'));
    await tester.pump();
    await tester.enterText(findField(), 'needle');
    await tester.enterText(replaceField(), 'pin');
    // 等异步结果就绪再替换：replaceAllMatches 对 dirty/空 result 是 no-op。
    await pumpUntil(tester, () => countText().evaluate().isNotEmpty);
    await tester.tap(find.byTooltip('全部替换'));
    // 替换后缓冲异步更新：轮询到 controller 文本变化。
    await pumpUntil(
      tester,
      () => state.controllerForTest.text.contains('pin two'),
    );
    expect(state.controllerForTest.text, contains('pin one'));
    expect(state.controllerForTest.text, isNot(contains('needle')));
    await finish(tester);
  });

  testWidgets('Aa/.* 开关：激活态显式可见且 points 进 option（搜索管线仍可用）', (
    tester,
  ) async {
    final colors = buildIdeTheme(Brightness.dark).extension<IdeColors>()!;
    await pumpEditor(tester);
    await tester.tap(find.byTooltip('查找'));
    await tester.pump();
    // 默认不区分大小写：查询 'NEEDLE' 仍命中文件里的小写 needle。
    await tester.enterText(findField(), 'NEEDLE');
    await pumpUntil(tester, () => countText().evaluate().isNotEmpty);

    // Aa 未激活：无 accent 描边。
    expect(toggleActive(tester, colors, label: 'Aa'), isFalse);
    // 点 Aa → 激活（accent 描边高亮），tooltip 说明语义。
    await tester.tap(find.text('Aa'));
    await tester.pump();
    expect(toggleActive(tester, colors, label: 'Aa'), isTrue,
        reason: 'Aa 激活态必须可见（否则用户不知道开关开着）');
    // 激活后换非零结果查询：搜索管线仍正常出计数（开关没把搜索弄死）。
    await tester.enterText(findField(), 'needle');
    await pumpUntil(tester, () => countText().evaluate().isNotEmpty);
    expect(toggleActive(tester, colors, label: 'Aa'), isTrue,
        reason: '查询变化不得重置开关态');
    // .* 正则开关同样可激活。
    await tester.tap(find.text('.*'));
    await tester.pump();
    expect(toggleActive(tester, colors, label: '.*'), isTrue);
    // 再点关闭 Aa：描边消失（可逆）。
    await tester.tap(find.text('Aa'));
    await tester.pump();
    expect(toggleActive(tester, colors, label: 'Aa'), isFalse);
    await finish(tester);
  });
}