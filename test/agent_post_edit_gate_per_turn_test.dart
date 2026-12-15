// B5 post-edit 门禁逐轮触发回归：
// 排队续轮（drain）时中间轮写盘的口观察此前全部丢失——门禁只在 while
// 结束后跑一次且只看末轮 assistant 消息的 files。现在门禁移进轮次循环
// 每轮末尾：中间轮的检查结果由下一轮请求消费，末轮观察留给下次 run。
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
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

AiProviderConfig _provider() => AiProviderConfig(
      id: 'test-provider',
      name: 'Test',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

AiModelOption _model() => AiModelOption(id: 'test-model');

/// 按调用序回放脚本的假客户端：记录每次请求收到的 messages 供断言；
/// [onNthRequest] 在第 n 个请求被服务前回调（用于在途入队制造排队续轮）。
class _ScriptedClient extends AgentClient {
  _ScriptedClient(this.script) : super();

  final List<List<AgentStreamEvent>> script;
  final List<List<Map<String, dynamic>>> requests = [];
  void Function(int requestIndex)? onNthRequest;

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
    onNthRequest?.call(idx + 1);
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

AgentStreamEvent _writeCall(String id, String path, String content) =>
    AgentStreamEvent(
      toolCall: AgentToolCall(
        id: id,
        name: 'write_file',
        arguments: {'path': path, 'content': content},
      ),
    );

/// 请求里全部消息文本（post-edit 观察经系统提示注入，不限 user 角色）。
String _allTextOf(List<Map<String, dynamic>> request) =>
    request.map((m) => '${m['content']}').join('\n');

void main() {
  setUp(() {
    // write_file 显式 auto 规则：直落盘（与 lint 回归同口径）。
    SharedPreferences.setMockInitialValues({
      'agentAutoApprovalRules': jsonEncode([
        {'tool': 'write_file', 'pattern': '', 'action': 'auto', 'enabled': true},
      ]),
    });
    return SettingsStore.init();
  });

  test('B5 排队续轮两轮写盘：两轮都跑 post-edit 门禁（中间轮不丢观察）',
      () async {
    final client = _ScriptedClient([
      // 第一轮步1：写 lib/a.dart；步2：收尾文本（轮末跑门禁）。
      [_writeCall('w1', 'lib/a.dart', 'v1'), AgentStreamEvent(done: true)],
      [AgentStreamEvent(content: '首轮完成', done: true)],
      // 第二轮（排队追问触发）步1：写 lib/b.dart；步2：收尾文本。
      [_writeCall('w2', 'lib/b.dart', 'v2'), AgentStreamEvent(done: true)],
      [AgentStreamEvent(content: '次轮完成', done: true)],
    ]);
    final dir = await Directory.systemTemp.createTemp('b5-per-turn-');
    await Directory(p.join(dir.path, 'lib')).create(recursive: true);
    await Directory(p.join(dir.path, '.my_ide')).create(recursive: true);
    // postEdit 配置：成功有输出的命令（echo）→ 作为观察注入下一轮。
    await File(p.join(dir.path, '.my_ide', 'config.json')).writeAsString(
      jsonEncode({
        'postEdit': {'command': 'echo', 'args': ['gate-check']},
      }),
    );
    final chats = ChatStore();
    final cps = CheckpointStore();
    final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
    runner.loadSettings(SettingsStore.instance);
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
    // 末步（第 2 个请求）流内在途入队：工具步边界的"运行中转向"已过，
    // 轮末 drain 才会把它消费成第二轮（中间轮）。
    client.onNthRequest = (n) {
      if (n == 2) runner.queueMessage('继续改下一个文件', sessionId: sid);
    };
    await runner.run(
      sessionId: sid,
      userText: '改文件',
      provider: _provider(),
      model: _model(),
      rootPath: dir.path,
    );
    // ignore: avoid_print
    print('B5 REQS=${client.requests.length} Q=${runner.pendingQueueOf(sid)} MSGS=${chats.sessionById(sid)!.messages.map((m) => "${m.role}[${m.stopReason}]:${m.text}").toList()}');
    expect(client.requests.length, greaterThanOrEqualTo(4),
        reason: '两轮各两步：排队追问必须续轮');
    // 中间轮（第二轮）首步请求携带首轮门禁观察（a.dart）——证明门禁在
    // 首轮末尾跑过并被下一轮消费。
    final secondTurnFirstStep = _allTextOf(client.requests[2]);
    expect(secondTurnFirstStep, contains('post-edit'),
        reason: 'B5：首轮门禁观察必须进第二轮请求');
    expect(secondTurnFirstStep, contains('lib/a.dart'),
        reason: 'B5：观察须带本轮（首轮）改动文件清单');
    expect(secondTurnFirstStep, contains('gate-check'));
    // 末轮（第二轮）门禁同样跑过：观察留存待下次 run 消费，且带本轮
    // （第二轮）的改动文件——证明门禁逐轮触发而非只看末轮一次。
    final tailNotice = runner.pendingPostEditNoticeForTest(sid);
    expect(tailNotice, isNotNull,
        reason: 'B5：末轮门禁也必须执行（此前整轮只跑一次）');
    expect(tailNotice!, contains('lib/b.dart'),
        reason: 'B5：末轮观察须带本轮改动文件');
  });

  test('B5 源码口径：门禁调用位于轮次循环内而非 while 外', () {
    final runSrc = File('lib/ai/agent_runner_run.dart').readAsStringSync();
    final loopIdx = runSrc.indexOf('while (true) {');
    expect(loopIdx, greaterThan(0));
    final gateIdx = runSrc.indexOf('await _runPostEditGate(runSessionId');
    expect(gateIdx, greaterThan(loopIdx),
        reason: 'B5：门禁调用必须在轮次循环内');
    // 轮末点：紧接 _runAgentTurn 返回之后。
    final turnIdx = runSrc.indexOf('final turnStopReason = await _runAgentTurn(');
    expect(turnIdx, greaterThan(loopIdx));
    expect(gateIdx, greaterThan(turnIdx),
        reason: 'B5：门禁须在每轮 AgentTurn 返回后的轮末点调用');
    // while 外不得再保留整轮一次的调用。
    final afterLoop = runSrc.indexOf('// A13：会话已删时静默收尾');
    expect(afterLoop, greaterThan(gateIdx));
    expect(
      runSrc.substring(afterLoop).contains('await _runPostEditGate('),
      isFalse,
      reason: 'B5：while 外的整轮一次性调用必须移除（避免两处重复跑）',
    );
  });
}