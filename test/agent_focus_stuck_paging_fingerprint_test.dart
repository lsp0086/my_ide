// H1 任务清单回注 / H7 卡死检测 / H8 MCP 超长输出分页续读 / H9 技能指纹激活 回归。
// 校验标准：
// H1：Focus Chain 每 6 条会话消息（含本轮 user）轮首回注 .my_ide/todos.json
//     快照（source="todos" 围栏 system 消息）；首条 user 不注入；步数不足
//     （消息数<7）不注入；prefs agentFocusChain 关闭后不注入。
// H7：同工具+同参数连续失败触发一次性换策略提示（pendingStuckNoticeForTest，
//     下一轮轮首注入即清、不重复）；不同参数重试不误报。
// H8：MCP 输出超 64k 截断时全文落盘归档（注记带路径），mcp_output_read
//     （readMcpOutputPage）分页读全、offset 越界钳制；未超长不落盘。
// H9：SKILL.md front-matter 声明 fingerprints 后，工作区根出现标记文件即
//     自动启用、标记移除自动停用；无 fingerprints 的技能不受影响。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/mcp/mcp_client.dart';
import 'package:my_ide/mcp/mcp_config.dart';
import 'package:my_ide/mcp/mcp_manager.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/skills/skill_manager.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'support/safe_delete.dart';

// ── 通用脚手架 ─────────────────────────────────────────────────────────────

AiProviderConfig _provider() => AiProviderConfig(
      id: 'test-provider',
      name: 'Test',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

AiModelOption _model() => AiModelOption(id: 'test-model');

/// 按调用序回放脚本的假客户端：记录每次请求收到的 messages（done 自动补
/// terminated 标记，避免 runner 的"切断自愈"多发续写请求）。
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
              reasoning: event.reasoning,
              toolCall: event.toolCall,
              done: true,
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

AgentStreamEvent _readCall(String id, String path) => AgentStreamEvent(
      toolCall: AgentToolCall(
        id: id,
        name: 'read_file',
        arguments: {'path': path},
      ),
    );

AgentStreamEvent _plain(String text) =>
    AgentStreamEvent(content: text, done: true);

Future<Directory> _tempDir(String prefix) =>
    Directory.systemTemp.createTemp(prefix);

/// 请求里 role=system 且正文命中 [needle] 的消息。
Iterable<Map<String, dynamic>> _systemMsgsContaining(
  List<Map<String, dynamic>> request,
  String needle,
) => request.where(
    (m) => '${m['role']}' == 'system' && '${m['content']}'.contains(needle));

// ── H8 MCP 假进程 ──────────────────────────────────────────────────────────

/// 假 stdin：writeln 捕获请求行并回调测试侧「server」。
class _FakeStdinSink implements IOSink {
  _FakeStdinSink(this.onLine);

  final void Function(String line) onLine;
  final List<String> lines = [];

  @override
  void writeln([Object? obj = '']) {
    final s = '$obj';
    lines.add(s);
    final line = s.endsWith('\n') ? s.substring(0, s.length - 1) : s;
    if (line.isNotEmpty) onLine(line);
  }

  @override
  Future<void> flush() => Future<void>.value();

  @override
  Encoding get encoding => utf8;
  @override
  set encoding(Encoding value) {}

  @override
  void write(Object? obj) => writeln(obj);
  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      writeln(objects.join(separator));
  @override
  void writeCharCode(int charCode) => writeln(String.fromCharCode(charCode));
  @override
  void add(List<int> data) => writeln(utf8.decode(data, allowMalformed: true));
  @override
  void addError(Object error, [StackTrace? stackTrace]) {}
  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final chunk in stream) {
      add(chunk);
    }
  }

  @override
  Future<void> close() async {}
  @override
  Future<void> get done => Future<void>.value();
}

/// 假 MCP server 进程：initialize/tools/list 正常应答；tools/call 按工具名
/// 回文本（big → 70k 超长输出触发 64k 截断；short → 短输出不截断）。
class _FakeMcpProcess implements Process {
  final stdoutCtrl = StreamController<List<int>>();
  final stderrCtrl = StreamController<List<int>>();
  final _exitCode = Completer<int>();
  final requests = <Map<String, dynamic>>[];

  /// tools/call 收到的调用记录（工具名 → 参数）。
  final calls = <String, Map<String, dynamic>>{};

  @override
  late final _FakeStdinSink stdin = _FakeStdinSink(_onRequest);

  @override
  Stream<List<int>> get stdout => stdoutCtrl.stream;
  @override
  Stream<List<int>> get stderr => stderrCtrl.stream;
  @override
  Future<int> get exitCode => _exitCode.future;
  @override
  int get pid => 424243;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    if (!_exitCode.isCompleted) _exitCode.complete(0);
    return true;
  }

  void _reply(Object? id, Map<String, dynamic> result) {
    stdoutCtrl.add(
      utf8.encode('${jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result})}\n'),
    );
  }

  void _onRequest(String line) {
    final Map<String, dynamic> msg;
    try {
      msg = Map<String, dynamic>.from(jsonDecode(line) as Map);
    } catch (_) {
      return;
    }
    requests.add(msg);
    if (!msg.containsKey('id')) return; // notification：不回包
    final method = '${msg['method']}';
    if (method == 'initialize') {
      _reply(msg['id'], {
        'protocolVersion': '2024-11-05',
        'capabilities': <String, dynamic>{},
        'serverInfo': {'name': 'fake-h8', 'version': '0.0.1'},
      });
    } else if (method == 'tools/list') {
      _reply(msg['id'], {
        'tools': [
          {
            'name': 'big',
            'description': '超长输出工具',
            'inputSchema': {'type': 'object', 'properties': <String, dynamic>{}},
          },
          {
            'name': 'short',
            'description': '短输出工具',
            'inputSchema': {'type': 'object', 'properties': <String, dynamic>{}},
          },
        ],
      });
    } else if (method == 'tools/call') {
      final name = '${(msg['params'] as Map)['name']}';
      calls[name] = Map<String, dynamic>.from(
        ((msg['params'] as Map)['arguments'] as Map?) ??
            <String, dynamic>{},
      );
      final body = 'x' * (70 * 1024);
      final text = name == 'big' ? '${body}TAIL-MARKER-END' : 'pong';
      _reply(msg['id'], {
        'content': [
          {'type': 'text', 'text': text},
        ],
      });
    } else {
      _reply(msg['id'], <String, dynamic>{});
    }
  }
}

void main() {
  setUpAll(() async {
    // run()/SkillManager/McpManager 路径会触碰 SettingsStore，未初始化即崩。
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  tearDown(() async {
    // 静态开关与 prefs 复位，防用例间泄漏。
    AgentRunner.focusChainEnabled = true;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('agentFocusChain');
  });

  // ── H1 任务清单回注（Focus Chain）───────────────────────────────────────
  group('H1 任务清单回注', () {
    test('纯函数：第 7/13 条回注，首条与不足间隔不回注，开关与间隔可覆盖', () {
      // 默认间隔 6：count>1 且 (count-1)%6==0。
      expect(todosReinjectDueForTest(7), isTrue, reason: '第 4 轮（7 条）回注');
      expect(todosReinjectDueForTest(13), isTrue, reason: '第 7 轮（13 条）回注');
      expect(todosReinjectDueForTest(1), isFalse, reason: '首条 user 不注入');
      expect(todosReinjectDueForTest(2), isFalse);
      expect(todosReinjectDueForTest(6), isFalse, reason: '不足 6 步不注入');
      expect(todosReinjectDueForTest(8), isFalse);
      // 开关关闭：任意条数不回注。
      expect(todosReinjectDueForTest(7, enabled: false), isFalse);
      expect(todosReinjectDueForTest(13, enabled: false), isFalse);
      // 间隔 <=0 视为关闭；自定义间隔生效。
      expect(todosReinjectDueForTest(7, interval: 0), isFalse);
      expect(todosReinjectDueForTest(7, interval: -1), isFalse);
      expect(todosReinjectDueForTest(4, interval: 3), isTrue);
      expect(todosReinjectDueForTest(1, interval: 3), isFalse);
    });

    test('runner：第 4 轮（第 7 条消息）注入 todo 快照，前 3 轮不注入', () async {
      final dir = await _tempDir('h1-focus-');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      // todo_write 落盘格式：[{id, content, status}]——TASK-LIST：按会话
      // 隔离，落盘 .my_ide/todos/<sid>.json（Focus Chain 回注读会话桶）。
      final chats = ChatStore();
      final cps = CheckpointStore();
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;
      Directory('${dir.path}/.my_ide/todos').createSync(recursive: true);
      File(
        '${dir.path}/.my_ide/todos/${todoSessionFileName(sid)}',
      ).writeAsStringSync(
        jsonEncode([
          // 全 completed：带 pending 项会触发「清单未完成同轮续做」，
          // 本用例只验证 Focus Chain 回注节拍，故清单保持已完成。
          // 文案须避开「测试/回归/验证/校验/自检/analyze/诊断」：已完成项含
          // 这些词会命中完成证据闸门（AgentVerificationGate），本轮没有对应
          // 成功轨迹时会追加「完成证据不足」nudge 并继续续跑，轮次节拍被打乱
          // （4 轮变 15 次请求）。证据闸门本身由 agent_verification_gate_test
          // 单测覆盖，这里不需要重复。
          {'id': 't1', 'content': '重构读取入口', 'status': 'completed'},
          {'id': 't2', 'content': '整理临时脚本', 'status': 'completed'},
        ]),
      );

      // 4 轮纯文本应答：run N 结束后会话消息数 2N，第 N 轮轮首（含本轮
      // user）消息数 2N-1 → 第 4 轮为 7 条 → 回注。
      final client = _ScriptedClient([
        [_plain('第1步完成')],
        [_plain('第2步完成')],
        [_plain('第3步完成')],
        [_plain('第4步完成')],
        [_plain('不应到达')],
      ]);
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      addTearDown(() async {
        runner.dispose();
        cps.dispose();
        chats.dispose();
      });

      for (var i = 1; i <= 4; i++) {
        await runner.run(
          sessionId: sid,
          userText: '任务第 $i 段',
          provider: _provider(),
          model: _model(),
          rootPath: dir.path,
        );
      }

      expect(client.requests, hasLength(4));
      // 消息数 1/3/5（均 <7 或不满足 (n-1)%6==0）：不注入 todo 快照。
      for (var i = 0; i < 3; i++) {
        expect(
          _systemMsgsContaining(client.requests[i], '【当前待办】'),
          isEmpty,
          reason: '第 ${i + 1} 轮（消息数 ${2 * i + 1}）不得注入 todo 快照',
        );
        expect(
          _systemMsgsContaining(client.requests[i], 'source="todos"'),
          isEmpty,
        );
      }
      // 第 4 轮（消息数 7 = 1+6）：轮首 system 注入围栏化 todo 快照。
      final injected = _systemMsgsContaining(client.requests[3], '【当前待办】');
      expect(injected, hasLength(1), reason: 'H1：第 4 轮必须回注 todo 快照');
      final block = '${injected.single['content']}';
      expect(block, contains('source="todos"'), reason: 'H1：todo 块须围栏化');
      expect(block, contains('[x] 重构读取入口'), reason: 'H1：completed 标记同口径');
      expect(block, contains('[x] 整理临时脚本'), reason: 'H1：completed 标记同口径');
    });

    test('runner：prefs agentFocusChain 关闭后同场景不注入', () async {
      final dir = await _tempDir('h1-focus-off-');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      Directory('${dir.path}/.my_ide').createSync(recursive: true);
      // 用户关闭开关（每轮 _prepareTurnState 从 prefs 同步静态开关，
      // 需先挂 SettingsStore——与 agentLoopDetectThreshold 同接线）。
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('agentFocusChain', false);
      addTearDown(() => prefs.remove('agentFocusChain'));

      final client = _ScriptedClient([
        [_plain('第1步完成')],
        [_plain('第2步完成')],
        [_plain('第3步完成')],
        [_plain('第4步完成')],
      ]);
      final chats = ChatStore();
      final cps = CheckpointStore();
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;
      // TASK-LIST：会话桶待办（开关关闭场景同样按会话口径落种）。
      Directory('${dir.path}/.my_ide/todos').createSync(recursive: true);
      File(
        '${dir.path}/.my_ide/todos/${todoSessionFileName(sid)}',
      ).writeAsStringSync(
        jsonEncode([
          // 全 completed：pending 项会触发同轮续做，本用例只验开关关闭不注入。
          {'id': 't1', 'content': '重构读取入口', 'status': 'completed'},
        ]),
      );
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      addTearDown(() async {
        runner.dispose();
        cps.dispose();
        chats.dispose();
      });
      runner.loadSettings(SettingsStore.instance);

      for (var i = 1; i <= 4; i++) {
        await runner.run(
          sessionId: sid,
          userText: '任务第 $i 段',
          provider: _provider(),
          model: _model(),
          rootPath: dir.path,
        );
      }

      expect(client.requests, hasLength(4));
      expect(
        AgentRunner.focusChainEnabled,
        isFalse,
        reason: 'H1：轮首已从 prefs 同步关闭开关',
      );
      for (var i = 0; i < 4; i++) {
        expect(
          _systemMsgsContaining(client.requests[i], '【当前待办】'),
          isEmpty,
          reason: 'H1：开关关闭后第 ${i + 1} 轮不得注入 todo 快照',
        );
      }
    });
  });

  // ── H7 卡死检测（OpenHands Stuck Detector 本地化）───────────────────────
  group('H7 卡死检测', () {
    test('纯守卫：同 key 连败第 3 次触发（输出互异）；不同 key 重试不误报', () {
      final circuit = AgentFailureCircuit();
      AgentToolResult failed(String output) =>
          AgentToolResult(ok: false, output: output);
      // 同工具+同参数（同 key）、错误输出互异：第 3 次才触发（≥3 口径）。
      expect(
        circuit.record(key: 'read_file::{"path":"a"}', result: failed('e1')),
        isFalse,
      );
      expect(
        circuit.record(key: 'read_file::{"path":"a"}', result: failed('e2')),
        isFalse,
        reason: '同 key 连败 2 次（输出不同）不触发',
      );
      expect(
        circuit.record(key: 'read_file::{"path":"a"}', result: failed('e3')),
        isTrue,
        reason: '同 key 连败第 3 次触发熔断',
      );
      // 成功即重置。
      expect(
        circuit.record(
          key: 'read_file::{"path":"a"}',
          result: AgentToolResult(ok: true, output: 'ok'),
        ),
        isFalse,
      );
      expect(circuit.consecutiveFailures, 0);
      // 不同参数重试（换 key）：每次重新起算，永不误报。
      final fresh = AgentFailureCircuit();
      for (var i = 0; i < 5; i++) {
        expect(
          fresh.record(key: 'read_file::{"path":"f$i"}', result: failed('err')),
          isFalse,
          reason: '换参重试不累计同 key 连败（第 ${i + 1} 次）',
        );
        expect(fresh.consecutiveFailures, 1);
      }
    });

    test('纯守卫：零进展重复 4 次触发一次、交替循环触发、换参不误报', () {
      // 模式 c：同指纹连续 ≥4 次零进展（低于 F4 熔断线 5，先软提示）。
      final guard = AgentLoopGuard(threshold: 5);
      expect(guard.record('fp-a'), 1);
      expect(guard.record('fp-a'), 2);
      expect(guard.record('fp-a'), 3);
      expect(guard.stuckNoProgressTripped, isFalse, reason: '3 次未达阈值');
      expect(guard.record('fp-a'), 4);
      expect(guard.stuckNoProgressTripped, isTrue, reason: '第 4 次触发零进展');
      expect(guard.stuckReason, '零进展重复');
      expect(guard.stuckTripped, isTrue);
      // 闩锁一次性：继续同指纹不再重复置位（提示只发一次的守卫侧前提）。
      guard.record('fp-a');
      expect(guard.stuckReason, '零进展重复');
      // 模式 b：5 步内同对事件交替 X,Y,X,Y。
      final alt = AgentLoopGuard(threshold: 5);
      alt.record('x');
      alt.record('y');
      alt.record('x');
      expect(alt.stuckTripped, isFalse);
      alt.record('y');
      expect(alt.stuckTripped, isTrue, reason: 'X,Y,X,Y 判交替循环');
      expect(alt.stuckReason, '交替循环');
      // 非交替序列（X,Y,X,Z）不误报。
      final notAlt = AgentLoopGuard(threshold: 5);
      notAlt.record('x');
      notAlt.record('y');
      notAlt.record('x');
      notAlt.record('z');
      expect(notAlt.stuckTripped, isFalse, reason: '非同对交替不触发');
      // 不同参数重试（指纹各异）既不零进展也不交替。
      final varied = AgentLoopGuard(threshold: 5);
      for (var i = 0; i < 8; i++) {
        varied.record('fp-$i');
      }
      expect(varied.stuckTripped, isFalse, reason: '换参重试不得误报卡死');
    });

    test('runner：同工具同参数连败触发一次性卡死提示，下轮注入即清不重复', () async {
      final dir = await _tempDir('h7-stuck-');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      // 失败熔断默认关闭（用户口径：不设默认硬限制），显式开启同输出线 2。
      await SettingsStore.instance.setInt('agentCircuitSameOutputLimit', 2);
      addTearDown(
        () => SettingsStore.instance.setInt('agentCircuitSameOutputLimit', 0),
      );
      final missing = p.join(dir.path, 'no-such-file.txt');
      // 同 read_file + 同路径连败：失败输出恒同 → 失败熔断按同输出提前线
      // （≥2）判定，stopReason '连续失败熔断' 后本轮即停。轮 2/3 各为单步
      // 纯文本轮（提示按轮注入，注入轮的每步 system 均携带属预期）。
      final client = _ScriptedClient([
        [_readCall('c1', missing), AgentStreamEvent(done: true)],
        [_readCall('c2', missing), AgentStreamEvent(done: true)],
        [_plain('已完成，收工')],
        [_plain('再收工')],
      ]);
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      addTearDown(() async {
        runner.dispose();
        cps.dispose();
        chats.dispose();
      });
      runner.loadSettings(SettingsStore.instance);
      expect(runner.circuitSameOutputLimit, 2);
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;

      // 第 1 轮：连败熔断 → 会话待注入卡死提示置位（一次）。
      await runner.run(
        sessionId: sid,
        userText: '反复读缺失文件',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      expect(
        chats.sessionById(sid)!.messages.last.stopReason,
        '连续失败熔断',
        reason: 'H7：同工具同参数连败必须走失败熔断',
      );
      expect(
        runner.pendingStuckNoticeForTest(sid),
        AgentRunner.stuckChangeStrategyNotice,
        reason: 'H7：熔断后必须置一次性换策略提示',
      );

      // 第 2 轮：轮首消费提示（注入即清），本轮干净完成不再置位。
      await runner.run(
        sessionId: sid,
        userText: '继续',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      final stuckMsgs =
          _systemMsgsContaining(client.requests[2], '【卡死检测】').toList();
      expect(stuckMsgs, hasLength(1), reason: 'H7：提示必须恰好注入一次');
      expect(
        '${stuckMsgs.single['content']}',
        contains('source="stuck-detector"'),
        reason: 'H7：提示须按不可信来源围栏注入',
      );
      expect(
        runner.pendingStuckNoticeForTest(sid),
        isNull,
        reason: 'H7：提示取走即清',
      );

      // 第 3 轮：干净完成轮不重复提示。
      await runner.run(
        sessionId: sid,
        userText: '再继续',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      expect(
        _systemMsgsContaining(client.requests[3], '【卡死检测】'),
        isEmpty,
        reason: 'H7：已消费的提示不得重复注入',
      );
      expect(runner.pendingStuckNoticeForTest(sid), isNull,
          reason: 'H7：干净完成轮不重新置位提示');
    });

    test('runner：不同参数连败不触发卡死提示', () async {
      final dir = await _tempDir('h7-stuck-varied-');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      // 3 次 read_file 均失败但路径互异：失败熔断换 key 重新起算、循环
      // 守卫指纹各异（无零进展/交替）→ 本轮正常完成，不置卡死提示。
      final client = _ScriptedClient([
        [_readCall('c1', p.join(dir.path, 'm1.txt')), AgentStreamEvent(done: true)],
        [_readCall('c2', p.join(dir.path, 'm2.txt')), AgentStreamEvent(done: true)],
        [_readCall('c3', p.join(dir.path, 'm3.txt')), AgentStreamEvent(done: true)],
        [_plain('三次都失败，放弃该路线')],
      ]);
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      addTearDown(() async {
        runner.dispose();
        cps.dispose();
        chats.dispose();
      });
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;

      await runner.run(
        sessionId: sid,
        userText: '换着路径试读',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );

      expect(client.requests, hasLength(4), reason: '换参重试不得提前熔断');
      expect(
        chats.sessionById(sid)!.messages.last.stopReason,
        '完成',
        reason: 'H7：不同参数连败不得触发失败熔断',
      );
      expect(
        runner.pendingStuckNoticeForTest(sid),
        isNull,
        reason: 'H7：换参重试不得误报卡死',
      );
    });
  });

  // ── H8 MCP 超长输出分页续读 ─────────────────────────────────────────────
  group('H8 MCP 超长输出分页续读', () {
    late Directory outputsDir;
    setUp(() {
      outputsDir = Directory.systemTemp.createTempSync('h8-outputs-');
      McpManager.mcpOutputsDirOverrideForTest = outputsDir;
    });
    tearDown(() async {
      McpManager.mcpOutputsDirOverrideForTest = null;
      McpSession.processFactoryForTest = null;
      // 清理单例登记的测试 server，防泄漏到其他用例。
      final manager = McpManager.instance;
      for (final s in manager.servers.toList()) {
        try {
          await manager.remove(s.id);
        } catch (_) {}
      }
      try {
        if (await outputsDir.exists()) {
          await outputsDir.delete(recursive: true);
        }
      } catch (_) {}
    });

    Future<McpSession> fakeSession(_FakeMcpProcess fake) async {
      McpSession.processFactoryForTest = (command, args) async => fake;
      final session = McpSession(
        McpServerConfig(id: 'h8-srv', name: 'h8-srv', command: 'fake-mcp'),
      );
      addTearDown(session.disconnect);
      await session.connect().timeout(const Duration(seconds: 10));
      return session;
    }

    test('客户端：超 64k 截断携带全文，短输出 fullOutput 为 null', () async {
      final session = await fakeSession(_FakeMcpProcess());
      final big = await session
          .callTool('big', {})
          .timeout(const Duration(seconds: 10));
      expect(big.ok, isTrue);
      expect(big.output, contains('（MCP 输出过长已截断）'),
          reason: 'H8：超 64k 输出必须截断并标注');
      expect(big.fullOutput, isNotNull, reason: 'H8：截断时必须携带全文');
      expect(big.fullOutput, contains('TAIL-MARKER-END'),
          reason: 'H8：全文含截断后看不到的尾部标记');
      final short = await session
          .callTool('short', {})
          .timeout(const Duration(seconds: 10));
      expect(short.ok, isTrue);
      expect(short.output, 'pong');
      expect(short.fullOutput, isNull, reason: 'H8：未超长不产生全文');
    });

    test('归档：超长输出落盘带注记；未超长（fullOutput null）不落盘', () async {
      // 未超长（fullOutput == null）：不落盘、无注记（先于任何归档执行，
      // 目录尚未创建）。
      final none = await McpManager.archiveTruncatedOutput(
        sessionId: 'sess-h8',
        toolName: 'short',
        result: McpCallResult(ok: true, output: 'pong'),
      );
      expect(none, isNull, reason: 'H8：未超长直接返回 null');
      expect(outputsDir.listSync().whereType<File>(), isEmpty,
          reason: 'H8：未超长不得落盘归档文件');

      // 超长（fullOutput 携带全文）：落盘归档 + 续读注记。
      final full = 'A' * 300 + 'B' * 200;
      final archived = await McpManager.archiveTruncatedOutput(
        sessionId: 'sess-h8',
        toolName: 'big',
        result: McpCallResult(
          ok: true,
          output: '预览…（MCP 输出过长已截断）',
          fullOutput: full,
        ),
      );
      expect(archived, isNotNull, reason: 'H8：超长输出必须归档');
      expect(archived!.note, contains(archived.path));
      expect(archived.note, contains('mcp_output_read'));
      expect(archived.bytes, utf8.encode(full).length);
      final f = File(archived.path);
      expect(await f.exists(), isTrue, reason: 'H8：归档文件必须真实落盘');
      expect(await f.readAsString(), full, reason: 'H8：归档内容与全文一致');
      expect(p.basename(f.path), startsWith('mcp-big-'),
          reason: 'H8：文件名带工具名');
      expect(p.basename(f.path), contains('sess-h8'), reason: 'H8：文件名带会话');
    });

    test('B1 归档读取按字节有界：超过 8MB 拒绝且不整读', () async {
      final dir = await Directory.systemTemp.createTemp('h8-bounded-');
      addTearDown(() {
        try {
          safeDeleteDirSync(dir);
        } catch (_) {}
      });
      final big = File(p.join(dir.path, 'mcp-huge.txt'));
      final sink = big.openWrite();
      final chunk = List<int>.filled(64 * 1024, 97);
      for (var w = 0; w < 8 * 1024 * 1024 + 128; w += chunk.length) {
        sink.add(chunk);
      }
      await sink.flush();
      await sink.close();
      await expectLater(
        McpManager.readMcpOutputPage(big.path),
        throwsA(isA<StateError>()),
        reason: 'B1：超 8MB 归档拒绝整读',
      );
    });

    test('分页：默认页读全、offset 越界钳制空页收尾、limit 钳制、代理对不切半', () async {
      final full = List.generate(5, (i) => 'row-$i;').join() * 4000; // 30000 字符
      final archived = await McpManager.archiveTruncatedOutput(
        sessionId: 'sess-h8',
        toolName: 'big',
        result: McpCallResult(
          ok: true,
          output: '预览',
          fullOutput: full,
        ),
      );
      expect(archived, isNotNull);
      final path = archived!.path;

      // 逐页读全：拼接与全文一致，hasMore/nextOffset 连续推进。
      final pages = <String>[];
      var offset = 0;
      var guard = 0;
      while (guard++ < 20) {
        final r = await McpManager.readMcpOutputPage(path, offset: offset);
        pages.add(r.page);
        expect(r.total, full.length);
        if (!r.hasMore) {
          expect(r.nextOffset, full.length, reason: 'H8：末页 nextOffset 等于全文长度');
          break;
        }
        expect(r.nextOffset, greaterThan(offset));
        offset = r.nextOffset;
      }
      expect(guard, lessThan(20), reason: 'H8：分页必须收敛（默认 20000/页）');
      expect(pages.join(), full, reason: 'H8：分页拼接必须还原全文');
      expect(pages.first.length, McpManager.mcpOutputPageDefaultChars);

      // offset 越界：超出全文钳到 total → 空页收尾不抛错。
      final beyond = await McpManager.readMcpOutputPage(
        path,
        offset: full.length + 100,
      );
      expect(beyond.page, isEmpty);
      expect(beyond.hasMore, isFalse);
      expect(beyond.nextOffset, full.length);
      // 负 offset 钳 0。
      final negative = await McpManager.readMcpOutputPage(path, offset: -5);
      expect(negative.page, full.substring(0, McpManager.mcpOutputPageDefaultChars));

      // limit 钳制：>上限取上限；<1 回默认。
      final capped = await McpManager.readMcpOutputPage(
        path,
        offset: 0,
        limit: 10 * 1024 * 1024,
      );
      expect(capped.page.length, McpManager.mcpOutputPageMaxChars);
      final tiny = await McpManager.readMcpOutputPage(path, offset: 0, limit: 0);
      expect(tiny.page.length, McpManager.mcpOutputPageDefaultChars);

      // 代理对安全：页界落在高代理上时回退 1 个 code unit。
      final emojiFull = '${'a' * 10}😀${'b' * 10}';
      final emojiArchive = await McpManager.archiveTruncatedOutput(
        sessionId: 'sess-h8',
        toolName: 'emoji',
        result: McpCallResult(ok: true, output: 'x', fullOutput: emojiFull),
      );
      final emojiPage = await McpManager.readMcpOutputPage(
        emojiArchive!.path,
        offset: 0,
        limit: 11,
      );
      expect(emojiPage.page, 'a' * 10, reason: 'H8：不在代理对中间截断');
      expect(emojiPage.nextOffset, 10);
      final emojiPage2 = await McpManager.readMcpOutputPage(
        emojiArchive.path,
        offset: emojiPage.nextOffset,
      );
      final tail = 'b' * 10;
      expect(emojiPage2.page, '😀$tail',
          reason: 'H8：下页从代理对起点完整续读');
    });

    test('manager：callQualifiedTool 超长输出携带全文不再双归档（C1 收敛单通道）', () async {
      final fake = _FakeMcpProcess();
      final manager = McpManager.instance;
      McpSession.processFactoryForTest = (command, args) async => fake;
      await manager.upsert(
        McpServerConfig(
          id: 'h8-srv',
          name: 'h8srv',
          enabled: true,
          command: 'node',
        ),
      );
      await manager.connect('h8-srv').timeout(const Duration(seconds: 10));
      expect(manager.sessionOf('h8-srv')!.connected, isTrue);

      // C1（2026-12-22 轮）：callQualifiedTool 曾把全文归档到应用支持
      // 目录 mcp_outputs/ 并附"全文已保存：<绝对路径>"注记，但
      // mcp_output_read 只认工作区 .my_ide/artifacts/ 的 basename——
      // 注记路径恒解析失败（续读死路），且 _execMcpTool 已归档工作区
      // artifacts 并附可解析注记（全文双写、注记矛盾）。现生产路径收敛
      // 为工作区 artifacts 单通道，本层不再归档、不再附注记。
      final big = await manager
          .callQualifiedTool('mcp__h8srv__big', {}, sessionId: 'sess-h8')
          .timeout(const Duration(seconds: 15));
      expect(big.ok, isTrue);
      expect(big.output, contains('（MCP 输出过长已截断）'));
      expect(big.output, isNot(contains('全文已保存：')),
          reason: 'C1：manager 层不再附 mcp_outputs 归档注记');
      expect(big.fullOutput, isNotNull, reason: 'C1：全文仍随结果携带');
      expect(big.fullOutput, contains('TAIL-MARKER-END'));
      expect(fake.calls['big'], isNotNull, reason: 'H8：工具调用真实到达 server');
      // C1：mcp_outputs 目录零新增（双归档死路已删）。
      final bigCount = outputsDir.existsSync()
          ? outputsDir.listSync().whereType<File>().length
          : 0;
      expect(bigCount, 0, reason: 'C1：超长输出调用不得落盘 mcp_outputs');

      // 短输出：原样返回、无归档。
      final short = await manager
          .callQualifiedTool('mcp__h8srv__short', {}, sessionId: 'sess-h8')
          .timeout(const Duration(seconds: 15));
      expect(short.ok, isTrue);
      expect(short.output, 'pong');
      expect(short.output, isNot(contains('全文已保存')));
      final shortCount = outputsDir.existsSync()
          ? outputsDir.listSync().whereType<File>().length
          : 0;
      expect(shortCount, 0, reason: 'C1：未超长调用不新增归档文件');
    });
  });

  // ── H9 技能指纹自动激活 ─────────────────────────────────────────────────
  group('H9 技能指纹激活', () {
    test('纯函数：fingerprints front-matter 流式/块式/标量解析与非法条目丢弃', () {
      expect(
        parseSkillFingerprintsForTest(
          '---\nname: a\ndescription: d\nfingerprints: ["uv.lock", "deno.json"]\n---\nb',
        ),
        ['uv.lock', 'deno.json'],
      );
      expect(
        parseSkillFingerprintsForTest(
          '---\nname: a\ndescription: d\nfingerprints:\n  - uv.lock\n  - deno.json\n---\nb',
        ),
        ['uv.lock', 'deno.json'],
        reason: '块式列表同口径',
      );
      expect(
        parseSkillFingerprintsForTest(
          '---\nname: a\ndescription: d\nfingerprints: uv.lock\n---\nb',
        ),
        ['uv.lock'],
        reason: '流式非列表形态按单标记',
      );
      // 含路径分隔符的条目视为非法丢弃；无字段返回空表。
      expect(
        parseSkillFingerprintsForTest(
          '---\nname: a\ndescription: d\nfingerprints: ["a/b.lock"]\n---\nb',
        ),
        isEmpty,
      );
      expect(
        parseSkillFingerprintsForTest('---\nname: a\ndescription: d\n---\nb'),
        isEmpty,
      );
    });

    test('指纹命中自动启用；标记消失自动停用；无 fingerprints 技能不受影响', () async {
      final root = await _tempDir('h9-fp-');
      addTearDown(() async {
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      });
      // 项目级技能：.my_ide/skills/uv-helper 声明 fingerprints: ["uv.lock"]。
      final uvDir = Directory(
        p.join(root.path, '.my_ide', 'skills', 'uv-helper'),
      );
      await uvDir.create(recursive: true);
      await File(p.join(uvDir.path, 'SKILL.md')).writeAsString(
        '---\nname: uv-helper\ndescription: uv 项目助手\n'
        'fingerprints: ["uv.lock"]\n---\nuv 助手正文\n',
      );
      // 对照技能：无 fingerprints 字段，维持默认启用语义。
      final plainDir = Directory(
        p.join(root.path, '.my_ide', 'skills', 'plain-helper'),
      );
      await plainDir.create(recursive: true);
      await File(p.join(plainDir.path, 'SKILL.md')).writeAsString(
        '---\nname: plain-helper\ndescription: 普通技能\n---\n普通正文\n',
      );
      // 工作区根放 uv.lock 标记。
      final marker = File(p.join(root.path, 'uv.lock'));
      await marker.writeAsString('lock v1\n');

      final mgr = SkillManager.instance;
      final scanBefore = mgr.fingerprintScanCountForTest();
      await mgr.ensureLoaded(workspaceRoot: root.path);
      expect(mgr.fingerprintScanCountForTest(), greaterThan(scanBefore),
          reason: 'H9：新工作区首次加载必须执行标记扫描');

      final uvSkill = mgr.findByName('uv-helper');
      expect(uvSkill, isNotNull, reason: 'H9：声明指纹的技能必须被扫入');
      expect(mgr.fingerprintActiveIdsForTest(), contains(uvSkill!.id),
          reason: 'H9：uv.lock 命中即自动激活');
      expect(mgr.isEnabled(uvSkill), isTrue);
      expect(mgr.enabledSkills.map((s) => s.name), contains('uv-helper'),
          reason: 'H9：激活后进入 enabledSkills');

      final plainSkill = mgr.findByName('plain-helper');
      expect(plainSkill, isNotNull);
      expect(mgr.isEnabled(plainSkill!), isTrue,
          reason: 'H9：无 fingerprints 的技能默认启用不受影响');

      // mtime 复扫去重：根未变且 mtime 未变时 refresh 不重复扫描。
      final countAfterLoad = mgr.fingerprintScanCountForTest();
      await mgr.refresh();
      expect(mgr.fingerprintScanCountForTest(), countAfterLoad,
          reason: 'H9：mtime 未变时复扫去重');

      // 删除标记：自动停用（enabledSkills 移除，但技能列表保留）。
      // Windows 文件时间戳粒度为系统时钟 tick（约 15ms）：同一 tick 内的
      // 增删不改变目录 mtime，mtime 复扫去重会漏检（误判未变更）。删除前
      // 先跨过一个 tick，保证 stat 到的 mtime 必然前进（POSIX 无此问题，
      // 延迟开销仅测试侧）。
      await Future.delayed(const Duration(milliseconds: 50));
      await marker.delete();
      await mgr.refresh();
      expect(mgr.fingerprintActiveIdsForTest(), isNot(contains(uvSkill.id)),
          reason: 'H9：标记全消失即自动停用');
      expect(mgr.isEnabled(uvSkill), isFalse);
      expect(mgr.enabledSkills.map((s) => s.name), isNot(contains('uv-helper')));
      expect(mgr.skills.map((s) => s.name), contains('uv-helper'),
          reason: 'H9：停用技能仍在技能列表（用户可手动管理）');
      expect(mgr.isEnabled(plainSkill), isTrue,
          reason: 'H9：无 fingerprints 技能不受标记移除影响');

      // 重建标记：再次刷新自动恢复启用（同 Windows tick 粒度，重建前也跨 tick）。
      await Future.delayed(const Duration(milliseconds: 50));
      await marker.writeAsString('lock v2\n');
      await mgr.refresh();
      expect(mgr.fingerprintActiveIdsForTest(), contains(uvSkill.id),
          reason: 'H9：标记重新出现即恢复激活');
      expect(mgr.isEnabled(uvSkill), isTrue);
      expect(mgr.enabledSkills.map((s) => s.name), contains('uv-helper'));
      expect(mgr.isEnabled(plainSkill), isTrue);
    });

    test('无标记工作区：声明了 fingerprints 的技能默认停用（不误启用）', () async {
      final root = await _tempDir('h9-fp-absent-');
      addTearDown(() async {
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      });
      final uvDir = Directory(
        p.join(root.path, '.my_ide', 'skills', 'uv-helper'),
      );
      await uvDir.create(recursive: true);
      await File(p.join(uvDir.path, 'SKILL.md')).writeAsString(
        '---\nname: uv-helper\ndescription: uv 项目助手\n'
        'fingerprints:\n  - uv.lock\n---\nuv 助手正文\n',
      );

      final mgr = SkillManager.instance;
      await mgr.ensureLoaded(workspaceRoot: root.path);
      final uvSkill = mgr.findByName('uv-helper');
      expect(uvSkill, isNotNull);
      expect(mgr.fingerprintActiveIdsForTest(), isNot(contains(uvSkill!.id)),
          reason: 'H9：工作区无标记文件时声明技能不得自动启用');
      expect(mgr.isEnabled(uvSkill), isFalse,
          reason: 'H9：声明 fingerprints 后启停完全由标记驱动');
      expect(mgr.enabledSkills.map((s) => s.name), isNot(contains('uv-helper')));
    });
  });
}
