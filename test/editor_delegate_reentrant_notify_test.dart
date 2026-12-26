import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/code_editor.dart';
import 'package:my_ide/workspace/workspace_controller.dart';
import 'package:re_editor/re_editor.dart' show CodeEditor;
import 'package:shared_preferences/shared_preferences.dart';

/// 回归：re_editor `CodeEditor.initState` 在 build 挂载子树阶段重挂 editing
/// delegate，delegate setter 会无条件 `notifyListeners()` 并转发给真实
/// controller，但不替换 value 对象。该强制通知同步重入 `CodeEditorPaneState
/// ._onChanged`，在 build 期触发 setState / InheritedNotifier.markNeedsBuild
/// （crash.log 17:24 的 setState()/markNeedsBuild during build）。
///
/// 修复口径：_onChanged 用 value 对象身份（identical）过滤“不换 value 的强制/
/// 重复通知”。真实首载 `controller.text=` 产生新 value（handled），CodeEditor
/// 挂载帧的 delegate 强制通知身份未变（skipped），全程 takeException 为 null。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('delegate 重绑的 build 期强制 notify 被身份过滤拦截且不崩', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();

    final dir = await tester.runAsync(
      () => Directory.systemTemp.createTemp('editor_reentrant_'),
    );
    addTearDown(() {
      dir!.delete(recursive: true).then((_) {}, onError: (_) {});
    });

    final file = await tester.runAsync(() async {
      final f = File('${dir!.path}/sample.dart');
      await f.writeAsString(
        'void main() {\n  print("reentrant");\n}\n',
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

    // 等首载完成：_load 读盘后 controller.text 被赋值（新 value，帧间），
    // 随后 _loading=false 重建并真正挂载 re_editor CodeEditor（delegate
    // initState 的强制 notify 就发生在这一挂载帧）。
    CodeEditorPaneState? state;
    var waited = 0;
    while (waited < 5000) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      waited += 50;
      await tester.pump();
      final s = tester.state<CodeEditorPaneState>(
        find.byType(CodeEditorPane),
      );
      if (s.controllerForTest.text.contains('reentrant')) {
        state = s;
        break;
      }
    }
    // 再补几帧，确保 loading→loaded 重建与 CodeEditor 子 State.initState 完成。
    for (var i = 0; i < 5; i++) {
      await tester.pump();
    }
    state ??= tester.state<CodeEditorPaneState>(find.byType(CodeEditorPane));

    expect(find.byType(CodeEditor), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 真实首载文本赋值是新 value 对象，必须被当作有效变更处理。
    expect(
      state.controllerNotifyHandledForTest,
      greaterThanOrEqualTo(1),
      reason: '首载 controller.text= 应产生新 value 并被 _onChanged 处理',
    );
    // CodeEditor 子 State.initState 重挂 delegate 时的同身份强制 notify，必须在
    // _onChanged 入口被识别为伪通知并跳过，而不是 build 期重入 setState/setDirty。
    expect(
      state.controllerNotifySkippedForTest,
      greaterThanOrEqualTo(1),
      reason: 're_editor CodeEditor.initState 的 delegate 强制 notify 应被身份过滤跳过',
    );

    // 跳过伪通知不得污染脏态：干净文件加载完成后 isDirty 仍为 false。
    expect(state.isDirty, isFalse);
    expect(tester.takeException(), isNull);
  });
}
