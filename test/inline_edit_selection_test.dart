// R1-G1 选区内联快速编辑回归（来源 Void Ctrl+K，https://voideditor.com/changelog）。
// 校验标准：
// 1) 编辑器选中代码触发后出现内联输入框；mock client 返回替换文本后出现
//    红/绿行 diff 预览；点「采纳」写回编辑器缓冲（不落盘），点「弃用」
//    缓冲不变且面板关闭。
// 2) 无选区时 beginInlineQuickEdit 为 no-op（面板不出现）——对应 Cmd+K
//    路径中「无选区保持命令面板原行为」的触发判据（ide_shell 分支见源码
//    口径断言）。
// 3) 生成请求为一次非工具调用（不挂 tools），模型输出仅作建议文本。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/code_editor.dart';
import 'package:re_editor/re_editor.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 记录型假客户端：返回固定替换文本，记录每次请求的 provider/model/
/// messages/tools（断言路由与"一次非工具调用"用）。
class _FakeInlineClient extends AgentClient {
  _FakeInlineClient(this.reply);

  final String reply;
  final List<String> providerIds = [];
  final List<String> modelIds = [];
  final List<List<Map<String, dynamic>>> requests = [];
  final List<List<Map<String, dynamic>>?> toolsFlags = [];

  @override
  Stream<AgentStreamEvent> streamChatWithTools({
    required AiProviderConfig provider,
    required AiModelOption model,
    required List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>>? tools,
    bool toolChoiceAuto = true,
    String? previousResponseId,
    String sessionId = '',
  }) async* {
    providerIds.add(provider.id);
    modelIds.add(model.id);
    requests.add([for (final m in messages) Map<String, dynamic>.from(m)]);
    toolsFlags.add(tools);
    yield AgentStreamEvent(content: reply, done: true, terminated: true);
  }
}

const _originalCode = 'int add(int a, int b) {\n  return a + b;\n}\n';
const _replacementCode = 'int add(int a, int b) {\n'
    '  if (a == 0 || b == 0) return 0;\n'
    '  return a + b;\n'
    '}\n';

/// 临时目录与文件写入是真实 IO：widget 测试体（FakeAsync）内必须经
/// runAsync 执行，否则 await 永不完成（测试挂死 10 分钟超时）。
Future<(Directory, File)> _makeFile(
  WidgetTester tester,
  String prefix,
  String name,
  String content,
) async {
  final dir = await tester.runAsync(
    () => Directory.systemTemp.createTemp(prefix),
  );
  final f = File('${dir!.path}/$name');
  await tester.runAsync(() async {
    await f.create(recursive: true);
    await f.writeAsString(content, flush: true);
  });
  return (dir, f);
}

/// 真实磁盘 IO 需在 runAsync 内完成；不用 pumpAndSettle（编辑器光标闪烁
/// 动画会永不 settle），轮询到条件满足。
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

Widget editorApp(String path, AgentClient client) {
  return MaterialApp(
    theme: buildIdeTheme(Brightness.dark),
    home: ThemeScope(
      controller: ThemeController(),
      child: Scaffold(
        body: CodeEditorPane(path: path, inlineQuickEditClient: client),
      ),
    ),
  );
}

/// 初始化 SettingsStore 并注入测试供应商/模型（生成链路从设置解析当前
/// 会话模型；与 code_editor_inline._inlineProvidersFor 同口径）。
Future<void> initSettingsWithModel() async {
  SharedPreferences.setMockInitialValues({
    'aiProviders': jsonEncode([
      {
        'id': 'test-provider',
        'name': 'Test',
        'baseUrl': 'http://127.0.0.1:1/v1/chat/completions',
        'fullUrl': true,
        'token': 'test-token',
        'models': [
          {'id': 'test-model', 'enabled': true},
        ],
      },
    ]),
    'activeProviderId': 'test-provider',
    'activeModelId': 'test-model',
  });
  await SettingsStore.init();
}

Future<CodeEditorPaneState> pumpLoadedEditor(
  WidgetTester tester,
  File file,
  AgentClient client,
) async {
  await tester.pumpWidget(editorApp(file.path, client));
  final paneFinder = find.byType(CodeEditorPane);
  await pumpUntil(
    tester,
    () => tester.stateList<CodeEditorPaneState>(paneFinder).isNotEmpty &&
        !tester.state<CodeEditorPaneState>(paneFinder).isDirty &&
        tester
                .state<CodeEditorPaneState>(paneFinder)
                .controllerForTest
                .codeLines
                .length >=
            3,
  );
  return tester.state<CodeEditorPaneState>(paneFinder);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(initSettingsWithModel);

  group('R1-G1 diff 纯函数', () {
    test('红/绿行划分：未变行居中，中段原行红、替换行绿', () {
      final lines = buildInlineEditDiffLinesForTest(
        'a\nb\nc',
        'a\nB1\nB2\nc',
      );
      expect(lines.map((l) => l.text), ['a', 'b', 'B1', 'B2', 'c']);
      expect(
        lines.map((l) => (l.removed, l.added)).toList(),
        [
          (false, false),
          (true, false),
          (false, true),
          (false, true),
          (false, false),
        ],
      );
    });

    test('完全一致时无红绿行', () {
      final lines = buildInlineEditDiffLinesForTest('x\ny', 'x\ny');
      expect(lines.every((l) => !l.removed && !l.added), isTrue);
    });

    test('内联光标测量的 TextPainter 必须释放（源码口径）', () async {
      // 每次滚动/光标移动都会新建 TextPainter：不 dispose 会累积原生段落。
      final src = await File('lib/ui/code_editor_inline.dart').readAsString();
      final start = src.indexOf('void _measureInlineCursor()');
      expect(start, greaterThan(0));
      final end = src.indexOf('void _syncInlineCursorPoint()', start);
      expect(end, greaterThan(start));
      final seg = src.substring(start, end);
      expect(seg.contains('TextPainter('), isTrue);
      expect(seg.contains('tp.dispose();'), isTrue, reason: '测量后必须释放');
    });
  });

  group('R1-G1 选区内联快速编辑', () {
    testWidgets('选区→触发→生成→预览红绿行→采纳写回缓冲不落盘', (tester) async {
      final (dir, file) =
          await _makeFile(tester, 'g1_in_', 'a.dart', _originalCode);
      addTearDown(() => dir.delete(recursive: true).catchError((_) => dir));
      final contentBefore = file.readAsStringSync();

      final fake = _FakeInlineClient(_replacementCode);
      final state = await pumpLoadedEditor(tester, file, fake);

      // 选中第一行 "int " 前缀（0,0)-(0,4)。
      state.controllerForTest.selection = const CodeLineSelection(
        baseIndex: 0,
        baseOffset: 0,
        extentIndex: 0,
        extentOffset: 4,
      );
      state.beginInlineQuickEdit();
      await tester.pump();

      // 输入框出现（编辑器上方面板）。
      final panel = find.byKey(const ValueKey('inline-quick-edit-panel'));
      expect(panel, findsOneWidget);
      expect(state.hasInlineQuickEditPanel, isTrue);

      // 输入指令并生成。
      await tester.enterText(
        find.byKey(const ValueKey('inline-edit-input')),
        '给函数加零值短路',
      );
      await tester.tap(find.text('生成'));
      await pumpUntil(tester, () => find.text('采纳').evaluate().isNotEmpty);

      // 一次非工具调用：不挂 tools，走当前会话模型。
      expect(fake.requests, hasLength(1));
      expect(fake.toolsFlags.single, isNull,
          reason: 'R1-G1：快速编辑生成请求不得挂工具');
      expect(fake.modelIds.single, 'test-model');
      expect(fake.providerIds.single, 'test-provider');
      expect(jsonEncode(fake.requests.single), contains('int '),
          reason: '生成请求必须携带选区原文');

      // 红/绿 diff 预览出现（原行红 + 新行绿）。
      // 选区是首行前缀 "int "，删除行为 '-int '；新增行含短路分支。
      expect(find.textContaining('-int '), findsOneWidget);
      expect(find.textContaining('+  if (a == 0'), findsOneWidget);

      // 采纳前不落盘。
      expect(file.readAsStringSync(), contentBefore);

      // 采纳：写回编辑器缓冲（dirty），磁盘保持原内容（落盘走既有保存链）。
      // 选区只有首行前缀 "int "，其余原文保留；输出经 sanitize 去首尾空白
      // （含尾部换行），与原行剩余文本直接衔接。
      await tester.tap(find.text('采纳'));
      await tester.pump();
      expect(state.controllerForTest.text,
          '${_replacementCode.trim()}${_originalCode.substring(4)}');
      expect(state.hasInlineQuickEditPanel, isFalse);
      expect(state.isDirty, isTrue, reason: '采纳后缓冲应标记 dirty 走保存链');
      expect(file.readAsStringSync(), contentBefore,
          reason: '采纳只写缓冲不落盘，落盘由既有保存链承担');
      // 收尾失焦：accept 会 requestFocus 唤起 re_editor 光标闪烁周期
      // Timer，不摘除会在测试收尾触发 pending-timer 断言。pump 带时长
      // 让 startBlink 的 100ms 一次性延迟 Timer 也有机会触发完毕。
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump(const Duration(milliseconds: 300));
    });

    testWidgets('弃用：关闭面板且缓冲与磁盘均不变', (tester) async {
      final (dir, file) =
          await _makeFile(tester, 'g1_ds_', 'b.dart', _originalCode);
      addTearDown(() => dir.delete(recursive: true).catchError((_) => dir));

      final fake = _FakeInlineClient(_replacementCode);
      final state = await pumpLoadedEditor(tester, file, fake);

      state.controllerForTest.selection = const CodeLineSelection(
        baseIndex: 0,
        baseOffset: 0,
        extentIndex: 1,
        extentOffset: 0,
      );
      state.beginInlineQuickEdit();
      await tester.pump();
      expect(state.hasInlineQuickEditPanel, isTrue);

      await tester.enterText(
        find.byKey(const ValueKey('inline-edit-input')),
        '改成别的',
      );
      await tester.tap(find.text('生成'));
      await pumpUntil(tester, () => find.text('弃用').evaluate().isNotEmpty);

      // 弃用：面板关闭，缓冲未动（生成阶段从未写缓冲）。
      await tester.tap(find.text('弃用'));
      await tester.pump();
      expect(state.hasInlineQuickEditPanel, isFalse);
      expect(state.controllerForTest.text, _originalCode);
      expect(state.isDirty, isFalse);
      expect(file.readAsStringSync(), _originalCode);
      // 收尾失焦（同上：摘除光标闪烁周期 Timer，并让延迟 Timer 触发完）。
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump(const Duration(milliseconds: 300));
    });

    testWidgets('无选区触发为 no-op（面板不出现，Cmd+K 保持命令面板行为）',
        (tester) async {
      final (dir, file) =
          await _makeFile(tester, 'g1_ns_', 'c.dart', _originalCode);
      addTearDown(() => dir.delete(recursive: true).catchError((_) => dir));

      final fake = _FakeInlineClient(_replacementCode);
      final state = await pumpLoadedEditor(tester, file, fake);

      // 光标折叠（无选区）：不可触发。
      expect(state.hasInlineQuickEditSelection, isFalse);
      state.beginInlineQuickEdit();
      await tester.pump();
      expect(state.hasInlineQuickEditPanel, isFalse);
      expect(find.byKey(const ValueKey('inline-quick-edit-panel')), findsNothing);
      // 未发任何模型请求。
      expect(fake.requests, isEmpty);

      // ide_shell Cmd+K 分支源码口径：有选区先走快速编辑，无选区保持
      // 命令面板（与 B3-7 行为兼容）。
      // 注意：widget 测试体（FakeAsync）内真实异步 IO 永不完成，读源码
      // 必须用同步 readAsStringSync。
      final shellSrc = File('lib/ui/ide_shell.dart').readAsStringSync();
      // 分支已收敛为 _handlePaletteShortcut，原生通道与 Flutter 按键通道共用。
      final kIdx = shellSrc.indexOf('void _handlePaletteShortcut()');
      expect(kIdx, greaterThan(0));
      final seg = shellSrc.substring(kIdx, kIdx + 500);
      expect(seg.contains('hasInlineQuickEditSelection'), isTrue);
      expect(seg.contains('beginInlineQuickEdit'), isTrue);
      expect(seg.indexOf('hasInlineQuickEditSelection'),
          lessThan(seg.indexOf('_openPalette')), reason: '判据须先于命令面板开关');
    });
  });
}
