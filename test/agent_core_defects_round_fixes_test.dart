// 子 Agent 写档回传/Plan 只读承诺/晚到结算回归：
// 1) write 档子代理经守卫链真实落盘的路径随结果透传父轮
//    （onFilesTouched/消息 files 含该路径，checkpoint 不再失明）；
// 2) Plan 会话拒绝 write 档 spawn（明确错误文本给模型），agent 会话不受影响；
// 3) 异步子代理在 spawn 轮收尾后才完成时，用量直结 UsageLedger 日账本
//    （provider/model 取 spawn 快照），不写"当前轮"桶（漏计/错轮归因）。
// 测试不写轮次标签（迭代规则），按能力命名。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/usage_ledger.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

AiModelOption _model() => AiModelOption(id: 'test-model');

/// 按调用序回放脚本的假客户端：记录每次请求的 messages 与 tools 供断言。
class _ScriptedClient extends AgentClient {
  _ScriptedClient(this.script) : super();

  final List<List<AgentStreamEvent>> script;
  final List<List<Map<String, dynamic>>> requests = [];
  final List<List<String>> toolsPerRequest = [];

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
    toolsPerRequest.add([
      for (final t in tools ?? const [])
        '${(t['function'] as Map<String, dynamic>?)?['name'] ?? ''}',
    ]);
    final idx = requests.length - 1;
    if (idx >= script.length) return;
    for (final event in script[idx]) {
      yield event.done && !event.terminated
          ? AgentStreamEvent(
              content: event.content,
              reasoning: event.reasoning,
              toolCall: event.toolCall,
              done: event.done,
              terminated: true,
              promptTokens: event.promptTokens,
              completionTokens: event.completionTokens,
            )
          : event;
    }
  }
}

/// 本地回环 SSE 端点：子代理默认 client 直连此 provider.baseUrl。
/// [delay] 在响应前挂起，用于构造"父轮已收尾子代理才完成"的晚到时序。
Future<HttpServer> _startSseServer({
  String content = '调研完成',
  String? toolCallName,
  Map<String, dynamic>? toolCallArgs,
  Duration delay = Duration.zero,
}) async {
  final server = await HttpServer.bind('127.0.0.1', 0);
  server.listen((req) async {
    if (delay > Duration.zero) {
      await Future<void>.delayed(delay);
    }
    final toolCall = toolCallName == null
        ? ''
        : '"tool_calls":[{"index":0,"id":"call-sub-1","type":"function",'
            '"function":{"name":"$toolCallName","arguments":'
            '${jsonEncode(jsonEncode(toolCallArgs ?? <String, dynamic>{}))}}}],';
    final body = 'data: {"choices":[{"delta":{$toolCall'
        '"content":"$content"}}],'
        '"usage":{"prompt_tokens":30,"completion_tokens":20}}\n\n'
        'data: [DONE]\n\n';
    req.response.headers.contentType = ContentType('text', 'event-stream');
    req.response.statusCode = 200;
    req.response.add(utf8.encode(body));
    await req.response.close();
  });
  return server;
}

AiProviderConfig _loopbackProvider(int port) => AiProviderConfig(
      id: 'test-provider',
      name: 'Test',
      baseUrl: 'http://127.0.0.1:$port/v1/chat/completions',
      fullUrl: true,
    );

/// 主链 provider：子代理会真连 127.0.0.1:1（连接拒绝快失败），
/// 仅用于断言"不会被 Plan 闸误拒"的 agent 档对照。
AiProviderConfig get _deadProvider => AiProviderConfig(
      id: 'dead',
      name: 'Dead',
      baseUrl: 'http://127.0.0.1:1/v1/chat/completions',
      fullUrl: true,
    );

AgentStreamEvent _spawnCall({
  required String id,
  Map<String, dynamic> extraArgs = const {},
  bool asyncSpawn = false,
}) =>
    AgentStreamEvent(
      toolCall: AgentToolCall(
        id: id,
        name: 'spawn_subagent',
        arguments: {
          'task': '写文件子任务',
          'files': const <String>[],
          ...extraArgs,
          if (asyncSpawn) 'async': true,
          if (asyncSpawn) 'spawnId': 'sp-late-settle',
        },
      ),
    );

AgentStreamEvent _done([String text = '完成']) =>
    AgentStreamEvent(content: text, done: true, terminated: true);

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  group('子 Agent 写档落盘回传', () {
    test('write子代理写文件：父轮onFilesTouched/消息files含该路径', () async {
      final server = await _startSseServer(
        content: '写完了',
        toolCallName: 'write_file',
        toolCallArgs: {'path': 'out-sub-agent.txt', 'content': 'written-by-sub'},
      );
      addTearDown(() async => await server.close(force: true));
      SharedPreferences.setMockInitialValues({
        'agentAutoApprovalRules': jsonEncode([
          {
            'tool': 'write_file',
            'pattern': '',
            'action': 'auto',
            'enabled': true,
          },
        ]),
      });
      final settings = await SettingsStore.init();
      final client = _ScriptedClient([
        [_spawnCall(id: 's1', extraArgs: {'mode': 'write'}), _done()],
        [_done()],
      ]);
      final dir = await Directory.systemTemp.createTemp('sub-touch-');
      final chats = ChatStore();
      final cps = CheckpointStore();
      final touchedByCb = <List<String>>[];
      final runner = AgentRunner(
        chats: chats,
        checkpoints: cps,
        client: client,
        onFilesTouched: touchedByCb.add,
      );
      runner.loadSettings(settings);
      runner.retryRounds = 0;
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
      var turnDone = false;
      final fut = runner
          .run(
        sessionId: sid,
        userText: '派写档子代理写文件',
        provider: _loopbackProvider(server.port),
        model: _model(),
        rootPath: dir.path,
      )
          .then((_) => turnDone = true);
      // 写档派生恒走委派级审批：轮询放行。
      for (var i = 0; i < 600 && !turnDone; i++) {
        if (runner.approvals.pendingApproval != null) {
          runner.approvals.resolveApproval(true);
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await fut.timeout(const Duration(seconds: 30));

      // 写盘真实发生（守卫链执行，非仅记账）。
      expect(File('${dir.path}/out-sub-agent.txt').existsSync(), isTrue,
          reason: 'write 子代理经守卫链真实落盘');
      // 父轮 onFilesTouched 与最终消息 files 均含子代理写入路径。
      expect(
        touchedByCb.any((l) => l.contains('out-sub-agent.txt')),
        isTrue,
        reason: 'onFilesTouched 必须感知子代理落盘路径（此前恒空失明）',
      );
      final assistantMsgs = chats.sessionById(sid)!.messages
          .where((m) => m.role == 'assistant')
          .toList();
      expect(
        assistantMsgs.any((m) => m.files.contains('out-sub-agent.txt')),
        isTrue,
        reason: '消息 files 必须含子代理落盘路径',
      );
    });
  });

  group('Plan 会话写档派生拒绝', () {
    test('Plan会话spawn write被拒并返回明确错误文本', () async {
      final client = _ScriptedClient([
        [_spawnCall(id: 's1', extraArgs: {'mode': 'write'}), _done()],
        [_done()],
      ]);
      final dir = await Directory.systemTemp.createTemp('sub-plan-deny-');
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      runner.retryRounds = 0;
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
      runner.setMode(AgentMode.plan);
      await runner.run(
        sessionId: sid,
        userText: '规划并派写档子代理',
        provider: _deadProvider,
        model: _model(),
        rootPath: dir.path,
      );
      // 工具结果带明确拒绝文本（第二跳请求的 tool 消息）。
      final toolMsg = client.requests[1]
          .where((m) => '${m['role']}' == 'tool')
          .map((m) => '${m['content']}')
          .join('\n');
      expect(toolMsg, contains('Plan（规划）模式'), reason: '拒绝文本须点名 Plan 模式');
      expect(toolMsg, contains('已拒绝'), reason: '拒绝文本须明确');
      // 未派生任何子代理（在途为 0），未触网（写档审批未弹）。
      expect(runner.activeSubagentsCountForTest, 0,
          reason: 'Plan 会话 write 派生必须在审批弹窗前拒绝');
      expect(runner.approvals.pendingApproval, isNull,
          reason: '拒绝发生在审批之前，不弹委派审批');
    });

    test('agent会话同样spawn不被Plan闸误拒', () async {
      final client = _ScriptedClient([
        [_spawnCall(id: 's1', extraArgs: {'mode': 'write'}), _done()],
        [_done()],
      ]);
      final dir = await Directory.systemTemp.createTemp('sub-agent-ok-');
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      runner.retryRounds = 0;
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
      runner.setMode(AgentMode.agent);
      var turnDone = false;
      final fut = runner
          .run(
        sessionId: sid,
        userText: '派写档子代理',
        provider: _deadProvider,
        model: _model(),
        rootPath: dir.path,
      )
          .then((_) => turnDone = true);
      // agent 档写派生弹委派审批：轮询放行，子代理随后连接拒绝快失败。
      for (var i = 0; i < 600 && !turnDone; i++) {
        if (runner.approvals.pendingApproval != null) {
          runner.approvals.resolveApproval(true);
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await fut.timeout(const Duration(seconds: 30));
      final toolMsg = client.requests[1]
          .where((m) => '${m['role']}' == 'tool')
          .map((m) => '${m['content']}')
          .join('\n');
      expect(toolMsg, isNot(contains('Plan（规划）模式')),
          reason: 'agent 会话 write 派生不受 Plan 只读闸影响');
      expect(runner.approvals.pendingApproval, isNull);
    });
  });

  group('异步子代理晚到用量结算', () {
    test('轮收尾后完成的异步子代理直结UsageLedger且不写轮桶', () async {
      // SSE 响应延迟挂起：父轮先收尾，子代理完成后才结算。
      final server = await _startSseServer(
        content: '晚到调研结论',
        delay: const Duration(milliseconds: 800),
      );
      addTearDown(() async => await server.close(force: true));
      final client = _ScriptedClient([
        [_spawnCall(id: 's1', asyncSpawn: true), _done()],
        [_done()],
      ]);
      final dir = await Directory.systemTemp.createTemp('sub-late-usage-');
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      runner.retryRounds = 0;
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
        userText: '异步派生后收尾',
        provider: _loopbackProvider(server.port),
        model: _model(),
        rootPath: dir.path,
      );
      // 父轮收尾时子代理仍在途（延迟响应保证时序）。
      expect(runner.asyncPoolForTest().pending, 1,
          reason: '时序前提：父轮收尾时异步子代理未完成');
      final ledgerBefore = await UsageLedger.load();
      // 等异步子代理完成入池并完成晚到结算。
      var waited = 0;
      while (runner.asyncPoolForTest().results == 0 && waited < 500) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        waited++;
      }
      expect(runner.asyncPoolForTest().results, 1, reason: '结果应入池待 poll');
      UsageLedger ledgerAfter = ledgerBefore;
      for (var i = 0; i < 250; i++) {
        ledgerAfter = await UsageLedger.load();
        if (ledgerAfter.totalTokens > ledgerBefore.totalTokens) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      // 晚到结算直入日账本（SSE usage：prompt 30 / completion 20）。
      expect(ledgerAfter.totalPrompt - ledgerBefore.totalPrompt, 30,
          reason: '晚到用量必须进 UsageLedger 日账本（spawn 快照口径）');
      expect(ledgerAfter.totalCompletion - ledgerBefore.totalCompletion, 20,
          reason: '晚到 completion 同样入账');
      // 不写"当前轮"桶：桶值为 0（此前写入会被下轮清零漏计或错轮归因）。
      expect(runner.subagentTurnTokensForTest(sid), (0, 0),
          reason: '轮已收尾，晚到结算不得写会话轮桶');
    });
  });
}
