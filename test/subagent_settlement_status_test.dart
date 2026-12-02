// 规则1 #5 回归：子 Agent 结算 status 只认结构化字段
// （FanoutResult.timedOut/interrupted 同口径），output 文本仅展示用。
// 校验标准：
// 1. 纯映射：output 含"超时"/"已取消"字样但结构化字段为正常完成 →
//    status 不为 timeout/cancelled；timedOut/interrupted 为 true 才有
//    对应定性（对照组）。
// 2. 源码口径：_f5RecordSettled 不再按 output.contains 猜 status，
//    调用点传结构化标志。
// 3. 端到端：Runner 留痕记录——正常完成但摘要含"超时"字样归 ok；
//    异步看门狗超限归 timeout。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/subagent_fanout.dart';
import 'package:my_ide/ai/subagent_research_store.dart';
import 'package:my_ide/ai/subagent_runtime.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

AiProviderConfig _provider([int? port]) => AiProviderConfig(
      id: 'test-provider',
      name: 'Test',
      baseUrl: port == null
          ? 'http://127.0.0.1'
          : 'http://127.0.0.1:$port/v1/chat/completions',
      fullUrl: true,
    );

AiModelOption _model() => AiModelOption(id: 'test-model');

/// 按调用序回放脚本的假客户端（父循环用；done 事件补 terminated 标记）。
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

AgentStreamEvent _spawnCall(String task, {String id = 'call-spawn', bool async = false}) =>
    AgentStreamEvent(
      toolCall: AgentToolCall(
        id: id,
        name: 'spawn_subagent',
        arguments: {'task': task, if (async) 'async': true},
      ),
    );

AgentStreamEvent _text(String text) => AgentStreamEvent(content: text);

AgentStreamEvent _done() => AgentStreamEvent(done: true);

/// 本地回环 SSE 桩：立即回一条 [content] 即完成（带 usage，供留痕断言）。
Future<HttpServer> _startSseStub(
  List<String> bodies, {
  String content = 'SUB-RESEARCH-DONE',
}) async {
  final server = await HttpServer.bind('127.0.0.1', 0);
  server.listen((req) async {
    final body = await utf8.decoder.bind(req).join();
    bodies.add(body);
    req.response.headers.contentType = ContentType('text', 'event-stream');
    req.response.statusCode = 200;
    final escaped = content
        .replaceAll(r'\', r'\\')
        .replaceAll('"', r'\"')
        .replaceAll('\n', r'\n');
    req.response.add(utf8.encode(
      'data: {"choices":[{"delta":{"content":"$escaped"}}],'
      '"usage":{"prompt_tokens":10,"completion_tokens":4}}\n\n'
      'data: [DONE]\n\n',
    ));
    await req.response.close();
  });
  return server;
}

/// 延迟 [delay] 后回同样的完成响应——让测试注入的异步看门狗短超时先于
/// 子 Agent 正常收尾触发（timedOut=true 的结构化来源）。
Future<HttpServer> _startDelayedSseStub({
  required Duration delay,
  String content = 'SUB-RESEARCH-DONE',
}) async {
  final server = await HttpServer.bind('127.0.0.1', 0);
  server.listen((req) async {
    await Future<void>.delayed(delay);
    await req.drain<void>();
    req.response.headers.contentType = ContentType('text', 'event-stream');
    req.response.statusCode = 200;
    final escaped = content
        .replaceAll(r'\', r'\\')
        .replaceAll('"', r'\"')
        .replaceAll('\n', r'\n');
    req.response.add(utf8.encode(
      'data: {"choices":[{"delta":{"content":"$escaped"}}],'
      '"usage":{"prompt_tokens":10,"completion_tokens":4}}\n\n'
      'data: [DONE]\n\n',
    ));
    await req.response.close();
  });
  return server;
}

/// 轮询等会话记录结算（异步 settle 在看门狗 + 收敛窗口后落盘）。
Future<SubagentResearchRecord?> _waitSettled(
  SubagentResearchStore store,
  String sessionId,
) async {
  for (var i = 0; i < 60; i++) {
    await store.loadSession(sessionId);
    final recs = store.recordsOf(sessionId);
    if (recs.isNotEmpty && recs.first.status != 'running') return recs.first;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  final recs = store.recordsOf(sessionId);
  return recs.isEmpty ? null : recs.first;
}

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  group('结算 status 结构化定性（纯函数映射）', () {
    test('output 含"超时"字样但正常完成：status 不是 timeout', () {
      final r = FanoutResult(
        source: 'sp-1',
        ok: true,
        output: '【子 Agent 摘要】排查超时熔断：结论为配置问题，链路已恢复',
        timedOut: false,
        interrupted: false,
      );
      expect(
        subagentSettlementStatus(
          ok: r.ok,
          timedOut: r.timedOut,
          interrupted: r.interrupted,
        ),
        'ok',
        reason: 'output 文本含"超时"但结构化结局为正常完成，不得误归 timeout',
      );
    });

    test('output 含"已取消"字样但结构化未标记中断：status 不是 cancelled', () {
      final r = FanoutResult(
        source: 'sp-2',
        ok: false,
        output: '子 Agent 已取消（正文复读字样，实际为工具失败）',
        timedOut: false,
        interrupted: false,
      );
      expect(
        subagentSettlementStatus(
          ok: r.ok,
          timedOut: r.timedOut,
          interrupted: r.interrupted,
        ),
        'failed',
        reason: '文本不得参与定性；无 interrupted 标记即归 failed',
      );
    });

    test('timedOut=true：status 为 timeout（对照例）', () {
      final r = FanoutResult(
        source: 'sp-3',
        ok: false,
        output: '子Agent整批超时，已熔断。',
        timedOut: true,
      );
      expect(
        subagentSettlementStatus(
          ok: r.ok,
          timedOut: r.timedOut,
          interrupted: r.interrupted,
        ),
        'timeout',
      );
    });

    test('interrupted=true：status 为 cancelled（对照例）', () {
      final r = FanoutResult(
        source: 'sp-4',
        ok: false,
        output: '用户中断，已取消。',
        interrupted: true,
      );
      expect(
        subagentSettlementStatus(
          ok: r.ok,
          timedOut: r.timedOut,
          interrupted: r.interrupted,
        ),
        'cancelled',
      );
    });

    test('ok 优先：ok=true 时即使带超限/取消标记也归 ok', () {
      expect(
        subagentSettlementStatus(
          ok: true,
          timedOut: true,
          interrupted: true,
        ),
        'ok',
        reason: 'ok 检查在最前（与旧口径优先级一致）',
      );
    });
  });

  group('结算 status 源码口径', () {
    test('_f5RecordSettled 不再按 output.contains 猜 status，调用点传结构化标志', () {
      final src = File('lib/ai/agent_runner_subagents.dart').readAsStringSync();
      // 结测定性函数体范围（_f5RecordSettled 与 _f5RecordSettledError 之间
      // 即本文件的结算逻辑区；日志分级路径不在此范围，见下）。
      final settleStart = src.indexOf('void _f5RecordSettled({');
      final settleEnd = src.indexOf('void _f5RecordSettledError(');
      expect(settleStart, greaterThan(-1));
      expect(settleEnd, greaterThan(settleStart));
      final settleBody = src.substring(settleStart, settleEnd);
      expect(settleBody.contains('.contains('), isFalse,
          reason: '结算不得按 output/异常文本猜 status');
      expect(settleBody.contains('subagentSettlementStatus('), isTrue,
          reason: '结算 status 走结构化定性函数');
      expect(src.contains(".contains('超时')"), isFalse,
          reason: '全文件禁止猜 timeout（文档注释亦不出现）');
      // StateError 文本判定仅服务于 info/warn 日志分级（A6），不参与
      // status 定性，属既有正常路径。
      expect(src.contains("'\$e'.contains('已取消')"), isTrue,
          reason: '日志分级仍用异常文本（不参与结算）');
      expect(src.contains('timedOut:'), isTrue);
      expect(src.contains('interrupted:'), isTrue);
    });

    test('SubagentRuntime 暴露结构化结局字段（timedOut/interrupted）', () {
      final src = File('lib/ai/subagent_runtime.dart').readAsStringSync();
      expect(src.contains('bool get lastRunTimedOut'), isTrue);
      expect(src.contains('bool get lastRunInterrupted'), isTrue);
    });
  });

  group('结算 status 端到端（Runner 留痕记录）', () {
    test('正常完成但摘要含"超时"字样：记录 status 为 ok（结构化优先于文本）', () async {
      final bodies = <String>[];
      final sse = await _startSseStub(
        bodies,
        content: '结论：超时熔断后已恢复，链路正常',
      );
      final dir = await Directory.systemTemp.createTemp('f5-status-ok-');
      SubagentResearchStore.debugDropCacheForTest(dir.path);
      addTearDown(() async {
        SubagentResearchStore.debugDropCacheForTest(dir.path);
        await sse.close(force: true);
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      final provider = _provider(sse.port);
      final client = _ScriptedClient([
        [_spawnCall('调研格式化链路'), _done()],
        [_text('调研完成'), _done()],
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
      // 同步 spawn 收尾（run 内已同步完成，此处兜底让异步写盘落地）。
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final store = SubagentResearchStore.forRoot(dir.path);
      await store.loadSession(sid);
      final recs = store.recordsOf(sid);
      expect(recs, hasLength(1));
      expect(
        recs.single.status,
        'ok',
        reason: '摘要正文含"超时"字样但结构化结局为正常完成，不得误归 timeout',
      );
      expect(recs.single.summary, contains('超时'));
    });

    test('异步看门狗超限：记录 status 为 timeout（timedOut=true 对照）', () async {
      final original = SubagentRuntime.asyncSubagentMaxDuration;
      SubagentRuntime.asyncSubagentMaxDuration =
          const Duration(milliseconds: 60);
      addTearDown(() => SubagentRuntime.asyncSubagentMaxDuration = original);
      // 子 Agent 响应延迟到看门狗之后：run 正常完成但外层按超限占位结算。
      final sse = await _startDelayedSseStub(
        delay: const Duration(milliseconds: 800),
      );
      final dir = await Directory.systemTemp.createTemp('f5-status-timeout-');
      SubagentResearchStore.debugDropCacheForTest(dir.path);
      addTearDown(() async {
        SubagentResearchStore.debugDropCacheForTest(dir.path);
        await sse.close(force: true);
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      final provider = _provider(sse.port);
      final client = _ScriptedClient([
        [_spawnCall('调研格式化链路', id: 'call-async', async: true), _done()],
        [_text('调研完成'), _done()],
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

      final store = SubagentResearchStore.forRoot(dir.path);
      final rec = await _waitSettled(store, sid);
      expect(rec, isNotNull, reason: '异步派生必须先落 running 记录');
      expect(
        rec!.status,
        'timeout',
        reason: '看门狗超限（timedOut=true）必须归 timeout',
      );
      expect(rec.summary, contains('超限终止'));
    });
  });
}