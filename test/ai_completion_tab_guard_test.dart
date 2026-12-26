// R-COMPLETE-STALE：AI 补全「Tab 输入」可靠性回归。
// 覆盖三件事：
// a) 文本变化后旧建议必须立即作废（此前 return 掉，建议滞留且不再请求）；
// b) 建议与光标锚点对不上时 Tab 不写入（宁可不出，不能插错字）；
// c) 锚点一致时 Tab 照常接受，不会因新校验误伤。
// 另有 ⌘⇧K / ⌘⇧L 的行级编辑与命令面板新条目断言。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/code_editor.dart';
import 'package:re_editor/re_editor.dart';
import 'package:my_ide/ui/command_palette.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _code = 'int add(int a, int b) {\n  return a + b;\n}\n';

Future<void> initSettings() async {
  // 全默认：不启用任何补全链路，注入式建议不依赖开关、也不会发请求。
  SharedPreferences.setMockInitialValues(<String, Object>{});
  await SettingsStore.init();
}

Future<(Directory, File)> _makeFile(WidgetTester tester) async {
  final dir = await tester.runAsync(
    () => Directory.systemTemp.createTemp('r_stale_'),
  );
  final f = File('${dir!.path}/a.dart');
  await tester.runAsync(() async {
    await f.create(recursive: true);
    await f.writeAsString(_code, flush: true);
  });
  return (dir, f);
}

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
  fail('等待条件超时');
}

Future<CodeEditorPaneState> pumpLoadedEditor(
  WidgetTester tester,
  File file,
) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildIdeTheme(Brightness.dark),
      home: ThemeScope(
        controller: ThemeController(),
        child: Scaffold(body: CodeEditorPane(path: file.path)),
      ),
    ),
  );
  final pane = find.byType(CodeEditorPane);
  await pumpUntil(
    tester,
    () =>
        tester.stateList<CodeEditorPaneState>(pane).isNotEmpty &&
        tester
                .state<CodeEditorPaneState>(pane)
                .controllerForTest
                .codeLines
                .length >=
            3,
  );
  return tester.state<CodeEditorPaneState>(pane);
}

Future<void> settleEditor(WidgetTester tester) async {
  FocusManager.instance.primaryFocus?.unfocus();
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('补全建议失效回收', () {
    testWidgets('文本变化后旧建议立即作废（不再滞留 ghost）', (tester) async {
      await initSettings();
      final (dir, file) = await _makeFile(tester);
      addTearDown(() => dir.delete(recursive: true).catchError((_) => dir));

      final state = await pumpLoadedEditor(tester, file);
      state.focusEditorForTest();
      await tester.pump();
      state.setInlineSuggestionForTest('  return a + b;');
      await tester.pump();
      expect(state.hasInlineSuggestionForTest, isTrue);

      // 用户继续输入 → 建议基于旧上下文，必须立刻作废（修复前会滞留）。
      state.controllerForTest.replaceSelection('X');
      await tester.pump();
      expect(
        state.hasInlineSuggestionForTest,
        isFalse,
        reason: '文本变化后旧建议必须作废，否则 Tab 会插入按旧上下文生成的文本',
      );
      await settleEditor(tester);
    });

    testWidgets('锚点对不上时 Tab 不写入，且不报错', (tester) async {
      await initSettings();
      final (dir, file) = await _makeFile(tester);
      addTearDown(() => dir.delete(recursive: true).catchError((_) => dir));

      final state = await pumpLoadedEditor(tester, file);
      state.focusEditorForTest();
      await tester.pump();
      state.setInlineSuggestionForTest('  return a + b;');
      await tester.pump();
      final before = state.controllerForTest.text;

      // 光标挪到第 2 行行首：建议锚点在 (0,0)，此时 Tab 不能插入。
      state.controllerForTest.selection = const CodeLineSelection(
        baseIndex: 1,
        baseOffset: 2,
        extentIndex: 1,
        extentOffset: 2,
      );
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();

      expect(
        state.controllerForTest.text,
        before,
        reason: '锚点失效时 Tab 必须丢弃建议并重新请求，绝不插错内容',
      );
      expect(state.hasInlineSuggestionForTest, isFalse);
      await settleEditor(tester);
    });

    testWidgets('锚点一致时 Tab 照常接受（新校验不误伤）', (tester) async {
      await initSettings();
      final (dir, file) = await _makeFile(tester);
      addTearDown(() => dir.delete(recursive: true).catchError((_) => dir));

      final state = await pumpLoadedEditor(tester, file);
      state.focusEditorForTest();
      await tester.pump();
      state.setInlineSuggestionForTest('  return a + b;');
      await tester.pump();
      final before = state.controllerForTest.text;

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();

      expect(state.controllerForTest.text, '  return a + b;$before');
      expect(state.hasInlineSuggestionForTest, isFalse);
      await settleEditor(tester);
    });
  });

  group('行级编辑（⌘⇧K / ⌘⇧L 的底层入口）', () {
    testWidgets('删除当前行：删中间行后行数减一', (tester) async {
      await initSettings();
      final (dir, file) = await _makeFile(tester);
      addTearDown(() => dir.delete(recursive: true).catchError((_) => dir));

      final state = await pumpLoadedEditor(tester, file);
      state.controllerForTest.selection = const CodeLineSelection(
        baseIndex: 1,
        baseOffset: 4,
        extentIndex: 1,
        extentOffset: 4,
      );
      state.deleteCurrentLine();
      await tester.pump();

      // 文件 4 行（末尾换行 → 空行）：删索引 1 后剩 3 行。
      final lines = state.controllerForTest.codeLines;
      expect(lines.length, 3);
      expect(lines[0].text, 'int add(int a, int b) {');
      expect(lines[1].text, '}');
      await settleEditor(tester);
    });

    testWidgets('删除最后一行：连带上一行行尾，不留空行', (tester) async {
      await initSettings();
      final (dir, file) = await _makeFile(tester);
      addTearDown(() => dir.delete(recursive: true).catchError((_) => dir));

      final state = await pumpLoadedEditor(tester, file);
      // 光标在末尾空行（索引 3，文件末尾换行产生）。
      state.controllerForTest.selection = const CodeLineSelection(
        baseIndex: 3,
        baseOffset: 0,
        extentIndex: 3,
        extentOffset: 0,
      );
      state.deleteCurrentLine();
      await tester.pump();

      // 删末尾空行要连带上一行（'}'）行尾换行，不能留下幻影空行。
      final lines = state.controllerForTest.codeLines;
      expect(lines.length, 3, reason: '删末尾空行应带走上一行行尾换行');
      expect(lines[2].text, '}');
      await settleEditor(tester);
    });

    testWidgets('选中当前行：覆盖整行不含换行', (tester) async {
      await initSettings();
      final (dir, file) = await _makeFile(tester);
      addTearDown(() => dir.delete(recursive: true).catchError((_) => dir));

      final state = await pumpLoadedEditor(tester, file);
      state.controllerForTest.selection = const CodeLineSelection(
        baseIndex: 1,
        baseOffset: 3,
        extentIndex: 1,
        extentOffset: 3,
      );
      state.selectCurrentLine();
      await tester.pump();

      final sel = state.controllerForTest.selection;
      expect(sel.isCollapsed, isFalse);
      expect(sel.baseIndex, 1);
      expect(sel.baseOffset, 0);
      expect(sel.extentIndex, 1);
      expect(sel.extentOffset, '  return a + b;'.length);
      await settleEditor(tester);
    });
  });

  group('命令面板新条目', () {
    test('删除行 / 选中行 / 触发补全三条可检索到', () {
      final ids = kCommandPaletteActions.map((a) => a.id).toList();
      expect(ids, contains('editor:deleteLine'));
      expect(ids, contains('editor:selectLine'));
      expect(ids, contains('editor:triggerCompletion'));
      final hits = filterPaletteActionsForTest(
        kCommandPaletteActions,
        'delete',
      ).map((a) => a.id);
      expect(hits, contains('editor:deleteLine'));
    });
  });
}
