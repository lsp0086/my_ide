// Markdown 面包屑章节跳转回归：
// - `mdHeadings` 抽全文 ATX 标题，代码围栏内的 `# 注释` 不算标题；
// - `jumpToHeadingLine` 把光标折叠到目标行行首（不选内容）；
// - 跳转后 `mdHeadingAtCursor` 与目标标题一致（面包屑末段跟随光标）。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ui/code_editor.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/workspace/workspace_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _md = '''
# 一级标题
正文。

## 二级标题
```bash
# 这是围栏内的 shell 注释，不是标题
echo hi
```

### 三级标题
结尾。
''';

Future<CodeEditorPaneState> _mount(WidgetTester tester, String path) async {
  final workspace = WorkspaceController();
  addTearDown(workspace.dispose);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildIdeTheme(Brightness.dark),
      home: ThemeScope(
        controller: ThemeController(),
        child: WorkspaceScope(
          controller: workspace,
          child: Scaffold(body: CodeEditorPane(path: path)),
        ),
      ),
    ),
  );
  // 等首载读盘完成（_loading 结束、controller 有首次内容）。
  var waited = 0;
  while (waited < 5000) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    waited += 50;
    await tester.pump();
    final s = tester.state<CodeEditorPaneState>(find.byType(CodeEditorPane));
    if (s.controllerForTest.text.contains('结尾')) return s;
  }
  fail('编辑器未在 5s 内加载出测试内容');
}


/// 收尾：卸载整棵树让编辑器光标闪烁等定时器随 dispose 停掉，
/// 否则测试结束时报 "A Timer is still pending even after the widget tree
/// was disposed"。
Future<void> _unmount(WidgetTester tester) async {
  // 顺序要紧：先失焦并推一帧，光标闪烁定时器才会停；此时再卸载树，
  // 否则要么残留 pending timer，要么在 dispose 后仍被 notify（两个都会红）。
  FocusManager.instance.primaryFocus?.unfocus();
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 600));
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  testWidgets('mdHeadings 抽出 ATX 标题且跳过代码围栏', (tester) async {
    final dir = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('md_headings_'),
    ))!;
    addTearDown(() => dir.delete(recursive: true).then((_) {}, onError: (_) {}));
    final file = await tester.runAsync(() async {
      final f = File('${dir.path}/章节.md');
      await f.writeAsString(_md, flush: true);
      return f;
    });

    final state = await _mount(tester, file!.path);
    final headings = state.mdHeadings;
    expect(headings.map((e) => e.text).toList(), [
      '# 一级标题',
      '## 二级标题',
      '### 三级标题',
    ]);
    expect(headings.map((e) => e.level).toList(), [1, 2, 3]);
    expect(headings.first.line, 0);
    // 围栏内的 `# 这是围栏内的 shell 注释` 不得进标题列表。
    expect(
      headings.any((h) => h.text.contains('shell 注释')),
      isFalse,
      reason: '代码围栏内的井号行不是 Markdown 标题',
    );
    // 行号列必须是升序且与文本里的真实行一致（供跳转定位）。
    final lines = state.controllerForTest.text.split('\n');
    for (final h in headings) {
      expect(lines[h.line].trim(), h.text);
    }
    await _unmount(tester);
  });

  testWidgets('jumpToHeadingLine 把光标折叠到目标行行首', (tester) async {
    final dir = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('md_jump_'),
    ))!;
    addTearDown(() => dir.delete(recursive: true).then((_) {}, onError: (_) {}));
    final file = await tester.runAsync(() async {
      final f = File('${dir.path}/章节.md');
      await f.writeAsString(_md, flush: true);
      return f;
    });

    final state = await _mount(tester, file!.path);
    final target = state.mdHeadings.last;
    state.jumpToHeadingLine(target.line);
    await tester.pump();
    final sel = state.controllerForTest.selection;
    expect(sel.extentIndex, target.line, reason: '光标落在目标标题行');
    expect(sel.extentOffset, 0, reason: '落在行首而非选中整行');
    expect(sel.baseIndex, target.line);
    expect(sel.baseOffset, 0);
    await _unmount(tester);
  });

  testWidgets('跳转后面包屑末段与目标章节一致', (tester) async {
    final dir = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('md_crumb_'),
    ))!;
    addTearDown(() => dir.delete(recursive: true).then((_) {}, onError: (_) {}));
    final file = await tester.runAsync(() async {
      final f = File('${dir.path}/章节.md');
      await f.writeAsString(_md, flush: true);
      return f;
    });

    final state = await _mount(tester, file!.path);
    // 从文末（结尾正文）出发：末段应回落到最近的 `### 三级标题`。
    state.jumpToHeadingLine(state.controllerForTest.codeLines.length - 1);
    await tester.pump();
    expect(state.mdHeadingAtCursor, '### 三级标题');
    // 跳到二级节：末段跟随。
    final h2 = state.mdHeadings[1];
    state.jumpToHeadingLine(h2.line);
    await tester.pump();
    expect(state.mdHeadingAtCursor, '## 二级标题');
    await _unmount(tester);
  });
}
