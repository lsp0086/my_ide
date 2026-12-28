import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/code_editor.dart';
import 'package:my_ide/ui/code_editor_menu_edit.dart';
import 'package:my_ide/workspace/workspace_controller.dart';
import 'package:re_editor/re_editor.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/safe_delete.dart';

/// 回归：编辑器多行选区复制必须复制「选中的那几行」，不能错位成别的区域。
///
/// 用户实测：在编辑器里选中一片区域按 ⌘C，粘出来是另一个区域的内容。
/// 走真实链路（re_editor → CodeEditorMenuEditTarget 登记的处理器 →
/// controller.copy() → Clipboard.setData），拦截 Clipboard 通道取实参，
/// 断言与选区文本逐字一致。文本里刻意混入中文、tab、emoji（UTF-16 代理
/// 对）——offset 按 code unit 与按 rune 混用就会在这里错位。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<String?> clipboardWrites;

  setUp(() {
    clipboardWrites = <String?>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') {
            clipboardWrites.add(
              (call.arguments as Map)['text'] as String?,
            );
          }
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  Future<CodeEditorPaneState> openEditor(
    WidgetTester tester,
    Directory dir,
    String content,
  ) async {
    // 真实文件写入必须走 runAsync：testWidgets 的 FakeAsync zone 里
    // 直接 await dart:io 的真实 Future 永远不会完成（会挂到用例超时）。
    final file = await tester.runAsync(() async {
      final f = File('${dir.path}/sample.md');
      await f.writeAsString(content, flush: true);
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
      if (state.controllerForTest.text.contains(content.split('\n').last)) {
        break;
      }
    }
    // 让编辑器真的拿到焦点：原生菜单复制只在编辑器持焦时才会登记处理器。
    await tester.tapAt(tester.getCenter(find.byType(CodeEditor)));
    await tester.pump();
    return tester.state<CodeEditorPaneState>(find.byType(CodeEditorPane));
  }

  testWidgets('跨行选区复制取选区文本（含中文/tab/emoji）', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    final dir = await tester.runAsync(
      () => Directory.systemTemp.createTemp('editor_copy_offset_'),
    );
    addTearDown(() => safeDeleteDir(dir!));
    // 每行都带唯一标记，便于一眼看出"错位到了哪一行"。
    const lines = [
      '# L0 标题 ✅',
      'L1 前缀\tTab 之后的文本',
      'L2 表情 😀🙂 混排',
      'L3 中文段落：复制要包含这一整行',
      'L4 尾部标记 EOL',
      '# L5 不该被选中',
    ];
    final state = await openEditor(tester, dir!, lines.join('\n'));

    // 选中 L1..L3（L1 从 0 开始、L3 到行尾）。
    final controller = state.controllerForTest;
    controller.selection = CodeLineSelection(
      baseIndex: 1,
      baseOffset: 0,
      extentIndex: 3,
      extentOffset: lines[3].length,
    );
    await tester.pump();

    expect(
      CodeEditorMenuEditTarget.current,
      isNotNull,
      reason: '编辑器获焦后必须登记原生菜单处理器，否则 ⌘C 落不到编辑器',
    );
    CodeEditorMenuEditTarget.current!('copy');
    await tester.pump();

    final expected = '${lines[1]}\n${lines[2]}\n${lines[3]}';
    expect(clipboardWrites, isNotEmpty, reason: 'copy 必须真的写剪贴板');
    expect(clipboardWrites.last, expected);
    // 不得把别的行带出来（错位的典型症状）。
    expect(clipboardWrites.last, isNot(contains('L0')));
    expect(clipboardWrites.last, isNot(contains('L4')));

    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump(const Duration(milliseconds: 300));
  });

  testWidgets('单行内部分选区复制只取该片段', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    final dir = await tester.runAsync(
      () => Directory.systemTemp.createTemp('editor_copy_single_'),
    );
    addTearDown(() => safeDeleteDir(dir!));
    const lines = ['AAAA-BBBB-CCCC', 'DDDD-EEEE-FFFF'];
    final state = await openEditor(tester, dir!, lines.join('\n'));
    final controller = state.controllerForTest;
    // 第 1 行 offset 5..9 = "BBBB"。
    controller.selection = const CodeLineSelection(
      baseIndex: 0,
      baseOffset: 5,
      extentIndex: 0,
      extentOffset: 9,
    );
    await tester.pump();

    CodeEditorMenuEditTarget.current!('copy');
    await tester.pump();

    expect(clipboardWrites.last, 'BBBB');

    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump(const Duration(milliseconds: 300));
  });

  testWidgets('多光标多选区复制：所有选区全部复制（不得只出主选区）', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    final dir = await tester.runAsync(
      () => Directory.systemTemp.createTemp('editor_copy_multi_'),
    );
    addTearDown(() => safeDeleteDir(dir!));
    // 三个 "alpha" 出现位，中间隔行：⌘D 两次应全选到，复制应得三行。
    const lines = [
      'alpha beta',
      'zzz 中间行',
      'alpha beta',
      'ccc 隔断行',
      'alpha beta',
      'tail',
    ];
    final state = await openEditor(tester, dir!, lines.join('\n'));
    final controller = state.controllerForTest;
    // 主选区：第 0 行 "alpha"。
    controller.selection = const CodeLineSelection(
      baseIndex: 0,
      baseOffset: 0,
      extentIndex: 0,
      extentOffset: 5,
    );
    await tester.pump();

    expect(state.multiCursorEditableForTest, isTrue,
        reason: '多光标必须可用（加载完成、非只读、非窗口态大文件）');
    state.addNextOccurrenceCursor();
    await tester.pump();
    state.addNextOccurrenceCursor();
    await tester.pump();
    expect(state.extraCursorsForTest.length, 2,
        reason: '⌘D 两次应加出 2 个副选区（否则是加光标本身坏了，不是复制错位）');

    await state.copySelection();
    await tester.pump();

    // 缺陷态（修前）：剪贴板只有 "alpha"。修后：三片都复制，每片一行。
    expect(clipboardWrites.last, 'alpha\nalpha\nalpha');

    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump(const Duration(milliseconds: 300));
  });
}
