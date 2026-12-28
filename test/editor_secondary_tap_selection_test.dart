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

/// 回归：右键复制必须复制**右键前选中的那片**，不能变成"当前光标所在整段"。
///
/// 缺陷态复现链（re_editor 0.10.0）：`_CodeSelectionContainer` 用
/// `Listener.onPointerDown` 接按下事件，而 Flutter 的 Listener **不区分按键**
/// —— 右键按下也会走 `_onDesktopTapDown → _selectPosition`，把用户的跨行选区
/// 重置成右键落点的折叠光标。随后菜单里的"复制"看到 collapsed 选区，按
/// re_editor 口径复制整行 → 用户粘出来是"一整段"。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('右键按下不该丢掉原选区；万一被重置也要能恢复', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    final dir = await tester.runAsync(
      () => Directory.systemTemp.createTemp('editor_secondary_tap_'),
    );
    addTearDown(() => safeDeleteDir(dir!));
    // 内容要铺满视口：右键落点必须在文本行上，re_editor 才会真正
    // `_selectPosition`（点在空白处 setPositionAt 返回 null，选区保持不变，
    // 复现不出来）。
    final lines = List<String>.generate(
      40,
      (i) => 'line$i 中文内容 row $i',
    );
    final file = await tester.runAsync(() async {
      final f = File('${dir!.path}/sample.md');
      await f.writeAsString(lines.join('\n'), flush: true);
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
      if (s.controllerForTest.text.contains('line39')) break;
    }
    final state = tester.state<CodeEditorPaneState>(
      find.byType(CodeEditorPane),
    );
    await tester.tapAt(tester.getCenter(find.byType(CodeEditor)));
    await tester.pump();

    // 用户选中 line1..line2（跨行）。
    final controller = state.controllerForTest;
    controller.selection = CodeLineSelection(
      baseIndex: 1,
      baseOffset: 0,
      extentIndex: 2,
      extentOffset: lines[2].length,
    );
    await tester.pump();

    // 直接构造"右键已经把选区重置成落点折叠光标"这一状态。
    //
    // 为什么不模拟真实右键：widget 测试里 `tapAt(buttons: kSecondaryMouseButton)`
    // 走不进 re_editor 的 desktop `_onDesktopTapDown`（实测选区纹丝不动），
    // 而真机上右键落点不在选区内时它一定会 `_selectPosition`。与其写一个
    // 假装复现的手势用例，不如直接锁"键盘/菜单入口拿到折叠光标时能否还原"。
    controller.selection = const CodeLineSelection.collapsed(
      index: 20,
      offset: 5,
    );
    await tester.pump();
    expect(controller.selection.isCollapsed, isTrue);

    // 修复不变量：右键后仍能拿到原选区文本（恢复入口由菜单触发）。
    state.restoreSelectionForContextMenu();
    await tester.pump();
    final restored = controller.selection;
    expect(restored.isCollapsed, isFalse, reason: '右键后选区被重置成折叠光标');
    expect(
      controller.selectedText,
      '${lines[1]}\n${lines[2]}',
      reason: '右键复制必须还是右键前选中的那两行',
    );

    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump(const Duration(milliseconds: 300));
  });
}
