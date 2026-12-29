// 工具活动摘要行（Trae「已读取 N 个文件，搜索 N 次 ›」口径）与用户气泡
// 时间戳：runner 计数桶/落盘往返/气泡与流式渲染/会话桶生命周期。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/ide_shell.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _ScriptedClient extends AgentClient {
  _ScriptedClient(this.batches);
  final List<List<AgentStreamEvent>> batches;
  int _i = 0;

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
    if (_i < batches.length) {
      for (final e in batches[_i]) {
        yield e;
      }
      _i++;
    }
  }
}

AiProviderConfig _provider() => AiProviderConfig(
  id: 'test-provider',
  name: 'Test',
  baseUrl: 'http://127.0.0.1',
  fullUrl: true,
);
AiModelOption _model() => AiModelOption(id: 'test-model', contextLength: 32000);

Widget host(Widget child, {double width = 320}) => MaterialApp(
  theme: buildIdeTheme(Brightness.dark),
  home: ThemeScope(
    controller: ThemeController(),
    child: Scaffold(
      body: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(width: width, child: child),
      ),
    ),
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // SkillManager.ensureLoaded（轮首）读 prefs：先给 mock 值，否则挂起非失败。
  // run() 轮首 SkillManager.ensureLoaded 会读 SettingsStore，未初始化即崩。
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  test('活动分类纯函数：读/搜/电脑/浏览器归其类，命令/写工具不归类', () {
    expect(toolActivityCategory('read_file'), 'reads');
    expect(toolActivityCategory('read_media'), 'reads');
    expect(toolActivityCategory('list_files'), 'reads');
    expect(toolActivityCategory('repo_map'), 'reads');
    expect(toolActivityCategory('get_diagnostics'), 'reads');
    expect(toolActivityCategory('lsp_references'), 'reads');
    expect(toolActivityCategory('mcp_read_resource'), 'reads');
    expect(toolActivityCategory('search_text'), 'searches');
    expect(toolActivityCategory('semantic_search'), 'searches');
    expect(toolActivityCategory('computer_click'), 'computers');
    expect(toolActivityCategory('computer_screenshot'), 'computers');
    expect(toolActivityCategory('browser_open'), 'browsers');
    expect(toolActivityCategory('browser_snapshot'), 'browsers');
    // 命令/写/子Agent 已有专属块，不进摘要行。
    expect(toolActivityCategory('run_command'), isNull);
    expect(toolActivityCategory('write_file'), isNull);
    expect(toolActivityCategory('edit_file'), isNull);
    expect(toolActivityCategory('spawn_subagent'), isNull);
    expect(toolActivityCategory('todo_write'), isNull);
  });

  test('计数桶：统一钩子按类累计，空会话不计，dropSessionState 清桶', () async {
    final chats = ChatStore();
    final cps = CheckpointStore();
    final runner = AgentRunner(
      chats: chats,
      checkpoints: cps,
      client: _ScriptedClient(const []),
    );
    addTearDown(() {
      runner.dispose();
      cps.dispose();
      chats.dispose();
    });

    void push(String sid, String tool) => runner.pushCommandTraceForTest(
      <CommandRecord>[],
      tool,
      const {},
      AgentToolResult(ok: true, output: 'ok'),
      sessionId: sid,
    );

    push('s1', 'read_file');
    push('s1', 'read_file');
    push('s1', 'list_files');
    push('s1', 'search_text');
    push('s1', 'computer_click');
    push('s1', 'browser_open');
    // run_command 不归类（命令块承载）。
    push('s1', 'run_command');
    final counts = runner.toolActivityOf('s1');
    expect(counts['reads'], 3);
    expect(counts['searches'], 1);
    expect(counts['computers'], 1);
    expect(counts['browsers'], 1);
    expect(counts.containsKey('run_command'), isFalse);

    // 空 session（历史调用点）不计数：无会话桶可挂。
    push('', 'read_file');
    expect(runner.toolActivityOf(''), isEmpty);

    // 未登记会话读出空表。
    expect(runner.toolActivityOf('nope'), isEmpty);

    // dropSessionState 清桶（id 永不复用，残留即常驻泄漏）。
    await runner.dropSessionState('s1');
    expect(runner.toolActivityOf('s1'), isEmpty);
  });

  test('轮次收尾清桶：run 结束后活动计数不跨轮滞留（A9 同口径）', () async {
    final dir = await Directory.systemTemp.createTemp('tool-activity-');
    final chats = ChatStore();
    final cps = CheckpointStore();
    final runner = AgentRunner(
      chats: chats,
      checkpoints: cps,
      client: _ScriptedClient([
        [AgentStreamEvent(content: '完成'), AgentStreamEvent(done: true)],
      ]),
    );
    addTearDown(() async {
      runner.dispose();
      cps.dispose();
      chats.dispose();
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    await chats.loadForProject(dir.path);
    await chats.newChat();
    final sid = chats.active!.id;
    runner.pushCommandTraceForTest(
      <CommandRecord>[],
      'read_file',
      const {},
      AgentToolResult(ok: true, output: 'x'),
      sessionId: sid,
    );
    expect(runner.toolActivityOf(sid), isNotEmpty);
    await runner.run(
      sessionId: sid,
      userText: '聊聊',
      provider: _provider(),
      model: _model(),
      rootPath: dir.path,
    );
    expect(runner.toolActivityOf(sid), isEmpty, reason: '收尾后桶必须清空');
  });

  test('搜索关键词与读文件跟随打开：摘要行数据 + onFileRead 回调', () async {
    final dir = await Directory.systemTemp.createTemp('tool-activity-');
    final chats = ChatStore();
    final cps = CheckpointStore();
    final opened = <String>[];
    final runner = AgentRunner(
      chats: chats,
      checkpoints: cps,
      client: _ScriptedClient([
        [AgentStreamEvent(content: '完成'), AgentStreamEvent(done: true)],
      ]),
      onFileRead: opened.add,
    );
    addTearDown(() async {
      runner.dispose();
      cps.dispose();
      chats.dispose();
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    await chats.loadForProject(dir.path);
    await chats.newChat();
    final sid = chats.active!.id;

    runner.pushCommandTraceForTest(
      <CommandRecord>[],
      'search_text',
      const {'query': 'setProgress 是冷却'},
      AgentToolResult(ok: true, output: 'hit'),
      sessionId: sid,
    );
    // 换行/多行关键词压成单行，去重保序。
    runner.pushCommandTraceForTest(
      <CommandRecord>[],
      'semantic_search',
      const {'query': 'setProgress 是冷却'},
      AgentToolResult(ok: true, output: 'hit'),
      sessionId: sid,
    );
    expect(runner.searchQueriesOf(sid), ['setProgress 是冷却']);

    runner.pushCommandTraceForTest(
      <CommandRecord>[],
      'read_file',
      const {'path': '/tmp/open-me.dart'},
      AgentToolResult(ok: true, output: 'x'),
      sessionId: sid,
    );
    expect(runner.readFilesOf(sid), contains('/tmp/open-me.dart'));
    expect(opened, ['/tmp/open-me.dart'], reason: '读成功即回调（相对路径由 UI 侧打开）');

    // 读失败不触发打开；uri 形态不驱动编辑器。
    runner.pushCommandTraceForTest(
      <CommandRecord>[],
      'read_file',
      const {'path': '/tmp/fail.dart'},
      AgentToolResult(ok: false, output: '不存在'),
      sessionId: sid,
    );
    expect(opened, ['/tmp/open-me.dart']);
  });

  test('ChatMessage.searchQueries 序列化往返；旧 JSON 无键缺省空', () {
    final m = ChatMessage(
      role: 'assistant',
      text: 'ok',
      searchQueries: const ['setProgress', 'toolActivityCategory'],
    );
    final j = m.toJson();
    expect(j['searchQueries'], ['setProgress', 'toolActivityCategory']);
    final restored = ChatMessage.fromJson(j);
    expect(restored.searchQueries, m.searchQueries);

    final old = ChatMessage.fromJson({'role': 'assistant', 'text': '旧消息'});
    expect(old.searchQueries, isEmpty);
  });

  test('ChatMessage.toolCounts 序列化往返；旧 JSON 无键缺省空', () {
    final m = ChatMessage(
      role: 'assistant',
      text: 'ok',
      toolCounts: {'reads': 3, 'searches': 2, 'computers': 1, 'browsers': 0},
    );
    final j = m.toJson();
    expect(j['toolCounts'], {
      'reads': 3,
      'searches': 2,
      'computers': 1,
      'browsers': 0,
    });
    final restored = ChatMessage.fromJson(j);
    expect(restored.toolCounts, m.toolCounts);

    // 旧会话 JSON 无 toolCounts 键：缺省空表，不炸。
    final old = ChatMessage.fromJson({'role': 'assistant', 'text': '旧消息'});
    expect(old.toolCounts, isEmpty);

    // 计数为 0 的组不落盘（isNotEmpty 判定的是整表，空表键不写）。
    final empty = ChatMessage(role: 'assistant', text: 'x');
    expect(empty.toJson().containsKey('toolCounts'), isFalse);
  });

  testWidgets('ToolSummaryRow：非零组拼接成行，点击展开逐组子行', (tester) async {
    await tester.pumpWidget(
      host(
        const ToolSummaryRow(
          counts: {'reads': 3, 'searches': 2, 'computers': 1},
        ),
      ),
    );
    expect(find.text('已读取 3 个文件，搜索 2 次文件，已使用了 1 次电脑控制'), findsOneWidget);
    // 折叠态无子行。
    expect(find.text('已读取 3 个文件'), findsNothing);
    await tester.tap(find.text('已读取 3 个文件，搜索 2 次文件，已使用了 1 次电脑控制'));
    await tester.pump();
    expect(find.text('已读取 3 个文件'), findsOneWidget);
    expect(find.text('搜索 2 次文件'), findsOneWidget);
    expect(find.text('已使用了 1 次电脑控制'), findsOneWidget);
  });

  testWidgets('ToolSummaryRow：全零/空不渲染任何内容', (tester) async {
    await tester.pumpWidget(host(const ToolSummaryRow(counts: {})));
    expect(find.textContaining('已读取'), findsNothing);
    await tester.pumpWidget(
      host(const ToolSummaryRow(counts: {'reads': 0, 'searches': 0})),
    );
    expect(find.textContaining('已读取'), findsNothing);
  });

  testWidgets('助手气泡渲染摘要行于思考/正文之后，可展开', (tester) async {
    await tester.pumpWidget(
      host(
        ChatBubble(
          isUser: false,
          text: '结论如下',
          thinking: '推理',
          toolCounts: const {'reads': 3, 'searches': 3},
        ),
      ),
    );
    expect(find.text('已读取 3 个文件，搜索 3 次文件'), findsOneWidget);
    // 真实步间时序：思考 → 正文 → 工具活动摘要（Trae/Codex 口径，
    // 摘要行是「本轮做过什么」的收束，必须排在正文之后）。
    expect(
      tester.getTopLeft(find.text('已读取 3 个文件，搜索 3 次文件')).dy,
      greaterThan(tester.getTopLeft(find.text('思考过程')).dy),
    );
    expect(
      tester.getTopLeft(find.text('已读取 3 个文件，搜索 3 次文件')).dy,
      greaterThan(tester.getTopLeft(find.textContaining('结论如下')).dy),
    );
    await tester.tap(find.text('已读取 3 个文件，搜索 3 次文件'));
    await tester.pump();
    expect(find.text('已读取 3 个文件'), findsOneWidget);
    expect(find.text('搜索 3 次文件'), findsOneWidget);
  });

  testWidgets('流式块渲染实时累计行（runner 桶驱动数据）', (tester) async {
    await tester.pumpWidget(
      host(
        const StreamingBlock(
          reasoning: '',
          content: '作答中',
          tool: null,
          toolCounts: {'computers': 2},
        ),
      ),
    );
    expect(find.textContaining('已使用了 2 次电脑控制'), findsOneWidget);
  });

  testWidgets('T2 用户气泡时间戳在灰卡外下方右对齐，与编辑/复制同行', (tester) async {
    await tester.pumpWidget(
      host(
        ChatBubble(
          isUser: true,
          text: '帮我看看这个文件',
          createdAt: DateTime(2026, 12, 12, 9, 5),
          onEditResend: () {},
        ),
      ),
    );
    expect(find.text('09:05'), findsOneWidget);
    // 时间行不在灰卡内（chatBubbleSurface 是灰卡容器）。
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('chatBubbleSurface')),
        matching: find.text('09:05'),
      ),
      findsNothing,
    );
    // 编辑/复制图标同行（Tooltip 载体）。
    expect(find.byTooltip('编辑重发（截断本条及之后对话，文本回填输入框）'), findsOneWidget);
    expect(find.byTooltip('复制内容'), findsOneWidget);
  });

  testWidgets('T2 无时间戳的旧消息只渲染操作图标，助手气泡不渲染时间', (tester) async {
    await tester.pumpWidget(
      host(ChatBubble(isUser: true, text: '旧消息', onEditResend: () {})),
    );
    expect(find.textContaining(':'), findsNothing);

    await tester.pumpWidget(
      host(
        ChatBubble(
          isUser: false,
          text: '助手回复',
          createdAt: DateTime(2026, 12, 12, 10, 30),
          showFooterMeta: true,
        ),
      ),
    );
    expect(find.text('10:30'), findsNothing);
  });
}
