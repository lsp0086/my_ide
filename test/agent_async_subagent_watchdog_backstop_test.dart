// B4 异步子 Agent 时长看门狗兜底回归：
// 1) 源码口径：runtime 显式传 timeoutSeconds=看门狗时长+1s，且 clamp 上限
//    允许 >600s——外层看门狗是异步路径真正生效的时长上限，不再被内层
//    默认 300s 抢先顶成死代码；
// 2) 行为：注入短超时后外层看门狗仍按「超限终止」占位入池并清理 pending
//    （既有契约不回归）。
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/subagent_runtime.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

AiProviderConfig _provider(int port) => AiProviderConfig(
      id: 'test-provider',
      name: 'Test',
      baseUrl: 'http://127.0.0.1:$port/v1/chat/completions',
      fullUrl: true,
    );

AiModelOption _model() => AiModelOption(id: 'test-model');

/// 按调用序回放脚本的假客户端：done 事件自动补 terminated。
class _ScriptedClient extends AgentClient {
  _ScriptedClient(this.script) : super();

  final List<List<AgentStreamEvent>> script;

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

/// 本地回环端点：挂起 [delay] 后销毁连接——子 Agent 请求长期挂起，只有外层
/// 看门狗能收敛它。
Future<HttpServer> _hangThenDrop({required Duration delay}) async {
  final server = await HttpServer.bind('127.0.0.1', 0);
  server.listen((req) async {
    await Future<void>.delayed(delay);
    try {
      final socket = await req.response.detachSocket();
      socket.destroy();
    } catch (_) {
      try {
        await req.response.close();
      } catch (_) {}
    }
  });
  return server;
}

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  test('B4 源码口径：异步 runtime 显式 timeoutSeconds 长于外层看门狗', () {
    final subagents =
        File('lib/ai/agent_runner_subagents.dart').readAsStringSync();
    // 迁移到新口径：看门狗时长经 _subagentWatchdogDuration 取值（默认走
    // 静态 asyncSubagentMaxDuration，设置里改过分钟数才用设置），
    // timeoutSeconds 仍必须显式 = 看门狗+1s。
    expect(
      subagents.contains('_subagentWatchdogDuration.inSeconds + 1'),
      isTrue,
      reason: 'B4：异步路径必须显式传 timeoutSeconds=看门狗时长+1s',
    );
    // 显式传参点在 runtime 构造处（与 maxSteps/ownerSessionId 同点）。
    final ctorIdx = subagents.indexOf('final runtime = SubagentRuntime(');
    expect(ctorIdx, greaterThan(0));
    final ctorBody = subagents.substring(ctorIdx, ctorIdx + 900);
    expect(ctorBody.contains('timeoutSeconds: async'), isTrue,
        reason: 'B4：timeoutSeconds 仅异步路径显式加长，同步保持默认');
    expect(ctorBody.contains(': _subagentSyncTimeoutSeconds,'), isTrue,
        reason: 'B4：同步分支默认仍 300s（见 _subagentSyncTimeoutSeconds），'
            '仅在设置里显式改过分钟数时跟设置');
    // clamp 上限必须容纳显式值（601s），否则被钳回与看门狗相等、退化竞速。
    final runtime = File('lib/ai/subagent_runtime.dart').readAsStringSync();
    expect(runtime.contains('timeoutSeconds.clamp(5, 7200)'), isTrue,
        reason: 'B4：clamp 上限放宽，显式 601s 不得被钳回 600s');
    expect(runtime.contains('_orphanActive = true'), isTrue,
        reason: '孤儿在途标记必须在超时等待前置位');
    expect(runtime.contains('if (!_orphanActive) _disposeClient()'), isTrue,
        reason: '孤儿未收敛时 dispose 不得立即关闭 client');
    expect(runtime.contains('_disposeClientIfRequested()'), isTrue,
        reason: '孤儿结算后必须补执行延迟的 client 释放');
  });

  test('B4 行为：看门狗短超时注入仍按「超限终止」占位入池', () async {
    final server = await _hangThenDrop(delay: const Duration(milliseconds: 400));
    addTearDown(() async => await server.close(force: true));
    // 注入短看门狗（80ms < 服务端 400ms 断连）：外层先到期。
    final original = SubagentRuntime.asyncSubagentMaxDuration;
    SubagentRuntime.asyncSubagentMaxDuration =
        const Duration(milliseconds: 80);
    addTearDown(() => SubagentRuntime.asyncSubagentMaxDuration = original);
    final client = _ScriptedClient([
      [
        AgentStreamEvent(
          toolCall: AgentToolCall(
            id: 's1',
            name: 'spawn_subagent',
            arguments: {
              'task': '调研X',
              'files': const <String>[],
              'async': true,
              'spawnId': 'sp-b4',
            },
          ),
        ),
        AgentStreamEvent(done: true),
      ],
      [AgentStreamEvent(content: '主流继续', done: true)],
    ]);
    final dir = await Directory.systemTemp.createTemp('b4-watchdog-');
    final chats = ChatStore();
    final cps = CheckpointStore();
    final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
    runner.retryRounds = 0;
    addTearDown(() async {
      try {
        runner.requestCancel();
      } catch (_) {}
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
      userText: '异步 spawn 看门狗',
      provider: _provider(server.port),
      model: _model(),
      rootPath: dir.path,
    );
    var waited = 0;
    while (runner.asyncPoolForTest().pending > 0 && waited < 400) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      waited++;
    }
    final pool = runner.asyncPoolForTest();
    expect(pool.pending, 0, reason: 'B4：看门狗触发后 pending 必须清理');
    expect(pool.results, 1, reason: 'B4：超限占位应入池待 poll_task 取回');
    final r = runner.asyncSubagentResultForTest(
      runner.asyncResultKeysForTest.first,
    );
    expect(r, isNotNull);
    expect(r!.ok, isFalse, reason: 'B4：poll_task 取回失败态而非运行中');
    expect(r.output, contains('超限终止'));
    expect(r.output, contains('时长上限'));
    expect(runner.activeSubagentsCountForTest, 0);
  });
}