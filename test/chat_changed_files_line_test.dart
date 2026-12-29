import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/ide_shell.dart';
import 'package:my_ide/version/checkpoint_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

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

  test('runner 已更改文件桶：只收成功的 touchedFiles，去重保序', () async {
    final dir = await Directory.systemTemp.createTemp('changed-files-');
    final chats = ChatStore();
    final cps = CheckpointStore();
    final runner = AgentRunner(
      chats: chats,
      checkpoints: cps,
      client: _ScriptedClient(const []),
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
    expect(runner.changedFilesOf(sid), isEmpty);

    runner.pushCommandTraceForTest(
      <CommandRecord>[],
      'write_file',
      const {'path': 'lib/a.dart', 'content': 'x'},
      AgentToolResult(
        ok: true,
        output: '已写入',
        touchedFiles: const ['lib/a.dart'],
      ),
      sessionId: sid,
    );
    runner.pushCommandTraceForTest(
      <CommandRecord>[],
      'edit_file',
      const {'path': 'lib/b.dart', 'content': 'x'},
      AgentToolResult(
        ok: true,
        output: '已编辑',
        touchedFiles: const ['lib/b.dart', 'lib/a.dart'],
      ),
      sessionId: sid,
    );
    runner.pushCommandTraceForTest(
      <CommandRecord>[],
      'move_file',
      const {'from': 'lib/c.dart', 'to': 'lib/d.dart'},
      AgentToolResult(
        ok: true,
        output: '已移动',
        touchedFiles: const ['lib/c.dart', 'lib/d.dart'],
      ),
      sessionId: sid,
    );
    // 失败调用不入清单（没有真落过文件）。
    runner.pushCommandTraceForTest(
      <CommandRecord>[],
      'write_file',
      const {'path': 'lib/e.dart', 'content': 'x'},
      AgentToolResult(
        ok: false,
        output: '失败',
        touchedFiles: const ['lib/e.dart'],
      ),
      sessionId: sid,
    );
    expect(runner.changedFilesOf(sid), [
      'lib/a.dart',
      'lib/b.dart',
      'lib/c.dart',
      'lib/d.dart',
    ]);
    expect(runner.changedFilesOf(''), isEmpty);
  });

  testWidgets('底部逐行「已更改 xxx」：正序、最新在最下、超出折成计数', (tester) async {
    final files = [
      'lib/a.dart',
      'lib/b.dart',
      'lib/c.dart',
      'lib/d.dart',
      'lib/e.dart',
      'lib/f.dart',
    ];
    await tester.pumpWidget(
      host(
        StreamingBlock(
          reasoning: '',
          content: '正在改文件',
          tool: null,
          changedFiles: files,
        ),
      ),
    );

    expect(find.byKey(const ValueKey('changedFilesFooter')), findsOneWidget);
    // 只展示最近 4 条，前 2 条折成计数。
    expect(find.text('另有 2 个文件已更改'), findsOneWidget);
    expect(find.text('已更改 lib/a.dart'), findsNothing);
    expect(find.text('已更改 lib/b.dart'), findsNothing);
    for (final path in ['lib/c.dart', 'lib/d.dart', 'lib/e.dart', 'lib/f.dart']) {
      expect(find.text('已更改 $path'), findsOneWidget, reason: path);
    }
  });

  testWidgets('没有文件改动时不占位', (tester) async {
    await tester.pumpWidget(
      host(
        StreamingBlock(
          reasoning: '',
          content: '只读调研',
          tool: null,
          changedFiles: const [],
        ),
      ),
    );
    expect(find.byKey(const ValueKey('changedFilesFooter')), findsNothing);
  });
}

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
