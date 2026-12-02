// F5 回归：子 Agent 调研留痕——spawnId/任务/摘要/token 会话内可检索、
// 可引用（不重跑）、异步崩溃后仍可查；UI 面板读取口径。
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/ai/approval_gate.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/subagent_research_store.dart';
import 'package:my_ide/ai/tool_registry.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

AiProviderConfig _provider({String baseUrl = 'http://127.0.0.1'}) =>
    AiProviderConfig(
      id: 'test-provider',
      name: 'Test',
      baseUrl: baseUrl,
      fullUrl: true,
    );

AiModelOption _model() => AiModelOption(id: 'test-model');

/// 按调用序回放脚本的假客户端（父循环用；子 Agent 的默认 client 走 SSE 桩）。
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
    final idx = _requests;
    _requests += 1;
    if (idx >= script.length) return;
    for (final event in script[idx]) {
      yield event.done && !event.terminated
          ? AgentStreamEvent(
              content: event.content,
              toolCall: event.toolCall,
              done: event.done,
              terminated: true,
              promptTokens: event.promptTokens,
              completionTokens: event.completionTokens,
              responseId: event.responseId,
            )
          : event;
    }
  }

  int _requests = 0;
}

AgentStreamEvent _spawnCall(String task, {String id = 'call-spawn'}) =>
    AgentStreamEvent(
      toolCall: AgentToolCall(
        id: id,
        name: 'spawn_subagent',
        arguments: {'task': task},
      ),
    );

AgentStreamEvent _text(String text) => AgentStreamEvent(content: text);

AgentStreamEvent _done() => AgentStreamEvent(done: true);

/// 本地回环 SSE 桩：子 Agent 默认 client 直连 provider.baseUrl，回一次
/// 内容即完成（带 usage，供 token 留痕断言）。
Future<HttpServer> _startSseStub(List<String> bodies) async {
  final server = await HttpServer.bind('127.0.0.1', 0);
  server.listen((req) async {
    final body = await utf8.decoder.bind(req).join();
    bodies.add(body);
    req.response.headers.contentType = ContentType('text', 'event-stream');
    req.response.statusCode = 200;
    req.response.add(utf8.encode(
      'data: {"choices":[{"delta":{"content":"SUB-RESEARCH-DONE"}}],'
      '"usage":{"prompt_tokens":10,"completion_tokens":4}}\n\n'
      'data: [DONE]\n\n',
    ));
    await req.response.close();
  });
  return server;
}

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  group('F5 调研记录存储', () {
    late Directory root;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('f5-store-');
      SubagentResearchStore.debugDropCacheForTest(root.path);
    });

    tearDown(() async {
      SubagentResearchStore.debugDropCacheForTest(root.path);
      try {
        await root.delete(recursive: true);
      } catch (_) {}
    });

    test('spawn→settle 全链路：记录含 spawnId/任务/摘要/token 且时间沿用于 running', () async {
      final store = SubagentResearchStore.forRoot(root.path);
      await store.recordSpawn(SubagentResearchRecord(
        spawnId: 'sp-1',
        sessionId: 'sess-1',
        task: '调研 LSP 格式化链路',
        mode: 'research',
        files: const [],
        startedAtMs: 1000,
      ));
      // spawn 瞬间：running 可查。
      var recs = store.recordsOf('sess-1');
      expect(recs, hasLength(1));
      expect(recs.single.status, 'running');
      expect(recs.single.task, '调研 LSP 格式化链路');

      await store.recordSettled(SubagentResearchRecord(
        spawnId: 'sp-1',
        sessionId: 'sess-1',
        task: '调研 LSP 格式化链路',
        mode: 'research',
        status: 'ok',
        summary: '【子 Agent 摘要】format() 已接线',
        promptTokens: 10,
        completionTokens: 4,
        startedAtMs: 99999,
        finishedAtMs: 100050,
      ));
      recs = store.recordsOf('sess-1');
      expect(recs, hasLength(1));
      expect(recs.single.status, 'ok');
      expect(recs.single.summary, contains('format() 已接线'));
      expect(recs.single.promptTokens, 10);
      expect(recs.single.completionTokens, 4);
      expect(recs.single.startedAtMs, 1000, reason: 'startedAtMs 沿用 running 记录');
      expect(recs.single.finishedAtMs, 100050);
    });

    test('持久化：落盘 .my_ide/subagents/<sha1>.json，重启（新实例）后仍可查', () async {
      final store = SubagentResearchStore.forRoot(root.path);
      await store.recordSpawn(SubagentResearchRecord(
        spawnId: 'sp-2',
        sessionId: 'sess-2',
        task: '调研任务',
        startedAtMs: 2000,
      ));
      // 进程重启等价：丢缓存 + 新实例。
      SubagentResearchStore.debugDropCacheForTest(root.path);
      final store2 = SubagentResearchStore.forRoot(root.path);
      await store2.loadSession('sess-2');
      final recs = store2.recordsOf('sess-2');
      expect(recs, hasLength(1));
      expect(recs.single.spawnId, 'sp-2');
      // 文件路径口径：sha1(sessionId).json。
      final hex = sha1.convert(utf8.encode('sess-2')).toString();
      expect(
        File(p.join(root.path, '.my_ide', 'subagents', '$hex.json'))
            .existsSync(),
        isTrue,
      );
    });

    test('异步崩溃留痕：running 记录（未结算）重启后仍可查', () async {
      final store = SubagentResearchStore.forRoot(root.path);
      await store.recordSpawn(SubagentResearchRecord(
        spawnId: 'sp-crash',
        sessionId: 'sess-crash',
        task: '异步调研任务',
        startedAtMs: 3000,
      ));
      // 模拟进程崩溃：无结算调用，直接重启。
      SubagentResearchStore.debugDropCacheForTest(root.path);
      final store2 = SubagentResearchStore.forRoot(root.path);
      await store2.loadSession('sess-crash');
      final recs = store2.recordsOf('sess-crash');
      expect(recs, hasLength(1));
      expect(recs.single.status, 'running', reason: '崩溃后记录仍在，状态保持 running');
      // running 不满足引用条件（status != ok）。
      expect(
        store2.findReusable(
          sessionId: 'sess-crash',
          task: '异步调研任务',
          files: const [],
          mode: 'research',
        ),
        isNull,
      );
    });

    test('findReusable：同任务+同 files+同 mode+ok 才命中', () async {
      final store = SubagentResearchStore.forRoot(root.path);
      await store.recordSettled(SubagentResearchRecord(
        spawnId: 'sp-3',
        sessionId: 'sess-3',
        task: '调研  解析链路',
        mode: 'research',
        files: const ['a.dart', 'b.dart'],
        status: 'ok',
        summary: '结论：走 format()',
        startedAtMs: 4000,
        finishedAtMs: 4050,
      ));
      // 同任务（空白归一）+ 同 files（顺序无关）+ 同 mode → 命中。
      expect(
        store.findReusable(
          sessionId: 'sess-3',
          task: '调研 解析链路',
          files: const ['b.dart', 'a.dart'],
          mode: 'research',
        )?.spawnId,
        'sp-3',
      );
      // 任务不同不命中。
      expect(
        store.findReusable(
          sessionId: 'sess-3',
          task: '别的调研',
          files: const ['a.dart', 'b.dart'],
          mode: 'research',
        ),
        isNull,
      );
      // files 不同不命中。
      expect(
        store.findReusable(
          sessionId: 'sess-3',
          task: '调研 解析链路',
          files: const ['a.dart'],
          mode: 'research',
        ),
        isNull,
      );
      // mode 不同不命中（write 档必须真实执行）。
      expect(
        store.findReusable(
          sessionId: 'sess-3',
          task: '调研 解析链路',
          files: const ['a.dart', 'b.dart'],
          mode: 'write',
        ),
        isNull,
      );
      // 会话不同不命中。
      expect(
        store.findReusable(
          sessionId: 'other-sess',
          task: '调研 解析链路',
          files: const ['a.dart', 'b.dart'],
          mode: 'research',
        ),
        isNull,
      );
    });

    test('非 ok 状态（failed/cancelled/timeout）不参与引用', () async {
      final store = SubagentResearchStore.forRoot(root.path);
      for (final status in ['failed', 'cancelled', 'timeout', 'running']) {
        await store.recordSettled(SubagentResearchRecord(
          spawnId: 'sp-$status',
          sessionId: 'sess-4',
          task: '调研任务',
          mode: 'research',
          status: status,
          summary: '结局：$status',
          startedAtMs: 5000,
        ));
      }
      expect(
        store.findReusable(
          sessionId: 'sess-4',
          task: '调研任务',
          files: const [],
          mode: 'research',
        ),
        isNull,
        reason: '非成功记录不得被引用',
      );
    });

    test('任务归一：首尾空白与连续空白折叠后匹配', () {
      expect(
        SubagentResearchStore.normalizeTaskForTest('  调研   解析   链路  '),
        '调研 解析 链路',
      );
    });

    test('有界：每会话 100 条上限，running 与最近记录保留', () async {
      final store = SubagentResearchStore.forRoot(root.path);
      for (var i = 0; i < 105; i++) {
        await store.recordSettled(SubagentResearchRecord(
          spawnId: 'sp-b$i',
          sessionId: 'sess-b',
          task: '任务 $i',
          mode: 'research',
          status: 'ok',
          summary: '摘要 $i',
          startedAtMs: 6000 + i,
          finishedAtMs: 6100 + i,
        ));
      }
      await store.recordSpawn(SubagentResearchRecord(
        spawnId: 'sp-running',
        sessionId: 'sess-b',
        task: '在途任务',
        startedAtMs: 99999,
      ));
      final recs = store.recordsOf('sess-b');
      expect(recs.length, lessThanOrEqualTo(100));
      expect(recs.any((e) => e.spawnId == 'sp-running'), isTrue,
          reason: 'running 记录不得被收敛丢弃');
      expect(recs.any((e) => e.spawnId == 'sp-b104'), isTrue,
          reason: '最近记录保留');
    });

    test('摘要/任务截断有界', () async {
      final store = SubagentResearchStore.forRoot(root.path);
      await store.recordSettled(SubagentResearchRecord(
        spawnId: 'sp-clip',
        sessionId: 'sess-clip',
        task: 'x' * 900,
        mode: 'research',
        status: 'ok',
        summary: 'y' * 9000,
        startedAtMs: 7000,
      ));
      final r = store.recordsOf('sess-clip').single;
      expect(r.task.length, lessThanOrEqualTo(520));
      expect(r.summary.length, lessThanOrEqualTo(4030));
    });

    // readAllForUi 的用例已按功能迁至 subagent_research_store_ui_read_test.dart
    // （异步 + 有界口径独立成文件，控制单文件长度）。
  });

  group('F5 spawn_subagent 引用既有记录（registry 层）', () {
    late Directory root;
    late ApprovalGate gate;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('f5-reg-');
      SubagentResearchStore.debugDropCacheForTest(root.path);
      gate = ApprovalGate();
    });

    tearDown(() async {
      gate.dispose();
      SubagentResearchStore.debugDropCacheForTest(root.path);
      try {
        await root.delete(recursive: true);
      } catch (_) {}
    });

    test('命中 ok 记录：不调 runner，返回引用结果', () async {
      final store = SubagentResearchStore.forRoot(root.path);
      await store.recordSettled(SubagentResearchRecord(
        spawnId: 'sp-reuse',
        sessionId: 'sess-r',
        task: '调研既有链路',
        mode: 'research',
        status: 'ok',
        summary: '既有结论：format() 已接线',
        startedAtMs: 10000,
      ));
      var runnerCalls = 0;
      final reg = ToolRegistry(
        gate: gate,
        runSubagent: ({
          required task,
          required files,
          required provider,
          required model,
          required rootPath,
          required sessionId,
          allowedTools,
          processManager,
          todos,
          mode,
          spawnId,
          modelId,
          promptAppendix,
          async,
          inheritContext,
          deniedTools,
        }) async {
          runnerCalls += 1;
          return AgentToolResult(ok: true, output: '新跑结果');
        },
      );
      final res = await reg.executeWithGuards(
        toolName: 'spawn_subagent',
        args: {'task': '调研既有链路'},
        mode: AgentMode.agent,
        provider: _provider(),
        model: _model(),
        rootPath: root.path,
        sessionId: 'sess-r',
      );
      expect(res, isNotNull);
      expect(res!.ok, isTrue);
      expect(runnerCalls, 0, reason: '命中既有记录不得重跑子 Agent');
      expect(res.output, contains('已引用既有子 Agent 调研记录'));
      expect(res.output, contains('sp-reuse'));
      expect(res.output, contains('format() 已接线'));
      expect(res.untrusted, isTrue, reason: '子 Agent 摘要按不可信数据呈现');
    });

    test('无记录：正常调 runner 派生', () async {
      var runnerCalls = 0;
      final reg = ToolRegistry(
        gate: gate,
        runSubagent: ({
          required task,
          required files,
          required provider,
          required model,
          required rootPath,
          required sessionId,
          allowedTools,
          processManager,
          todos,
          mode,
          spawnId,
          modelId,
          promptAppendix,
          async,
          inheritContext,
          deniedTools,
        }) async {
          runnerCalls += 1;
          return AgentToolResult(ok: true, output: '新跑结果');
        },
      );
      final res = await reg.executeWithGuards(
        toolName: 'spawn_subagent',
        args: {'task': '全新调研'},
        mode: AgentMode.agent,
        provider: _provider(),
        model: _model(),
        rootPath: root.path,
        sessionId: 'sess-r2',
      );
      expect(res!.ok, isTrue);
      expect(runnerCalls, 1, reason: '无记录必须真实派生');
    });

    test('failed 记录不引用：仍真实派生', () async {
      final store = SubagentResearchStore.forRoot(root.path);
      await store.recordSettled(SubagentResearchRecord(
        spawnId: 'sp-failed',
        sessionId: 'sess-r3',
        task: '失败过的调研',
        mode: 'research',
        status: 'failed',
        summary: '上次失败',
        startedAtMs: 11000,
      ));
      var runnerCalls = 0;
      final reg = ToolRegistry(
        gate: gate,
        runSubagent: ({
          required task,
          required files,
          required provider,
          required model,
          required rootPath,
          required sessionId,
          allowedTools,
          processManager,
          todos,
          mode,
          spawnId,
          modelId,
          promptAppendix,
          async,
          inheritContext,
          deniedTools,
        }) async {
          runnerCalls += 1;
          return AgentToolResult(ok: true, output: '新跑结果');
        },
      );
      final res = await reg.executeWithGuards(
        toolName: 'spawn_subagent',
        args: {'task': '失败过的调研'},
        mode: AgentMode.agent,
        provider: _provider(),
        model: _model(),
        rootPath: root.path,
        sessionId: 'sess-r3',
      );
      expect(res!.ok, isTrue);
      expect(runnerCalls, 1, reason: '失败记录不得被引用');
    });

    test('write 档不引用：仍走派生审批链（源码口径）', () {
      final src = File('lib/ai/tool_registry_exec_agent.dart').readAsStringSync();
      expect(src.contains('if (subMode != \'write\' && rootPath.trim().isNotEmpty)'),
          isTrue,
          reason: 'write 档必须排除在引用之外（写档必须真实执行）');
      expect(src.contains('SubagentResearchStore.forRoot(rootPath)'), isTrue);
      expect(src.contains('findReusable('), isTrue);
    });
  });

  group('F5 Runner 留痕与引用（端到端）', () {
    test('spawn 完成后会话内可查调研记录；二次 spawn 同任务引用而非重跑', () async {
      final bodies = <String>[];
      final sse = await _startSseStub(bodies);
      final dir = await Directory.systemTemp.createTemp('f5-e2e-');
      SubagentResearchStore.debugDropCacheForTest(dir.path);
      addTearDown(() async {
        SubagentResearchStore.debugDropCacheForTest(dir.path);
        await sse.close(force: true);
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      final provider = _provider(baseUrl: 'http://127.0.0.1:${sse.port}');
      final client = _ScriptedClient([
        [_spawnCall('调研格式化链路'), _done()],
        [_text('调研完成'), _done()],
        [_spawnCall('调研格式化链路'), _done()],
        [_text('二次完成'), _done()],
      ]);
      final chats = ChatStore();
      final cps = CheckpointStore();
      addTearDown(() {
        cps.dispose();
        chats.dispose();
      });
      final runner = AgentRunner(
        chats: chats,
        checkpoints: cps,
        client: client,
      );
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;

      await runner.run(
        sessionId: sid,
        userText: '开始调研',
        provider: provider,
        model: _model(),
        rootPath: dir.path,
      );
      // 等同步 spawn 收尾（run 内已同步完成，此处兜底让异步写盘落地）。
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final store = SubagentResearchStore.forRoot(dir.path);
      await store.loadSession(sid);
      final recs = store.recordsOf(sid);
      expect(recs, hasLength(1), reason: 'spawn 完成后应有一条调研记录');
      expect(recs.single.status, 'ok');
      expect(recs.single.task, '调研格式化链路');
      expect(recs.single.summary, contains('SUB-RESEARCH-DONE'));
      expect(recs.single.promptTokens, greaterThan(0));
      expect(recs.single.completionTokens, greaterThan(0));
      // 落盘可查（重启等价）。
      SubagentResearchStore.debugDropCacheForTest(dir.path);
      final store2 = SubagentResearchStore.forRoot(dir.path);
      await store2.loadSession(sid);
      expect(store2.recordsOf(sid), hasLength(1));

      // 二次 spawn 同任务：引用既有记录，不再真的跑子 Agent（SSE 桩
      // 请求数不增加）。
      final sseCallsBefore = bodies.length;
      await runner.run(
        sessionId: sid,
        userText: '再调研一次',
        provider: provider,
        model: _model(),
        rootPath: dir.path,
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(bodies.length, sseCallsBefore,
          reason: '二次 spawn 必须引用既有记录而非重跑');
      final store3 = SubagentResearchStore.forRoot(dir.path);
      await store3.loadSession(sid);
      expect(store3.recordsOf(sid), hasLength(1),
          reason: '引用不产生新记录');
      // 二次轮正常收尾（父循环拿到引用结果后继续推进，不卡死）。
      final lastText = chats.sessionById(sid)!.messages
          .map((m) => m.text)
          .where((t) => t.isNotEmpty)
          .join('\n');
      expect(lastText, contains('二次完成'),
          reason: '引用路径下父轮应正常收尾');
    });
  });
}