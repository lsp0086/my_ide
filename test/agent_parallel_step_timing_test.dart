// B6 并行只读批工具步计时回归：
// 计时此前按 sessionId 单键写入，同批 6 工具同步计时互相覆写，remove 之后
// 其余工具 ms 恒 0（手机端 WS step 事件耗时全零）。改为 sessionId#toolCallId
// 复合键后逐个配对。测试用可注入时钟（debugStepClockForTest）让 ms 可判定。
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

AiProviderConfig _provider() => AiProviderConfig(
      id: 'test-provider',
      name: 'Test',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

AiModelOption _model() => AiModelOption(id: 'test-model');

/// 按调用序回放脚本的假客户端：done 事件自动补 terminated。
class _ScriptedClient extends AgentClient {
  _ScriptedClient(this.script) : super();

  final List<List<AgentStreamEvent>> script;
  final List<List<Map<String, dynamic>>> requests = [];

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
    requests.add([for (final m in messages) Map<String, dynamic>.from(m)]);
    final idx = _served++;
    if (idx >= script.length) return;
    for (final event in script[idx]) {
      yield event.done && !event.terminated
          ? AgentStreamEvent(
              content: event.content,
              toolCall: event.toolCall,
              done: true,
              terminated: true,
            )
          : event;
    }
  }

  int _served = 0;
}

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  test('B6 并行只读批各工具步 ms 均 >0（复合计时键逐个配对）', () async {
    // 可控时钟：每次取样 +5ms——6 个工具写 6 个起始时刻、消费 6 个结束时刻，
    // 每个工具都拿到真实起始值（旧单键写法只有第一个非零）。
    var ticks = 0;
    AgentRunner.debugStepClockForTest = () {
      ticks += 5;
      return DateTime.fromMillisecondsSinceEpoch(1700000000000 + ticks);
    };
    addTearDown(() => AgentRunner.debugStepClockForTest = null);
    // 同一步并行 3 个只读工具（read_only 分类 → _executeReadOnlyBatch 并行）。
    final client = _ScriptedClient([
      [
        AgentStreamEvent(
          toolCall: AgentToolCall(
            id: 'r1',
            name: 'read_file',
            arguments: {'path': 'a.txt'},
          ),
        ),
        AgentStreamEvent(
          toolCall: AgentToolCall(
            id: 'r2',
            name: 'read_file',
            arguments: {'path': 'b.txt'},
          ),
        ),
        AgentStreamEvent(
          toolCall: AgentToolCall(
            id: 'r3',
            name: 'read_file',
            arguments: {'path': 'c.txt'},
          ),
        ),
        AgentStreamEvent(done: true),
      ],
      [AgentStreamEvent(content: '读完汇总', done: true)],
    ]);
    final dir = await Directory.systemTemp.createTemp('b6-steps-');
    for (final name in ['a.txt', 'b.txt', 'c.txt']) {
      await File(p.join(dir.path, name)).writeAsString('content-$name\n');
    }
    final chats = ChatStore();
    final cps = CheckpointStore();
    final steps = <({String tool, int ms})>[];
    final runner = AgentRunner(
      chats: chats,
      checkpoints: cps,
      client: client,
      onToolStep: (sessionId,
          {required tool, required args, required status, required ms}) {
        steps.add((tool: tool, ms: ms));
      },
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
    await runner.run(
      sessionId: sid,
      userText: '并行读三个文件',
      provider: _provider(),
      model: _model(),
      rootPath: dir.path,
    );
    final readSteps = steps.where((s) => s.tool == 'read_file').toList();
    expect(readSteps, hasLength(3),
        reason: 'B6：三个并行只读工具都应上报 step 事件');
    for (final s in readSteps) {
      expect(s.ms, greaterThan(0),
          reason: 'B6：并行批每个工具都要有真实耗时（旧单键写法后两个恒 0）');
    }
  });

  test('B6 源码口径：计时键带 toolCallId 且 remove/写入同款配对', () {
    final cmdtrace =
        File('lib/ai/agent_runner_cmdtrace.dart').readAsStringSync();
    expect(cmdtrace.contains("String _toolStepTimerKey("), isTrue,
        reason: 'B6：复合计时键 helper 必须在位');
    expect(cmdtrace.contains("'\$sessionId#\$id'"), isTrue,
        reason: 'B6：键形如 sessionId#toolCallId');
    expect(cmdtrace.contains('DateTime? _takeToolStepStartedAt('), isTrue,
        reason: 'B6：remove 点与写入点同函数族配对');
    final readonly =
        File('lib/ai/agent_runner_readonly_exec.dart').readAsStringSync();
    expect(
      readonly.contains('_toolStepStartedAtBySession['
          '_toolStepTimerKey(sessionId, toolCallId)]'),
      isTrue,
      reason: 'B6：写入点必须用复合键',
    );
    // 并行批的 guarded 调用透传 tool_call id。
    expect(readonly.contains('toolCallId: pending.id,'), isTrue,
        reason: 'B6：只读批守卫调用须透传 pending.id');
  });
}