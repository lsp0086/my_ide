import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/code_editor.dart';
import 'package:my_ide/workspace/workspace_controller.dart';
import 'package:re_editor/re_editor.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/safe_delete.dart';

/// 回归：编辑器对所有语言都不得开软换行（含 markdown）。
///
/// 缺陷态：md 曾按 Trae 观感开 `wordWrap: true`。软换行下**一个长段落是一个
/// 逻辑行**、屏幕折成多行，于是任何"整行"语义（右键落点不在选区内 → re_editor
/// 把选区重置成折叠光标 → 复制整行）都会一次性吞掉**整段**；用户看到的高亮
/// 只是视觉一段，复制出来却是整段。同时 ghost/多光标/色块/诊断覆盖层的坐标
/// 都按"固定行高、不软换行"写死，软换行下必然错位。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('打开 md 文件时编辑器 wordWrap 必须为 false', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    final dir = await tester.runAsync(
      () => Directory.systemTemp.createTemp('editor_wordwrap_off_'),
    );
    addTearDown(() => safeDeleteDir(dir!));
    final file = await tester.runAsync(() async {
      final f = File('${dir!.path}/wrap.md');
      await f.writeAsString(
        '${'这是用来测试软换行的中文长段落' * 12}\n第二行\n',
        flush: true,
      );
      return f;
    });
    final workspace = WorkspaceController();
    addTearDown(workspace.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildIdeTheme(Brightness.dark),
        home: ThemeScope(
          controller: ThemeController(),
          child: WorkspaceScope(
            controller: workspace,
            child: Scaffold(body: CodeEditorPane(path: file!.path)),
          ),
        ),
      ),
    );
    var waited = 0;
    while (waited < 5000) {
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      waited += 50;
      await tester.pump();
      final s = tester.state<CodeEditorPaneState>(find.byType(CodeEditorPane));
      if (s.controllerForTest.text.contains('第二行')) break;
    }

    final editor = tester.widget<CodeEditor>(find.byType(CodeEditor));
    expect(
      editor.wordWrap,
      isFalse,
      reason: 'md 也不得软换行：软换行下"整行"= 整段，选中/复制会成片错位',
    );
  });

  test('源码口径：wordWrap 统一 false，且不再按语言判断', () async {
    final src = await File('lib/ui/code_editor.dart').readAsString();
    expect(RegExp(r'wordWrap:\s*false').hasMatch(src), isTrue);
    expect(
      src.contains('wordWrap: isMarkdownLanguage'),
      isFalse,
      reason: 'md 软换行例外已撤销（复制错位根因之一）',
    );
  });
}
