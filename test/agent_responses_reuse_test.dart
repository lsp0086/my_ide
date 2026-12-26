// Responses previous_response_id 复用回归：轮末未发送增量守卫。
// 行为口径：轮次以未发送 tool 结果收尾（循环熔断/超预算/取消回填等 break
// 路径）时不得落 previous_response_id，否则下一轮 newTurnDelta 跳过这些
// tool 结果，服务端链停在无 output 的 function_call 上必 400 且无法自愈。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

AiProviderConfig _responsesProvider() => AiProviderConfig(
      id: 'test-responses',
      name: 'Test Responses',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
      apiStyle: AiApiStyle.openaiResponses,
      responsesPreviousResponse: true,
    );

AiModelOption _model() => AiModelOption(id: 'test-model');

/// 按调用序回放脚本的假客户端（同治理测试口径）。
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
    final idx = requests.length - 1;
    if (idx >= script.length) return;
    for (final event in script[idx]) {
      yield event.done && !event.terminated
          ? AgentStreamEvent(
              content: event.content,
              toolCall: event.toolCall,
              done: event.done,
              terminated: true,
              responseId: event.responseId,
            )
          : event;
    }
  }
}

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  test('循环熔断轮末存在未发送 tool 结果时不落 previous_response_id', () async {
    // 同一 read_file 调用连续 5 次（默认熔断线）触发循环检测熔断：熔断路径
    // 先推进 sentUntil 再成对回写占位 tool 结果——这两个结果从未作为增量
    // 发给服务端。此前落盘 resp-5，下一轮 promotion 提升 id 后悬空
    // function_call 续链必 400；修复后不落 id，下一轮全量重发自愈。
    List<AgentStreamEvent> toolStep(int n) => [
          AgentStreamEvent(content: '第$n步'),
          AgentStreamEvent(
            toolCall: AgentToolCall(
              id: 'call-$n',
              name: 'read_file',
              arguments: {'path': 'a.txt'},
            ),
          ),
          AgentStreamEvent(done: true, responseId: 'resp-$n'),
        ];
    final client = _ScriptedClient([
      toolStep(1),
      toolStep(2),
      toolStep(3),
      toolStep(4),
      toolStep(5),
    ]);
    final dir = await Directory.systemTemp.createTemp('resp-reuse-fuse-');
    final chats = ChatStore();
    final cps = CheckpointStore();
    final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
    addTearDown(() async {
      runner.dispose();
      cps.dispose();
      chats.dispose();
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    // 硬熔断默认关闭（用户口径），显式开启 5 走设置链路。
    await SettingsStore.instance.setInt('agentLoopDetectThreshold', 5);
    addTearDown(
      () => SettingsStore.instance.setInt('agentLoopDetectThreshold', 0),
    );
    runner.loadSettings(SettingsStore.instance);
    expect(runner.loopDetectThreshold, 5);
    await chats.loadForProject(dir.path);
    await chats.newChat();
    final sid = chats.active!.id;
    await File('${dir.path}/a.txt').writeAsString('hello');

    await runner.run(
      sessionId: sid,
      userText: '一直读 a.txt',
      provider: _responsesProvider(),
      model: _model(),
      rootPath: dir.path,
    );

    final last = chats.sessionById(sid)!.messages.last;
    expect(last.role, 'assistant');
    expect(last.stopReason, '循环检测熔断', reason: '第 5 次同指纹调用触发循环检测熔断');
    expect(last.responsesResponseId, isNull,
        reason: '轮末存在未发送增量（熔断占位 tool 结果）时不得落 response id');
  });

  test('正常完成轮仍落 previous_response_id 供下轮续链', () async {
    final client = _ScriptedClient([
      [AgentStreamEvent(content: '完成'), AgentStreamEvent(done: true, responseId: 'resp-ok')],
    ]);
    final dir = await Directory.systemTemp.createTemp('resp-reuse-ok-');
    final chats = ChatStore();
    final cps = CheckpointStore();
    final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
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
      userText: '你好',
      provider: _responsesProvider(),
      model: _model(),
      rootPath: dir.path,
    );

    final last = chats.sessionById(sid)!.messages.last;
    expect(last.role, 'assistant');
    expect(last.responsesResponseId, 'resp-ok',
        reason: '全量历史均已发送，id 应正常落盘供下轮续链');
  });
}
