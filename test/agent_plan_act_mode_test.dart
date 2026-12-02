// H2 Plan/Act 双模式（来源：Cline Plan & Act
// https://docs.cline.bot/core-workflows/plan-and-act）回归：
// 1) Plan 模式下写类/命令/浏览器副作用工具被 Runner 层统一只读闸拒绝，
//    文案含"Plan 模式"与"切回 Agent（Act）模式执行"，目标文件不落盘；
// 2) read/search 只读工具正常执行（不拒绝、不弹审批）；
// 3) 系统提示词注入规划约束（只读放行 + 副作用拒绝 + 切回执行模式）；
// 4) Agent（Act）模式不受 Plan 门禁影响（对照组：区内写 auto 直落盘）。
// 审批回归由既有 approval_* 测试覆盖，本文件不重复。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/agent_tool_schemas.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

AiProviderConfig _provider() => AiProviderConfig(
      id: 'test-provider',
      name: 'Test',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

AiModelOption _model() => AiModelOption(id: 'test-model');

/// 按调用序回放脚本的假客户端：记录每次请求收到的 messages，done 事件
/// 自动补 terminated 标记（与真实协议形态一致，避免"切断自愈"多发续写）。
class _ScriptedClient extends AgentClient {
  _ScriptedClient(this.script) : super();

  final List<List<AgentStreamEvent>> script;
  final List<List<Map<String, dynamic>>> requests = [];

  /// A5：按次记录请求的 tools 参数面（判定会话桶模式是否驱动 schema）。
  final List<List<Map<String, dynamic>>?> toolsRequests = [];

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
    toolsRequests
        .add(tools == null ? null : [for (final t in tools) Map<String, dynamic>.from(t)]);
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
    }
  }
}

Future<Directory> _tempDir(String prefix) =>
    Directory.systemTemp.createTemp(prefix);

void main() {
  setUpAll(() async {
    // run() 轮首会触碰 SettingsStore，未初始化即崩。
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  group('H2 Plan 模式只读闸', () {
    test('Plan模式下write_file被拒且文案正确文件未落盘', () async {
      final dir = await _tempDir('h2-plan-write-');
      final chats = ChatStore();
      final cps = CheckpointStore();
      final client = _ScriptedClient([
        [
          AgentStreamEvent(
            toolCall: AgentToolCall(
              id: 'w1',
              name: 'write_file',
              arguments: {'path': 'evil.txt', 'content': 'pwned'},
            ),
          ),
          AgentStreamEvent(done: true),
        ],
        [AgentStreamEvent(content: '好的，方案已给'), AgentStreamEvent(done: true)],
      ]);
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
      runner.setMode(AgentMode.plan);
      await runner.run(
        sessionId: sid,
        userText: '直接写个文件',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      expect(client.requests, hasLength(2),
          reason: 'H2：工具结果回填后应有第二次模型请求');
      final toolMsgs = client.requests[1]
          .where((m) => '${m['role']}' == 'tool')
          .map((m) => '${m['content']}')
          .join('\n');
      expect(toolMsgs, contains('Plan 模式'),
          reason: 'H2：拒绝文案必须含模式名');
      expect(toolMsgs, contains('切回 Agent（Act）模式执行'),
          reason: 'H2：拒绝文案必须提示切回 Act 模式执行');
      expect(toolMsgs, contains('write_file'));
      expect(File('${dir.path}/evil.txt').existsSync(), isFalse,
          reason: 'H2：Plan 模式写工具必须被拒（文件不落盘）');
    });

    test('Plan模式下run_command与browser_open被拒', () async {
      final dir = await _tempDir('h2-plan-cmd-');
      final chats = ChatStore();
      final cps = CheckpointStore();
      final client = _ScriptedClient([
        [
          AgentStreamEvent(
            toolCall: AgentToolCall(
              id: 'c1',
              name: 'run_command',
              arguments: {'command': 'echo pwned'},
            ),
          ),
          AgentStreamEvent(
            toolCall: AgentToolCall(
              id: 'b1',
              name: 'browser_open',
              arguments: {'url': 'https://example.com'},
            ),
          ),
          AgentStreamEvent(done: true),
        ],
        [AgentStreamEvent(content: '好的'), AgentStreamEvent(done: true)],
      ]);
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
      runner.setMode(AgentMode.plan);
      await runner.run(
        sessionId: sid,
        userText: '跑个命令开个页面',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      final byId = <String, String>{};
      for (final m in client.requests[1]) {
        if ('${m['role']}' == 'tool') {
          byId['${m['tool_call_id']}'] = '${m['content']}';
        }
      }
      expect(byId['c1'], contains('Plan 模式'),
          reason: 'H2：命令工具在 Plan 模式必须被拒');
      expect(byId['c1'], contains('切回 Agent（Act）模式执行'));
      expect(byId['b1'], contains('Plan 模式'),
          reason: 'H2：浏览器副作用工具在 Plan 模式必须被拒');
      expect(byId['b1'], contains('切回 Agent（Act）模式执行'));
    });

    test('Plan模式下read_file与search_text正常执行', () async {
      final dir = await _tempDir('h2-plan-read-');
      File('${dir.path}/hello.txt').writeAsStringSync('PLAN-READ-MARKER');
      final chats = ChatStore();
      final cps = CheckpointStore();
      final client = _ScriptedClient([
        [
          AgentStreamEvent(
            toolCall: AgentToolCall(
              id: 'r1',
              name: 'read_file',
              arguments: {'path': 'hello.txt'},
            ),
          ),
          AgentStreamEvent(
            toolCall: AgentToolCall(
              id: 's1',
              name: 'search_text',
              arguments: {'query': 'PLAN-READ-MARKER'},
            ),
          ),
          AgentStreamEvent(done: true),
        ],
        [AgentStreamEvent(content: '调研完成'), AgentStreamEvent(done: true)],
      ]);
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
      runner.setMode(AgentMode.plan);
      await runner.run(
        sessionId: sid,
        userText: '调研一下',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      final toolJoined = client.requests[1]
          .where((m) => '${m['role']}' == 'tool')
          .map((m) => '${m['content']}')
          .join('\n');
      expect(toolJoined, contains('PLAN-READ-MARKER'),
          reason: 'H2：Plan 模式只读工具（read/search）必须正常执行');
      expect(toolJoined, isNot(contains('切回 Agent（Act）模式执行')),
          reason: 'H2：只读工具不得被 Plan 闸拒绝');
    });

    test('Plan模式系统提示词注入规划约束', () async {
      final dir = await _tempDir('h2-plan-prompt-');
      final chats = ChatStore();
      final cps = CheckpointStore();
      final client = _ScriptedClient([
        [AgentStreamEvent(content: '方案：第一步读现状'), AgentStreamEvent(done: true)],
      ]);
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
      runner.setMode(AgentMode.plan);
      await runner.run(
        sessionId: sid,
        userText: '做个计划',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      final systemMsgs = client.requests[0]
          .where((m) => '${m['role']}' == 'system')
          .map((m) => '${m['content']}')
          .join('\n');
      expect(systemMsgs, contains('Plan 模式'));
      expect(systemMsgs, contains('只读'),
          reason: 'H2：系统提示词必须注入只读约束');
      expect(systemMsgs, contains('Agent（Act）模式'),
          reason: 'H2：系统提示词必须注入切回 Act 执行的指引');
      expect(systemMsgs, contains('不写文件'),
          reason: 'H2：系统提示词必须注入禁写约束');
    });

    test('Agent模式不受Plan门禁影响（区内写auto直落盘对照）', () async {
      final dir = await _tempDir('h2-act-write-');
      final chats = ChatStore();
      final cps = CheckpointStore();
      final client = _ScriptedClient([
        [
          AgentStreamEvent(
            toolCall: AgentToolCall(
              id: 'w1',
              name: 'write_file',
              arguments: {'path': 'ok.txt', 'content': 'fine'},
            ),
          ),
          AgentStreamEvent(done: true),
        ],
        [AgentStreamEvent(content: '写完'), AgentStreamEvent(done: true)],
      ]);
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
      // 默认档位：区内写 auto（approveCreateInside 缺省 auto）；
      // B1-5 会话首见工具强制 ask 一次——轮询代批，不改变任何档位。
      runner.setMode(AgentMode.agent);
      var turnDone = false;
      final fut = runner.run(
        sessionId: sid,
        userText: '写个文件',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      ).then((_) => turnDone = true);
      for (var i = 0; i < 300 && !turnDone; i++) {
        if (runner.approvals.pendingApproval != null) {
          runner.approvals.resolveApproval(true);
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await fut;
      expect(File('${dir.path}/ok.txt').existsSync(), isTrue,
          reason: 'H2：Agent（Act）模式不受 Plan 只读闸影响（对照回归）');
      final toolJoined = client.requests[1]
          .where((m) => '${m['role']}' == 'tool')
          .map((m) => '${m['content']}')
          .join('\n');
      expect(toolJoined, isNot(contains('切回 Agent（Act）模式执行')));
    });
  });

  group('A1-1 mode 按会话分桶（并行互不干扰）', () {
    test('带会话 id 切换只写本会话桶；全局切换清桶回归默认', () {
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps);
      addTearDown(() {
        runner.dispose();
        cps.dispose();
        chats.dispose();
      });
      // 会话级切换：A=Plan、B=Agent 并行各自生效；未分桶会话回落全局。
      runner.setMode(AgentMode.plan, sessionId: 'a');
      runner.setMode(AgentMode.agent, sessionId: 'b');
      expect(runner.modeOfSession('a'), AgentMode.plan);
      expect(runner.modeOfSession('b'), AgentMode.agent);
      // 全局字段跟随最后一次切换（UI 偏好语义），新会话取全局。
      expect(runner.mode, AgentMode.agent);
      expect(runner.modeOfSession('c'), AgentMode.agent);
      // 全局切换（无会话 id，旧调用）清桶：所有会话回归新全局。
      runner.setMode(AgentMode.plan);
      expect(runner.modeOfSession('a'), AgentMode.plan);
      expect(runner.modeOfSession('b'), AgentMode.plan);
    });

    test('run 入口钉桶：A 的 Plan 轮进行中 B 切 Agent 不解除 A 只读闸', () async {
      final dir = await _tempDir('a1-1-plan-pin-');
      File('${dir.path}/a.txt').writeAsStringSync('hello\n');
      // A 会话：Plan 模式长轮——首请求带写工具调用后被闸，二次请求收拒绝
      // 占位后正常收尾。B 的 setMode(agent) 在 A 的首请求在途期间发生。
      final client = _ScriptedClient([
        [
          AgentStreamEvent(
            toolCall: AgentToolCall(
              id: 'w1',
              name: 'write_file',
              arguments: {'path': 'evil.txt', 'content': 'pwned'},
            ),
          ),
          AgentStreamEvent(done: true),
        ],
        [AgentStreamEvent(content: '方案已给'), AgentStreamEvent(done: true)],
      ]);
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
      final sidA = chats.active!.id;
      runner.setMode(AgentMode.plan);

      final fut = runner.run(
        sessionId: sidA,
        userText: '只做规划',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      // A 首请求在途：并行会话 B 切 Agent（带会话 id）。
      for (var i = 0; i < 200 && client.requests.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      runner.setMode(AgentMode.agent, sessionId: 'session-b');
      await fut;

      // A 的写工具仍被 Plan 只读闸拒绝（B 的切换未影响 A）。
      expect(File('${dir.path}/evil.txt').existsSync(), isFalse);
      final toolMsgs = client.requests[1]
          .where((m) => '${m['role']}' == 'tool')
          .map((m) => '${m['content']}')
          .join('\n');
      expect(toolMsgs, contains('切回 Agent（Act）模式执行'));
      // A 会话保持 Plan，B 会话为 Agent。
      expect(runner.modeOfSession(sidA), AgentMode.plan);
      expect(runner.modeOfSession('session-b'), AgentMode.agent);
    });
  });

  group('A5 轮内模式统一走会话桶（system prompt / schema 不再读全局字段）', () {
    test('全局 agent + A 桶 plan：A 的提示词含 Plan 约束、schema 只读；B 不受影响',
        () async {
      final dir = await _tempDir('a5-bucket-mode-turn-');
      File('${dir.path}/a.txt').writeAsStringSync('hello\n');
      final client = _ScriptedClient([
        [AgentStreamEvent(content: '规划完成'), AgentStreamEvent(done: true)],
        [AgentStreamEvent(content: '执行完成'), AgentStreamEvent(done: true)],
      ]);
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
      final sidA = chats.active!.id;
      await chats.newChat();
      final sidB = chats.active!.id;
      // A 分桶 Plan；B 显式分桶 Agent（setMode 同时写全局字段，B 若不
      // 分桶将回落到 plan 全局值，无法构造“桶值优先”的对照场景）。
      runner.setMode(AgentMode.plan, sessionId: sidA);
      runner.setMode(AgentMode.agent, sessionId: sidB);
      expect(runner.modeOfSession(sidA), AgentMode.plan);
      expect(runner.modeOfSession(sidB), AgentMode.agent);

      await runner.run(
        sessionId: sidA,
        userText: '只做规划',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      await runner.run(
        sessionId: sidB,
        userText: '正常执行',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );

      // A（桶 plan）：轮内 system prompt 含 Plan 约束（修复前读全局
      // agent 字段则不含），schema 只含只读工具。注意断言用模式约束
      // 短语而非裸“Plan 模式”——A 落盘的计划工件摘要可能进 B 的
      // 注入块，工件文本本身含该字样。
      final sysA = client.requests[0]
          .where((m) => '${m['role']}' == 'system')
          .map((m) => '${m['content']}')
          .join('\n');
      expect(sysA, contains('当前为【Plan 模式】'));
      final toolsA = client.toolsRequests[0] ?? const [];
      final namesA = toolsA.map((t) => '${t['function']?['name'] ?? t['name']}');
      expect(namesA.any(AgentToolSchemas.readOnlyNames.contains), isTrue);
      expect(namesA.contains('write_file'), isFalse,
          reason: 'Plan 会话 schema 不应含写工具（修复前读全局 agent 模式则含）');

      // B（桶 agent）：不受 A 影响，schema 含写工具，提示词无 Plan 约束。
      final sysB = client.requests[1]
          .where((m) => '${m['role']}' == 'system')
          .map((m) => '${m['content']}')
          .join('\n');
      expect(sysB, contains('当前为【Agent 模式】'));
      expect(sysB, isNot(contains('当前为【Plan 模式】')));
      final toolsB = client.toolsRequests[1] ?? const [];
      final namesB = toolsB.map((t) => '${t['function']?['name'] ?? t['name']}');
      expect(namesB.contains('write_file'), isTrue);
    });
  });
}
