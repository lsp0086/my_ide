// 断点续跑回归（采纳 Cline task resume / OpenHands convo pause-and-resume）：
// - abort 时该批未收尾的 tool_calls 快照挂到会话上（"可继续"标记），
//   随 gzip 会话文件落盘——重启/新 ChatStore 读回后仍可继续；
// - resume 从首个未完成的工具调用重放：已成功执行的写不重复落盘
//   （外部改过的文件不被续跑覆盖，窄窗口由既有乐观锁/fail-closed 兜底）；
// - resume 次不重复追加 user 消息，请求侧可见重建的 assistant(tool_calls)
//   与真实 tool 结果配对；
// - 回归：中断次版本节点不随对话回退删除（仍可从版本面板恢复）。
// - 无未收尾 tool_calls 的中断（纯文本流被取消）不标记可继续。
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

/// 按请求序回放脚本，并在指定请求的指定事件后回调（模拟"流中途取消"）。
/// done 事件自动补 terminated（协议正常终止形态，防切断自愈多发续写）。
class _HookScriptClient extends AgentClient {
  _HookScriptClient(this.script, {this.midHooks = const {}}) : super();

  final List<List<AgentStreamEvent>> script;

  /// 请求序号 → 该请求每个事件交付后的回调（取消注入点）。
  final Map<int, void Function()> midHooks;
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
              reasoning: event.reasoning,
              toolCall: event.toolCall,
              done: event.done,
              terminated: true,
              promptTokens: event.promptTokens,
              completionTokens: event.completionTokens,
              responseId: event.responseId,
              finishReason: event.finishReason,
            )
          : event;
      // 事件交付后回调：取消发生在 tool_call 增量已入 pendingTools 之后、
      // done 之前——复现"流结束才发现的取消"（未执行项回填中断占位）。
      midHooks[idx]?.call();
    }
  }
}

AgentStreamEvent _toolCall(String id, String name, Map<String, Object?> args) =>
    AgentStreamEvent(
      toolCall: AgentToolCall(id: id, name: name, arguments: args),
    );

/// 跑"步1 写 a.txt 成功 → 步2 流中途取消（b.txt 未执行）"的中断场景，
/// 返回 (runner, client, sessionId, root)。步1/步2 脚本已内置；resume 次
/// 脚本由调用方按需追加（script 为同一 List 实例，直接 add 即可）。
Future<(AgentRunner, _HookScriptClient, String, Directory)> _runInterrupted(
  ChatStore chats,
  CheckpointStore cps,
) async {
  SharedPreferences.setMockInitialValues({
    'agentAutoApprovalRules': jsonEncode([
      {'tool': 'write_file', 'pattern': '', 'action': 'auto', 'enabled': true},
    ]),
  });
  await SettingsStore.init();
  final root = await Directory.systemTemp.createTemp('resume-');
  final script = <List<AgentStreamEvent>>[
    [
      _toolCall('call-a', 'write_file', {'path': 'a.txt', 'content': 'A'}),
      AgentStreamEvent(done: true),
    ],
    [
      _toolCall('call-b', 'write_file', {'path': 'b.txt', 'content': 'B'}),
      AgentStreamEvent(done: true),
    ],
  ];
  late AgentRunner runner;
  final client = _HookScriptClient(
    script,
    midHooks: {
      // 步2（第 2 次请求）：tool_call 事件交付后取消——b.txt 尚未执行。
      1: () => runner.requestCancel(sessionId: _sidOf(chats)),
    },
  );
  runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
  final settings = await SettingsStore.init();
  runner.loadSettings(settings);
  await chats.loadForProject(root.path);
  // 版本库绑定项目根（与 IDE 打开项目同口径）——否则 checkpoint 返 null，
  // ai-edit-step 节点不落盘，中断次版本节点回归无从验证。
  await cps.bindProject(root.path);
  await chats.newChat();
  final sid = chats.active!.id;
  await runner.run(
    sessionId: sid,
    userText: '依次写两个文件',
    provider: _provider(),
    model: _model(),
    rootPath: root.path,
  );
  return (runner, client, sid, root);
}

String _sidOf(ChatStore chats) => chats.active!.id;

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  group('中断后续跑', () {
    late ChatStore chats;
    late CheckpointStore cps;
    late List<AgentRunner> runners;

    setUp(() {
      chats = ChatStore();
      cps = CheckpointStore();
      runners = [];
    });

    tearDown(() async {
      for (final r in runners) {
        r.dispose();
      }
      cps.dispose();
      chats.dispose();
    });

    test('abort 未执行完的 tool_calls：会话标记可继续且快照落盘可跨重启恢复', () async {
      final (runner, _, sid, root) = await _runInterrupted(chats, cps);
      runners.add(runner);
      addTearDown(() => root.deleteSync(recursive: true));

      final session = chats.sessionById(sid)!;
      final cp = session.resumeCheckpoint;
      expect(cp, isNotNull, reason: 'abort 时有未收尾 tool_calls，会话应标记"可继续"');
      expect(cp!.toolCalls.length, 1);
      expect(cp.toolCalls.first.name, 'write_file');
      expect(cp.toolCalls.first.id, 'call-b');
      // 已成功执行的 call-a 不在检查点里（不重放、不重复落盘）。
      expect(cp.executedResults.containsKey('call-a'), isFalse);
      expect(runner.canResumeSession(sid), isTrue);

      // 磁盘事实：a.txt 已写、b.txt 未写。
      expect(File(p.join(root.path, 'a.txt')).readAsStringSync(), 'A');
      expect(File(p.join(root.path, 'b.txt')).existsSync(), isFalse);

      // 中断次以"用户中断"终态收尾，且不带 version 面板之外的回归。
      final last = session.messages.last;
      expect(last.role, 'assistant');
      expect(last.isInterrupted, isTrue);
      expect(last.stopReason, '用户中断');

      // 重启/掉线恢复：新 ChatStore 从 gzip 会话文件读回检查点。
      final chats2 = ChatStore();
      addTearDown(chats2.dispose);
      await chats2.loadForProject(root.path);
      final reloaded = chats2.sessionById(sid)!;
      expect(reloaded.resumeCheckpoint, isNotNull);
      expect(reloaded.resumeCheckpoint!.toolCalls.single.id, 'call-b');
      expect(reloaded.messages.last.isInterrupted, isTrue);
    });

    test('resume 重放 tool 结果严格按原 tool_calls 顺序回填（A、C 已执行）', () async {
      SharedPreferences.setMockInitialValues({});
      await SettingsStore.init();
      final root = await Directory.systemTemp.createTemp('resume-order-');
      addTearDown(() => root.deleteSync(recursive: true));
      File(p.join(root.path, 'a.txt')).writeAsStringSync('A-body');
      File(p.join(root.path, 'b.txt')).writeAsStringSync('B-body');
      File(p.join(root.path, 'c.txt')).writeAsStringSync('C-body');

      await chats.loadForProject(root.path);
      await cps.bindProject(root.path);
      await chats.newChat();
      final runner = AgentRunner(
        chats: chats,
        checkpoints: cps,
        client: _HookScriptClient([]),
      );
      runners.add(runner);
      final settings = await SettingsStore.init();
      runner.loadSettings(settings);

      final messages = <Map<String, dynamic>>[];
      final checkpoint = ChatResumeCheckpoint(
        assistantText: '',
        toolCalls: [
          ChatResumeToolCall(
            id: 'call-a',
            name: 'read_file',
            argsJson: '{"path":"a.txt"}',
          ),
          ChatResumeToolCall(
            id: 'call-b',
            name: 'read_file',
            argsJson: '{"path":"b.txt"}',
          ),
          ChatResumeToolCall(
            id: 'call-c',
            name: 'read_file',
            argsJson: '{"path":"c.txt"}',
          ),
        ],
        executedResults: const {'call-a': 'A-result', 'call-c': 'C-result'},
        createdAt: DateTime.now(),
      );
      final outcome = await runner.replayResumeCheckpoint(
        runSessionId: chats.active!.id,
        checkpoint: checkpoint,
        provider: _provider(),
        model: _model(),
        rootPath: root.path,
        messages: messages,
        touched: <String>[],
        commandRecords: <CommandRecord>[],
        stepVersionIds: <String>[],
        executedOutputs: <String, String>{},
      );
      expect(outcome, isNull);
      final toolMsgs = messages
          .where((m) => m['role'] == 'tool')
          .toList(growable: false);
      expect(
        toolMsgs.map((m) => '${m['tool_call_id']}').toList(),
        ['call-a', 'call-b', 'call-c'],
        reason: 'tool 消息必须与 assistant tool_calls 同序，否则 Anthropic 400',
      );
      expect('${toolMsgs[1]['content']}', contains('B-body'));
    });

    test('resume 从首个未完成工具调用继续：已成功的写不重复落盘', () async {
      final (runner, client, sid, root) = await _runInterrupted(chats, cps);
      runners.add(runner);
      addTearDown(() => root.deleteSync(recursive: true));

      // 外部改过 a.txt：若续跑重放已成功的写，会被覆盖回 'A'。
      File(p.join(root.path, 'a.txt')).writeAsStringSync('A-edited');

      // resume 次脚本：直接终答（工具结果已在 messages 里）。
      client.script.add([
        AgentStreamEvent(content: '续跑完成收尾'),
        AgentStreamEvent(done: true),
      ]);
      final started = await runner.resumeSession(
        sessionId: sid,
        provider: _provider(),
        model: _model(),
        rootPath: root.path,
      );
      expect(started, isTrue);

      // b.txt 由 resume 重放执行；a.txt 保持外部修改（未重复写）。
      expect(File(p.join(root.path, 'b.txt')).readAsStringSync(), 'B');
      expect(File(p.join(root.path, 'a.txt')).readAsStringSync(), 'A-edited');

      final session = chats.sessionById(sid)!;
      // 完成后清除可继续标记。
      expect(session.resumeCheckpoint, isNull);
      expect(runner.canResumeSession(sid), isFalse);

      // resume 次不重复追加 user 消息：user(1) + 中断 assistant + 续跑 assistant。
      expect(session.messages.length, 3);
      expect(session.messages[0].role, 'user');
      expect(session.messages[1].isInterrupted, isTrue);
      expect(session.messages[2].role, 'assistant');
      expect(session.messages[2].text, contains('续跑完成收尾'));

      // resume 请求（第 3 次）携带重建的 assistant(tool_calls) 与真实 tool 结果:
      // 首个 tool 结果是 call-a 的既有产物（不重放），其后是 call-b 的真实结果。
      final resumeRequest = client.requests[2];
      final toolMsgs = resumeRequest.where((m) => m['role'] == 'tool').toList();
      expect(toolMsgs.length, greaterThanOrEqualTo(1));
      // 请求历史里同时带跨轮工具轨迹回放（hist_* 前缀），因此按 id 定位
      // 本次续跑的真实 tool 结果，而不是取末条。
      final bResult = toolMsgs.firstWhere(
        (m) => '${m['tool_call_id']}' == 'call-b',
        orElse: () => throw StateError('续跑请求缺 call-b 的真实 tool 结果'),
      );
      expect('${bResult['content']}', isNot(contains('取消')));
      final assistantToolCallMsg = resumeRequest.firstWhere(
        (m) =>
            m['role'] == 'assistant' &&
            m.containsKey('tool_calls') &&
            (m['tool_calls'] as List).any(
              (c) => '${(c as Map)['id']}' == 'call-b',
            ),
      );
      final calls = assistantToolCallMsg['tool_calls'] as List;
      expect(
        calls.where((c) => '${(c as Map)['id']}' == 'call-b').length,
        1,
        reason: '重建的 assistant(tool_calls) 必须含未完成的 call-b',
      );
      expect(
        calls.any((c) => '${(c as Map)['id']}' == 'call-a'),
        isFalse,
        reason: '已成功执行的 call-a 不得重放',
      );
      // 不重复发送同一提问（resume 无新 user 消息）。
      final userTexts = resumeRequest
          .where((m) => m['role'] == 'user' && m['content'] is String)
          .map((m) => '${m['content']}')
          .where((c) => c.contains('依次写两个文件'))
          .length;
      expect(userTexts, 1);
    });

    test('重启后 resume：新 Store+Runner 从落盘检查点继续执行', () async {
      final (runner, _, sid, root) = await _runInterrupted(chats, cps);
      runners.add(runner);
      addTearDown(() => root.deleteSync(recursive: true));
      // 旧 runner 先行释放（模拟窗口关闭/进程退出）。
      runner.dispose();
      runners.clear();

      File(p.join(root.path, 'a.txt')).writeAsStringSync('A-edited');
      final chats2 = ChatStore();
      addTearDown(chats2.dispose);
      await chats2.loadForProject(root.path);
      final cps2 = CheckpointStore();
      addTearDown(cps2.dispose);
      await cps2.bindProject(root.path);
      final script = <List<AgentStreamEvent>>[
        [AgentStreamEvent(content: '重启后续跑完成'), AgentStreamEvent(done: true)],
      ];
      final client2 = _HookScriptClient(script);
      final runner2 = AgentRunner(
        chats: chats2,
        checkpoints: cps2,
        client: client2,
      );
      runners.add(runner2);
      final settings = await SettingsStore.init();
      runner2.loadSettings(settings);
      final started = await runner2.resumeSession(
        sessionId: sid,
        provider: _provider(),
        model: _model(),
        rootPath: root.path,
      );
      expect(started, isTrue);
      expect(File(p.join(root.path, 'b.txt')).readAsStringSync(), 'B');
      expect(File(p.join(root.path, 'a.txt')).readAsStringSync(), 'A-edited');
      expect(chats2.sessionById(sid)!.resumeCheckpoint, isNull);
    });

    test('回归：中断次版本节点不随对话回退删除（仍可从版本面板恢复）', () async {
      final (runner, _, sid, root) = await _runInterrupted(chats, cps);
      runners.add(runner);
      addTearDown(() => root.deleteSync(recursive: true));

      final session = chats.sessionById(sid)!;
      final last = session.messages.last;
      // 步1 写 a.txt 落了 ai-edit-step 节点并挂在中断次消息上。
      expect(last.afterVersionId, isNotNull);
      final versionId = last.afterVersionId!;
      expect(cps.checkpoints.any((c) => c.id == versionId), isTrue);

      // 对话回退不过滤中断次版本（仅版本面板可恢复）。
      final plan = await chats.planRevert(
        sessionId: sid,
        messageId: last.id,
        mode: ChatRevertMode.toTurn,
      );
      expect(plan, isNotNull);
      expect(plan!.versionIdsToDrop, isEmpty, reason: '中断次版本节点必须保留在链中，不随回退删除');
      // 版本仍在库里（版本面板数据源）。
      expect(cps.checkpoints.any((c) => c.id == versionId), isTrue);
    });

    test('无未收尾 tool_calls 的中断（纯文本流取消）不标记可继续', () async {
      SharedPreferences.setMockInitialValues({});
      await SettingsStore.init();
      final root = await Directory.systemTemp.createTemp('resume-plain-');
      addTearDown(() => root.deleteSync(recursive: true));

      late AgentRunner runner;
      final client = _HookScriptClient(
        [
          [AgentStreamEvent(content: '半截回答'), AgentStreamEvent(done: true)],
        ],
        midHooks: {0: () => runner.requestCancel(sessionId: _sidOf(chats))},
      );
      runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      runners.add(runner);
      final settings = await SettingsStore.init();
      runner.loadSettings(settings);
      await chats.loadForProject(root.path);
      await chats.newChat();
      final sid = chats.active!.id;
      await runner.run(
        sessionId: sid,
        userText: '讲个故事',
        provider: _provider(),
        model: _model(),
        rootPath: root.path,
      );

      final session = chats.sessionById(sid)!;
      expect(session.messages.last.isInterrupted, isTrue);
      // 没有未执行的工具调用 → 无可继续内容。
      expect(session.resumeCheckpoint, isNull);
      expect(runner.canResumeSession(sid), isFalse);
      final started = await runner.resumeSession(
        sessionId: sid,
        provider: _provider(),
        model: _model(),
        rootPath: root.path,
      );
      expect(started, isFalse);
    });
  });
}
