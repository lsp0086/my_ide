import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/code_editor.dart';
import 'package:my_ide/workspace/workspace_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 回归：真实应用树存在 WorkspaceScope 时，CodeEditorPane 首载不得在
/// initState 内访问 InheritedWidget（否则抛依赖断言、异常被 _load 捕获后
/// 编辑器进入错误态，表现为"无法读取文件"/编辑区空白）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('WorkspaceScope 下首载可读文件且不抛依赖断言', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    final dir = await tester.runAsync(
      () => Directory.systemTemp.createTemp('editor_scope_init_'),
    );
    addTearDown(
      () => dir!.delete(recursive: true).then((_) {}, onError: (_) {}),
    );
    final file = await tester.runAsync(() async {
      final f = File('${dir!.path}/sample.dart');
      await f.writeAsString(
        'void main() {\n  print("scope-init-ok");\n}\n',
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
      final state = tester.state<CodeEditorPaneState>(
        find.byType(CodeEditorPane),
      );
      if (state.controllerForTest.text.contains('scope-init-ok')) break;
    }

    final state = tester.state<CodeEditorPaneState>(
      find.byType(CodeEditorPane),
    );
    expect(state.controllerForTest.text, contains('scope-init-ok'));
    expect(state.isDirty, isFalse);
    expect(tester.takeException(), isNull);

    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump(const Duration(milliseconds: 300));
  });
}
