import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/ide_shell.dart';
import 'package:my_ide/workspace/workspace_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'support/safe_delete.dart';

/// H12 跨文件查找（Zed 1.10/1.11 口径）：结果按文件分组折叠 +
/// 重开面板带入上次查询词与过滤条件（进程内记忆）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> pumpUntil(
    WidgetTester tester,
    bool Function() condition, {
    int maxMs = 8000,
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

  Widget host(Widget child) => MaterialApp(
    theme: buildIdeTheme(Brightness.dark),
    home: ThemeScope(
      controller: ThemeController(),
      child: Scaffold(body: child),
    ),
  );

  setUp(() {
    // 用例间隔离：上一用例的记忆查询不得泄漏到下一用例。
    SearchPanel.resetMemoryForTest();
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('H12 搜索结果按文件分组渲染，点组头折叠/再展开', (tester) async {
    final dir = await tester.runAsync(
      () => Directory.systemTemp.createTemp('h12_group_'),
    );
    addTearDown(() {
      if (dir!.existsSync()) {
        safeDeleteDirSync(dir);
      }
    });
    Directory('${dir!.path}/lib').createSync(recursive: true);
    File('${dir.path}/lib/a.dart').writeAsStringSync(
      'needle alpha\nplain line\nneedle beta\n',
    );
    File('${dir.path}/lib/b.dart').writeAsStringSync('needle gamma\n');

    final ws = WorkspaceController();
    addTearDown(ws.dispose);
    await tester.runAsync(() => ws.openFolder(dir.path));

    await tester.pumpWidget(host(SearchPanel(workspace: ws)));
    await tester.enterText(find.byType(TextField), 'needle');
    // 输入走 280ms debounce：推进假时钟触发搜索，再用 runAsync 窗口
    // 等搜索 isolate 完成。
    await tester.pump(const Duration(milliseconds: 300));
    await pumpUntil(tester, () => find.text('lib/a.dart').evaluate().isNotEmpty);

    // 分组渲染：两个文件各一组，命中行文本在组内。
    expect(find.text('lib/a.dart'), findsOneWidget);
    expect(find.text('lib/b.dart'), findsOneWidget);
    expect(find.textContaining('needle alpha'), findsOneWidget);
    expect(find.textContaining('needle beta'), findsOneWidget);
    expect(find.textContaining('needle gamma'), findsOneWidget);

    // 折叠 a.dart 组：组内命中行隐藏，b.dart 组不受影响。
    await tester.tap(find.text('lib/a.dart'));
    await tester.pump();
    expect(find.textContaining('needle alpha'), findsNothing);
    expect(find.textContaining('needle beta'), findsNothing);
    expect(find.textContaining('needle gamma'), findsOneWidget);

    // 再展开：命中行回来（状态归属组自身，不串组）。
    await tester.tap(find.text('lib/a.dart'));
    await tester.pump();
    expect(find.textContaining('needle alpha'), findsOneWidget);
    expect(find.textContaining('needle beta'), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 400));
  });

  testWidgets('H12 重开面板带入上次查询词与过滤开关并自动重搜', (tester) async {
    final dir = await tester.runAsync(
      () => Directory.systemTemp.createTemp('h12_memory_'),
    );
    addTearDown(() {
      if (dir!.existsSync()) {
        safeDeleteDirSync(dir);
      }
    });
    File('${dir!.path}/mem.txt').writeAsStringSync('FooBar one\nfoobar two\n');

    final ws = WorkspaceController();
    addTearDown(ws.dispose);
    await tester.runAsync(() => ws.openFolder(dir.path));

    await tester.pumpWidget(host(SearchPanel(workspace: ws)));
    await tester.enterText(find.byType(TextField), 'FooBar');
    // 打开「区分大小写」：记忆开关随查询一并恢复。
    await tester.tap(find.byTooltip('区分大小写'));
    await pumpUntil(tester, () => find.textContaining('FooBar one').evaluate().isNotEmpty);

    // 大小写敏感：只命中 'FooBar one'，'foobar two' 不出现。
    expect(find.textContaining('foobar two'), findsNothing);

    // 重开面板（卸载重建）——查询词与开关应原样带回。
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(host(SearchPanel(workspace: ws)));

    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.controller?.text, 'FooBar', reason: '重开必须带入上次查询词');
    final colors = buildIdeTheme(Brightness.dark).extension<IdeColors>()!;
    final toggle = tester.widget<Container>(
      find.ancestor(of: find.text('Aa'), matching: find.byType(Container)).first,
    );
    expect(
      (toggle.decoration! as BoxDecoration).border!.top.color,
      colors.accent,
      reason: '重开后「区分大小写」开关应保持选中态',
    );

    // 非空查询自动重搜（initState postFrame），且按记忆的开关执行。
    await pumpUntil(tester, () => find.textContaining('FooBar one').evaluate().isNotEmpty);
    expect(find.textContaining('foobar two'), findsNothing);

    // 收尾：冲掉输入 debounce 定时器，避免 "Timer is still pending"。
    await tester.pump(const Duration(milliseconds: 400));
  });
}
