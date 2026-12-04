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
        w is Text && w.data != null && RegExp(r'^[12](/2)?$').hasMatch(w.data!),
  );

  Future<CodeEditorPaneState> pumpEditor(WidgetTester tester) async {
    final dir = await tester.runAsync(
      () => Directory.systemTemp.createTemp('find_bar_'),
    );
    addTearDown(() => cleanupDir(dir!));
    final file = await tester.runAsync(() async {
      final f = File('${dir!.path}/demo.txt');
      await f.writeAsString(
        'needle one\nplain line\nneedle two\n',
        flush: true,
      );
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
  bool toggleActive(
    WidgetTester tester,
    IdeColors colors, {
    required String label,
  }) {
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

  testWidgets('查找条默认隐藏：打开文件不常驻搜索栏（默认启用回归）', (tester) async {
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

  testWidgets('替换展开两个输入框，前置 chevron 可收起切回单输入框', (tester) async {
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
    expect(
      replaceField(),
      findsOneWidget,
      reason: 'findMode 保留 replaceMode（包行为）',
    );
    await tester.tap(find.byTooltip('收起替换'));
    await tester.pump();
    expect(
      replaceField(),
      findsNothing,
      reason: 'chevron toggleMode 必须把替换行收回去',
    );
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
    expect(tester.widget<TextField>(findField()).focusNode?.hasFocus, isTrue);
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

  testWidgets('Cmd/Ctrl+F 直接唤起查找条：树里点开文件后无需先点编辑器聚焦', (tester) async {
    // 2026-12-04 用户路径：文件树点开文件（编辑器未获焦）→直接按 Cmd+F。
    // 此前 _onHardwareKey 的焦点守卫（!_focusNode.hasFocus 即放行）把
    // 快捷键挡死，实测 0 弹出。
    await pumpEditor(tester);
    expect(findField(), findsNothing);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.meta);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.meta);
    await tester.pump();
    expect(findField(), findsOneWidget, reason: '编辑器未获焦时 Cmd+F 也必须弹出');
    expect(
      tester.widget<TextField>(findField()).focusNode?.hasFocus,
      isTrue,
      reason: '弹出后焦点必须落在查找输入框（否则键盘输入无处可去）',
    );
    await finish(tester);
  });

  testWidgets('焦点在别的文本框（聊天输入等）时 Cmd+F 不抢焦点不弹查找条', (tester) async {
    // 快捷键放开焦点守卫后须防串：焦点在聊天输入/设置/命令面板等
    // EditableText 内时不抢占（primaryFocus 祖先链含 EditableText 即放行）。
    final dir = await tester.runAsync(
      () => Directory.systemTemp.createTemp('find_bar_guard_'),
    );
    addTearDown(() => cleanupDir(dir!));
    final file = await tester.runAsync(() async {
      final f = File('${dir!.path}/demo.txt');
      await f.writeAsString(
        'needle one\nplain line\nneedle two\n',
        flush: true,
      );
      return f;
    });
    final otherField = FocusNode();
    addTearDown(otherField.dispose);
    // 编辑器与“聊天输入”式文本框同屏共存，焦点在文本框。
    await tester.pumpWidget(
      MaterialApp(
        theme: buildIdeTheme(Brightness.dark),
        home: ThemeScope(
          controller: ThemeController(),
          child: Scaffold(
            body: Column(
              children: [
                TextField(focusNode: otherField),
                Expanded(child: CodeEditorPane(path: file!.path)),
              ],
            ),
          ),
        ),
      ),
    );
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
    otherField.requestFocus();
    await tester.pump();
    expect(otherField.hasFocus, isTrue);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.meta);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.meta);
    await tester.pump();
    expect(findField(), findsNothing, reason: '文本框聚焦时不得弹出查找条抢焦点');
    expect(otherField.hasFocus, isTrue, reason: '原输入框焦点必须保留');
    await finish(tester);
  });

  testWidgets('查找条是编辑器面板第二行贴顶输入条，不再竖直居中/不覆盖编辑器', (tester) async {
    // 2026-12-04 用户反馈"弹出位置不对/全页面竖直居中"。根因：查找条经
    // re_editor findBuilder 进 CodeEditor 内部 Stack 后被拉成整编辑器高
    // （1200x752）、不透明底盖住代码、内容行 741 高导致输入框居中在页面
    // 中部。修复后为面板 Column 第二行：高度贴合内容、位于工具栏行正下方。
    await pumpEditor(tester);
    await tester.tap(find.byTooltip('查找'));
    await tester.pump();
    expect(findField(), findsOneWidget);
    final bar = tester.getRect(findField());
    final pane = tester.getRect(find.byType(CodeEditorPane));
    final screen = tester.getRect(find.byType(Scaffold));
    expect(bar.height, lessThanOrEqualTo(50), reason: '查找条高度必须贴合内容');
    expect(
      bar.top - pane.top,
      lessThan(120),
      reason: '查找条必须贴在编辑器面板顶部（工具栏行之下的第二行）',
    );
    // 不再竖直居中：条中心与页面中心的偏差应远大于旧实现的 23.5px（居中）。
    expect(
      (bar.center.dy - screen.center.dy).abs(),
      greaterThan(120),
      reason: '查找条不得再出现在页面竖直中部',
    );
    // 不覆盖编辑器：查找条底缘之下编辑器内容仍在（CodeEditor 顶部在条下方）。
    final reEditor = find.byWidgetPredicate(
      (w) => w.runtimeType.toString() == 'CodeEditor',
    );
    final editorRect = tester.getRect(reEditor.first);
    expect(
      bar.bottom,
      lessThanOrEqualTo(editorRect.top + 1),
      reason: '查找条不得遮挡编辑器内容区',
    );
    await finish(tester);
  });

  testWidgets('替换态：「替换为」与查找框同左缘、同右缘、同宽、同高', (tester) async {
    // 2026-12-04 用户反馈"替换输入框应换一行，不要和查找框并在一起占
    // 一部分——不美观也不方便看长输入"。二次迭代起了第二行；三次迭代
    // （用户截图反馈"替换框开头和长度和搜索未对齐，高度似乎也不一样"）
    // 重构为三列结构：chevron 列 | 输入列 | 尾部控件列——两个输入框
    // 同左缘（chevron 列宽+6）、同右缘（条宽-尾部列宽-6）、同宽、
    // 同高（30px 行内居中）。回归锚点：几何四向而非仅存在性。
    await pumpEditor(tester);
    await tester.tap(find.byTooltip('替换'));
    await tester.pump();
    expect(findField(), findsOneWidget);
    expect(replaceField(), findsOneWidget);
    final findRect = tester.getRect(findField());
    final replaceRect = tester.getRect(replaceField());
    final pane = tester.getRect(find.byType(CodeEditorPane));
    // 分居两行：替换框整体落在查找框下方（垂直不重叠）。
    expect(
      replaceRect.top,
      greaterThanOrEqualTo(findRect.bottom - 1),
      reason: '替换输入框必须在查找框下方另起一行，而不是并排',
    );
    // 同左缘：两框同列起排，左缘 = chevron 列实宽 + 6（旧写死替身常量
    // 按错测的 40px 取值，实测替换框左缘偏移 14px）。
    expect(
      (replaceRect.left - findRect.left).abs(),
      lessThanOrEqualTo(1),
      reason: '替换框左缘须与查找框左缘严格对齐',
    );
    // 同右缘：尾部控件列两行共享同一列宽（旧实现第二行按钮少，替换框
    // 比查找框长 ~280px）。
    expect(
      (replaceRect.right - findRect.right).abs(),
      lessThanOrEqualTo(1),
      reason: '替换框右缘须与查找框右缘严格对齐',
    );
    // 同宽同高：同一输入列、同一 30px 行高节奏。
    expect(
      (replaceRect.width - findRect.width).abs(),
      lessThanOrEqualTo(1),
      reason: '替换框须与查找框等宽',
    );
    expect(
      (replaceRect.height - findRect.height).abs(),
      lessThanOrEqualTo(1),
      reason: '替换框须与查找框等高（用户反馈高度看着不一样）',
    );
    // 占条宽大部分：不再挤在 130 窄槽，也不被尾部控件簇五平分压成半行
    // （旧实现 Flexible 默认 flex 1 与 Expanded 五五分，截图实测半行宽）。
    expect(
      replaceRect.width,
      greaterThan(pane.width * 0.6),
      reason: '输入框须占满输入列（条宽-尾部控件列），不得只拿半行',
    );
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

  testWidgets('Aa/.* 开关：激活态显式可见且 points 进 option（搜索管线仍可用）', (tester) async {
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
    expect(
      toggleActive(tester, colors, label: 'Aa'),
      isTrue,
      reason: 'Aa 激活态必须可见（否则用户不知道开关开着）',
    );
    // 激活后换非零结果查询：搜索管线仍正常出计数（开关没把搜索弄死）。
    await tester.enterText(findField(), 'needle');
    await pumpUntil(tester, () => countText().evaluate().isNotEmpty);
    expect(
      toggleActive(tester, colors, label: 'Aa'),
      isTrue,
      reason: '查询变化不得重置开关态',
    );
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
