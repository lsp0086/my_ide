// B1 子 Agent 并发闸回归：
// 1) 同会话在途满 3 且本轮名额已尽时新 spawn 被拒（明确文案）；
// 2) 上一轮孤儿（staleOrphans>0）仍在途时，新轮名额未尽不误拒新 spawn
//    （新轮不被孤儿饿死）；
// 3) 内层拒绝条件括号显式化三档并列（源码口径）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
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

/// 按调用序回放脚本的假客户端：记录每次请求收到的 messages 供断言；
/// done 事件自动补 terminated（与真实协议形态一致）。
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
              done: true,
              terminated: true,
            )
          : event;
    }
  }
}

AgentStreamEvent _asyncSpawn(String id, String task) => AgentStreamEvent(
  toolCall: AgentToolCall(
    id: id,
    name: 'spawn_subagent',
    arguments: {
      'task': task,
      'files': const <String>[],
      'async': true,
      'spawnId': id,
    },
  ),
);

/// 挂起型回环端点：接流后延迟 [delay] 直接销毁连接——异步子 Agent 的请求
/// 长期挂在底层，runtime 留在 _activeSubagents（孤儿/在途场景复现前提）。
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

/// 收尾：先强关挂起端点让在途异步子 Agent 的连接立即断开（run 抛错走
/// finally 回收句柄），再取消并等待句柄排空，最后 dispose——否则迟到的
/// finally 会在已 dispose 的 runner 上 notifyListeners。
Future<void> _drainAndDispose(
  AgentRunner runner,
  CheckpointStore cps,
  ChatStore chats,
  Directory dir,
  HttpServer server,
) async {
  try {
    await server.close(force: true);
  } catch (_) {}
  try {
    runner.requestCancel();
  } catch (_) {}
  var waited = 0;
  while (runner.activeSubagentsCountForTest > 0 && waited < 150) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
    waited++;
  }
  runner.dispose();
  cps.dispose();
  chats.dispose();
  try {
    await dir.delete(recursive: true);
  } catch (_) {}
}

void main() {
  setUpAll(() async {
    // 子 Agent run() 会触碰 SkillManager/SettingsStore，未初始化即崩。
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  test('同会话在途满 3 且本轮名额已尽：第 4 个 spawn 被拒且文案明确', () async {
    // 同轮连发 4 个异步 spawn：前 3 个占满本轮名额（在途 3），第 4 个被拒。
    final client = _ScriptedClient([
      [_asyncSpawn('c1', '调研任务甲'), AgentStreamEvent(done: true)],
      [_asyncSpawn('c2', '调研任务乙'), AgentStreamEvent(done: true)],
      [_asyncSpawn('c3', '调研任务丙'), AgentStreamEvent(done: true)],
      [_asyncSpawn('c4', '调研任务丁'), AgentStreamEvent(done: true)],
      [AgentStreamEvent(content: '收尾', done: true)],
    ]);
    final server = await _hangThenDrop(delay: const Duration(seconds: 6));
    final dir = await Directory.systemTemp.createTemp('quota-same-turn-');
    final chats = ChatStore();
    final cps = CheckpointStore();
    final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
    addTearDown(() => _drainAndDispose(runner, cps, chats, dir, server));
    await chats.loadForProject(dir.path);
    await chats.newChat();
    final sid = chats.active!.id;
    await runner.run(
      sessionId: sid,
      userText: '连续派生',
      provider: _provider(server.port),
      model: _model(),
      rootPath: dir.path,
    );
    // 前 3 个异步派生在途（挂起端点不会完成），第 4 个被拒。
    final pool = runner.asyncPoolForTest();
    expect(pool.pending, 3, reason: 'B1：同轮仅前 3 个 spawn 拿到名额');
    expect(runner.activeSubagentsCountForTest, 3);
    // 拒绝结果作为 tool 消息进下一跳请求（第 4 个 spawn 所在步的下一跳）。
    final rejected = client.requests
        .expand((req) => req)
        .where((m) => '${m['role']}' == 'tool')
        .map((m) => '${m['content']}')
        .where((c) => c.contains('本轮子 Agent 已达上限'));
    expect(rejected, isNotEmpty, reason: 'B1：第 4 个 spawn 必须带明确拒绝文案回给模型');
  });

  test('上一轮孤儿在途不饿死新轮：新轮名额未尽时新 spawn 放行', () async {
    // 第一轮 3 个异步 spawn 挂起不收敛（轮末即成孤儿），第二轮首个 spawn
    // 面对 ownActive=3、本轮名额 0/3——不得被旧孤儿挡死。
    final client = _ScriptedClient([
      // 第一轮：3 个异步派生 + 收尾。
      [_asyncSpawn('r1-c1', '首轮任务甲'), AgentStreamEvent(done: true)],
      [_asyncSpawn('r1-c2', '首轮任务乙'), AgentStreamEvent(done: true)],
      [_asyncSpawn('r1-c3', '首轮任务丙'), AgentStreamEvent(done: true)],
      [AgentStreamEvent(content: '首轮收尾', done: true)],
      // 第二轮：首个 spawn（新轮名额未用）+ 收尾。
      [_asyncSpawn('r2-c1', '次轮任务甲'), AgentStreamEvent(done: true)],
      [AgentStreamEvent(content: '次轮收尾', done: true)],
      // 第三轮：同样新轮名额，连发 4 个——前 3 个放行、第 4 个被拒。
      [_asyncSpawn('r3-c1', '三轮任务甲'), AgentStreamEvent(done: true)],
      [_asyncSpawn('r3-c2', '三轮任务乙'), AgentStreamEvent(done: true)],
      [_asyncSpawn('r3-c3', '三轮任务丙'), AgentStreamEvent(done: true)],
      [_asyncSpawn('r3-c4', '三轮任务丁'), AgentStreamEvent(done: true)],
      [AgentStreamEvent(content: '三轮收尾', done: true)],
    ]);
    final server = await _hangThenDrop(delay: const Duration(seconds: 6));
    final dir = await Directory.systemTemp.createTemp('quota-orphan-');
    final chats = ChatStore();
    final cps = CheckpointStore();
    final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
    addTearDown(() => _drainAndDispose(runner, cps, chats, dir, server));
    await chats.loadForProject(dir.path);
    await chats.newChat();
    final sid = chats.active!.id;
    await runner.run(
      sessionId: sid,
      userText: '首轮派生',
      provider: _provider(server.port),
      model: _model(),
      rootPath: dir.path,
    );
    expect(runner.asyncPoolForTest().pending, 3, reason: '首轮 3 个异步派生在途');
    // 第二轮：孤儿仍在途（ownActive=3），新轮名额未用。
    await runner.run(
      sessionId: sid,
      userText: '次轮派生',
      provider: _provider(server.port),
      model: _model(),
      rootPath: dir.path,
    );
    // 新轮 spawn 放行：pending 由 3 增到 4；若误拒则仍为 3。
    expect(
      runner.asyncPoolForTest().pending,
      4,
      reason: 'B1：上一轮孤儿不得饿死新轮首个 spawn（新轮名额未尽）',
    );
    // 第三轮仍是新轮名额：孤儿在途不挡前 3 个，第 4 个被本轮名额拒。
    await runner.run(
      sessionId: sid,
      userText: '三轮派生',
      provider: _provider(server.port),
      model: _model(),
      rootPath: dir.path,
    );
    expect(
      runner.asyncPoolForTest().pending,
      7,
      reason: 'B1：三轮前 3 个照常放行（孤儿不叠加进本轮名额）',
    );
    final rejected = client.requests
        .expand((req) => req)
        .where((m) => '${m['role']}' == 'tool')
        .map((m) => '${m['content']}')
        .where((c) => c.contains('本轮子 Agent 已达上限'));
    expect(rejected, isNotEmpty, reason: 'B1：本轮名额满（3）后仍要拒，闸门不得被孤儿路径旁路');
  });

  test('全局硬顶排队：queued id 可 poll，释放后自动异步执行并取回结果', () async {
    final client = _ScriptedClient([
      [_asyncSpawn('qa1', '甲一'), AgentStreamEvent(done: true)],
      [_asyncSpawn('qa2', '甲二'), AgentStreamEvent(done: true)],
      [_asyncSpawn('qa3', '甲三'), AgentStreamEvent(done: true)],
      [AgentStreamEvent(content: '甲收尾', done: true)],
      [_asyncSpawn('qb1', '乙一'), AgentStreamEvent(done: true)],
      [_asyncSpawn('qb2', '乙二'), AgentStreamEvent(done: true)],
      [_asyncSpawn('qb3', '乙三'), AgentStreamEvent(done: true)],
      [AgentStreamEvent(content: '乙收尾', done: true)],
      [_asyncSpawn('qc1', '丙一'), AgentStreamEvent(done: true)],
      [_asyncSpawn('qc2', '丙二'), AgentStreamEvent(done: true)],
      [_asyncSpawn('qc3', '丙三'), AgentStreamEvent(done: true)],
      [AgentStreamEvent(content: '丙收尾', done: true)],
    ]);
    final server = await HttpServer.bind('127.0.0.1', 0);
    final detachedSockets = <Socket>[];
    var subagentRequests = 0;
    server.listen((req) async {
      subagentRequests++;
      if (subagentRequests <= 8) {
        try {
          detachedSockets.add(await req.response.detachSocket());
        } catch (_) {}
        return;
      }
      req.response.statusCode = 200;
      req.response.headers.contentType = ContentType(
        'text',
        'event-stream',
        charset: 'utf-8',
      );
      void writeChunk(String? content, String? finishReason) {
        final delta = content == null
            ? <String, dynamic>{}
            : <String, dynamic>{'content': content};
        final chunk = {
          'id': 'chatcmpl-queued',
          'object': 'chat.completion.chunk',
          'created': DateTime.now().millisecondsSinceEpoch ~/ 1000,
          'model': 'test-model',
          'choices': [
            {'index': 0, 'delta': delta, 'finish_reason': finishReason},
          ],
        };
        req.response.write('data: ${jsonEncode(chunk)}\n\n');
      }

      writeChunk('queued result', null);
      writeChunk(null, 'stop');
      req.response.write('data: [DONE]\n\n');
      await req.response.close();
    });
    final dir = await Directory.systemTemp.createTemp('quota-global-queue-');
    final chats = ChatStore();
    final cps = CheckpointStore();
    final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
    runner.retryRounds = 0;
    addTearDown(() => _drainAndDispose(runner, cps, chats, dir, server));
    await chats.loadForProject(dir.path);

    Future<void> runSession(String text) async {
      await chats.newChat();
      final sid = chats.active!.id;
      await runner.run(
        sessionId: sid,
        userText: text,
        provider: _provider(server.port),
        model: _model(),
        rootPath: dir.path,
      );
    }

    await runSession('甲会话');
    await runSession('乙会话');
    await runSession('丙会话');

    var requestWaited = 0;
    while (subagentRequests < 8 && requestWaited < 100) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      requestWaited++;
    }
    expect(subagentRequests, 8, reason: '8 个在途子 Agent 均已建立请求');
    expect(
      runner.activeSubagentsCountForTest,
      8,
      reason: '3+3+2 个异步子 Agent 占满全局硬顶，第 9 个应排队',
    );
    final sidC = chats.active!.id;
    final queuedIds = runner.subagentQueuedIdsForTest(sidC);
    expect(queuedIds, hasLength(1));
    final queuedId = queuedIds.single;

    final waiting = await runner.pickAsyncSubagentForTest(
      queuedId,
      dir.path,
      sessionId: sidC,
    );
    expect(waiting?.ok, isFalse);
    expect(waiting?.output, contains('仍在排队'));

    for (final socket in detachedSockets) {
      socket.destroy();
    }
    var waited = 0;
    while (runner.asyncSubagentResultForTest(queuedId) == null &&
        waited < 500) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      waited++;
    }
    expect(
      runner.asyncSubagentResultForTest(queuedId),
      isNotNull,
      reason: '槽位释放后排队任务必须用同一 queued id 执行并入结果池',
    );

    final polled = await runner.pickAsyncSubagentForTest(
      queuedId,
      dir.path,
      sessionId: sidC,
    );
    expect(polled, isNotNull);
    expect(polled!.ok, isTrue, reason: polled.output);
    expect(polled.output, isNot(contains('仍在排队')));
    expect(polled.output, contains('queued result'));
  });

  test('内层拒绝条件括号显式化三档并列（源码口径）', () {
    final src = File('lib/ai/agent_runner_subagents.dart').readAsStringSync();
    expect(src.contains('const globalHardCap = 8;'), isTrue);
    // 三档并列显式：本轮名额 / 本会话在途且名额尽 / 全局硬顶。
    // 迁移：名额由硬编码 3 改为设置项 subagentsPerTurnLimit（0 = 不限），
    // 三档结构与括号仍需显式并列。
    expect(
      RegExp(
        r'turnQuotaFull =\s+perTurnLimit > 0 && '
        r'_subagentsThisTurnOf\(sessionId\) >= perTurnLimit',
      ).hasMatch(src),
      isTrue,
      reason: 'B1：本轮名额档须显式（且走设置 perTurnLimit）',
    );
    expect(
      RegExp(
        r'\(perTurnLimit > 0 &&\s+ownActive >= perTurnLimit &&\s+'
        r'newTurnQuotaLeft <= 0\)',
      ).hasMatch(src),
      isTrue,
      reason: 'B1：ownActive 维度须与 newTurnQuotaLeft 显式组合',
    );
    expect(
      src.contains('(_activeSubagents.length >= globalHardCap)'),
      isTrue,
      reason: 'B1：全局硬顶档须显式括号',
    );
    // 旧的中项写法（staleOrphans 前置使 ownActive 恒不参与）不得残留。
    expect(
      src.contains('staleOrphans > 0 &&'),
      isFalse,
      reason: 'B1：恒假中项（staleOrphans 前置）必须清除',
    );
  });
}
