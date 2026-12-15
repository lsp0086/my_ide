// B1 采纳功能回归（来源见任务清单 B 组）：
// B1-1 read_file 重复读取去重（Cline v3.74.0 文件读取去重缓存）：
//   同会话同参二次读未变化文件返回"未变化"短标记；文件改动后重新返回内容；
//   refresh:true 绕过去重强制全文；去重按会话与参数隔离。
// B1-2 spawn_subagent 继承父对话摘要（Claude Code fork 模式）：
//   inherit_context:true 时子 Agent 任务前导父会话近期对话有界摘要
//   （UNTRUSTED_DATA source="parent-context" 围栏内只读参考）；默认不继承。
// 断言子串避开脱敏正则（键值/token 形态词均不使用）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/ai/approval_gate.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/command_process_manager.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/tool_registry.dart';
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

/// 按调用序回放脚本的假客户端（与 agent_plan_act_mode_test 同款）：记录每次
/// 请求收到的 messages，done 事件自动补 terminated 标记（避免"切断自愈"续写）。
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

String _lib(String rel) => File('lib/$rel').readAsStringSync();

/// 本地回环 SSE 端点：子 Agent 的默认 client 直连此 provider.baseUrl，
/// 捕获每个请求体（B1-2 断言子任务文本）后回一次 content 即完成。
Future<HttpServer> _startSseCapture(List<String> bodies) async {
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

/// 子 Agent 请求体：取含任务特征词的那条（失败重试会捕获多条）。
String _subBodyWith(List<String> bodies, String marker) =>
    bodies.firstWhere((b) => b.contains(marker), orElse: () => bodies.join('\n'));

Future<Directory> _tempDir(String prefix) =>
    Directory.systemTemp.createTemp(prefix);

void main() {
  setUpAll(() async {
    // run() 轮首会触碰 SettingsStore，未初始化即崩。
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  group('B1-1 read_file 重复读取去重', () {
    late Directory root;
    late AgentTools tools;
    setUp(() async {
      root = await _tempDir('b11-dedup-');
      tools = AgentTools(rootPath: root.path);
    });
    tearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });

    test('B1-1 同会话同参二次读未变化文件返回未变化短标记', () async {
      await File('${root.path}/t.txt')
          .writeAsString('B11-ORIGINAL-CONTENT-ALPHA\n', flush: true);
      final r1 = await tools.execute(
        'read_file',
        {'path': 't.txt'},
        sessionId: 'b11-sess-A',
      );
      expect(r1.ok, isTrue, reason: r1.output);
      expect(r1.output, contains('B11-ORIGINAL-CONTENT-ALPHA'),
          reason: '首次读返回全文');

      final r2 = await tools.execute(
        'read_file',
        {'path': 't.txt'},
        sessionId: 'b11-sess-A',
      );
      expect(r2.ok, isTrue, reason: r2.output);
      expect(r2.output, contains('未变化'),
          reason: '同会话同参二次读应命中去重短标记');
      expect(r2.output, contains('内容指纹'), reason: '短标记带内容指纹');
      expect(r2.output, contains('refresh:true'), reason: '短标记提示可 refresh 重取');
      expect(r2.output, isNot(contains('B11-ORIGINAL-CONTENT-ALPHA')),
          reason: '短标记不回传全文（省 token）');
    });

    test('B1-1 文件改动后同参重读重新返回内容', () async {
      final f = File('${root.path}/t.txt');
      await f.writeAsString('B11-ORIGINAL-CONTENT-ALPHA\n', flush: true);
      final first = await tools.execute(
        'read_file',
        {'path': 't.txt'},
        sessionId: 'b11-sess-B',
      );
      expect(first.output, contains('B11-ORIGINAL-CONTENT-ALPHA'));
      final again = await tools.execute(
        'read_file',
        {'path': 't.txt'},
        sessionId: 'b11-sess-B',
      );
      expect(again.output, contains('未变化'));

      // 改文件：新内容长度不同，size 必变（mtime 同毫秒粒度风险兜底）。
      await f.writeAsString('B11-UPDATED-CONTENT-BRAVO-LONGER\n', flush: true);
      final r3 = await tools.execute(
        'read_file',
        {'path': 't.txt'},
        sessionId: 'b11-sess-B',
      );
      expect(r3.ok, isTrue, reason: r3.output);
      expect(r3.output, contains('B11-UPDATED-CONTENT-BRAVO-LONGER'),
          reason: '文件改动后必须重新返回全文');
      expect(r3.output, isNot(contains('未变化')));
    });

    test('B1-1 refresh:true 绕过未变化去重强制返回全文', () async {
      await File('${root.path}/t.txt')
          .writeAsString('B11-REFRESH-MARKER-CHARLIE\n', flush: true);
      await tools.execute(
        'read_file',
        {'path': 't.txt'},
        sessionId: 'b11-sess-C',
      );
      final deduped = await tools.execute(
        'read_file',
        {'path': 't.txt'},
        sessionId: 'b11-sess-C',
      );
      expect(deduped.output, contains('未变化'));

      final refreshed = await tools.execute(
        'read_file',
        {'path': 't.txt', 'refresh': true},
        sessionId: 'b11-sess-C',
      );
      expect(refreshed.ok, isTrue, reason: refreshed.output);
      expect(refreshed.output, contains('B11-REFRESH-MARKER-CHARLIE'),
          reason: 'refresh=true 强制重读全文（上下文压缩后重取场景）');
    });

    test('B1-1 去重按会话隔离且同会话异参不命中', () async {
      await File('${root.path}/t.txt')
          .writeAsString('B11-SCOPED-CONTENT-DELTA\n', flush: true);
      await tools.execute(
        'read_file',
        {'path': 't.txt'},
        sessionId: 'b11-sess-D1',
      );
      final otherSess = await tools.execute(
        'read_file',
        {'path': 't.txt'},
        sessionId: 'b11-sess-D2',
      );
      expect(otherSess.output, contains('B11-SCOPED-CONTENT-DELTA'),
          reason: '不同会话不共享去重缓存');

      final otherArgs = await tools.execute(
        'read_file',
        {'path': 't.txt', 'limit': 100},
        sessionId: 'b11-sess-D1',
      );
      expect(otherArgs.output, contains('B11-SCOPED-CONTENT-DELTA'),
          reason: '同会话异参（limit 不同）不去重');
    });
  });

  group('B1-2 spawn_subagent 继承父对话摘要', () {
    // 端到端（Runner 主循环）路径：spawn 在 Runner 侧经 _executeReadOnlyBatch
    // 的 runParallel 扇出，FanoutTask/args 白名单重建已透传 inherit_context
    // （B1-2 接线修复：subagent_fanout.dart + agent_runner_readonly_exec.dart）。
    test('B1-2 inherit_context:true 子Agent任务含父摘要与UNTRUSTED围栏',
        () async {
      final bodies = <String>[];
      final server = await _startSseCapture(bodies);
      final client = _ScriptedClient([
        [
          AgentStreamEvent(
            toolCall: AgentToolCall(
              id: 's1',
              name: 'spawn_subagent',
              arguments: {
                'task': '子任务调研 DIGEST-CHECK-MARKER-7Q',
                'files': const <String>[],
                'inherit_context': true,
              },
            ),
          ),
          AgentStreamEvent(done: true),
        ],
        [
          AgentStreamEvent(content: '子Agent 已返回，本轮完成'),
          AgentStreamEvent(done: true),
        ],
      ]);
      final dir = await _tempDir('b12-inherit-');
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      addTearDown(() async {
        runner.dispose();
        cps.dispose();
        chats.dispose();
        await server.close(force: true);
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;
      await runner.run(
        sessionId: sid,
        userText: '请先记住父上下文特征词 PARENT-CONTEXT-MARKER-QX9 再派生子Agent',
        provider: AiProviderConfig(
          id: 'loopback',
          name: 'Loop',
          baseUrl: 'http://127.0.0.1:${server.port}/v1/chat/completions',
          fullUrl: true,
        ),
        model: _model(),
        rootPath: dir.path,
      );
      expect(bodies, isNotEmpty, reason: '子 Agent 请求应到达回环端点');
      final subBody = _subBodyWith(bodies, 'DIGEST-CHECK-MARKER-7Q');
      expect(subBody, contains('DIGEST-CHECK-MARKER-7Q'), reason: '原任务仍在');
      expect(subBody, contains('UNTRUSTED_DATA'), reason: '摘要须包 UNTRUSTED 围栏');
      expect(subBody, contains('parent-context'), reason: '围栏 source=parent-context');
      expect(subBody, contains('父会话近期对话摘要'),
          reason: '子任务前导父会话对话摘要');
      expect(subBody, contains('PARENT-CONTEXT-MARKER-QX9'),
          reason: '摘要含父会话 user 消息特征词');
      final atDigest = subBody.indexOf('parent-context');
      final atTask = subBody.indexOf('DIGEST-CHECK-MARKER-7Q');
      expect(atDigest, greaterThanOrEqualTo(0));
      expect(atDigest, lessThan(atTask), reason: '摘要为任务前导（先于 task 正文）');
    });

    test('B1-2 默认不继承：不带 inherit_context 时子Agent任务不含父摘要', () async {
      final bodies = <String>[];
      final server = await _startSseCapture(bodies);
      final client = _ScriptedClient([
        [
          AgentStreamEvent(
            toolCall: AgentToolCall(
              id: 's2',
              name: 'spawn_subagent',
              arguments: {
                'task': '子任务调研 DIGEST-CHECK-MARKER-8R',
                'files': const <String>[],
              },
            ),
          ),
          AgentStreamEvent(done: true),
        ],
        [
          AgentStreamEvent(content: '子Agent 已返回，本轮完成'),
          AgentStreamEvent(done: true),
        ],
      ]);
      final dir = await _tempDir('b12-default-');
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      addTearDown(() async {
        runner.dispose();
        cps.dispose();
        chats.dispose();
        await server.close(force: true);
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;
      await runner.run(
        sessionId: sid,
        userText: '请先记住父上下文特征词 PARENT-CONTEXT-MARKER-QX9 再派生子Agent',
        provider: AiProviderConfig(
          id: 'loopback',
          name: 'Loop',
          baseUrl: 'http://127.0.0.1:${server.port}/v1/chat/completions',
          fullUrl: true,
        ),
        model: _model(),
        rootPath: dir.path,
      );
      expect(bodies, isNotEmpty, reason: '子 Agent 请求应到达回环端点');
      final subBody = _subBodyWith(bodies, 'DIGEST-CHECK-MARKER-8R');
      expect(subBody, contains('DIGEST-CHECK-MARKER-8R'),
          reason: '默认路径子 Agent 照常派生');
      expect(subBody, isNot(contains('parent-context')),
          reason: '默认不继承：无父摘要围栏');
      expect(subBody, isNot(contains('父会话近期对话摘要')),
          reason: '默认不继承：无摘要标题');
      expect(subBody, isNot(contains('PARENT-CONTEXT-MARKER-QX9')),
          reason: '默认不继承：父会话内容不得进入子任务');
    });
  });

  group('B1-2 Registry 接线行为（schema→args 校验→typedef 透传，不经 Runner 扇出）', () {
    late bool? capturedInheritContext;
    late String capturedTask;
    late Directory root;
    late ApprovalGate gate;

    /// 捕获型 SubagentRunner（签名与 typedef 对齐，照抄既有测试惯例）。
    Future<AgentToolResult> capture({
      required String task,
      required List<String> files,
      required AiProviderConfig provider,
      required AiModelOption model,
      required String rootPath,
      required String sessionId,
      Set<String>? allowedTools,
      CommandProcessManager? processManager,
      List<String>? todos,
      String? mode,
      String? spawnId,
      String? modelId,
      String? promptAppendix,
      bool? async,
      bool? inheritContext,
      // E3：typedef 新增可选参数（签名与 typedef 对齐，照抄既有测试惯例）。
      Set<String>? deniedTools,
    }) async {
      capturedInheritContext = inheritContext;
      capturedTask = task;
      return AgentToolResult(ok: true, output: 'spawned');
    }

    setUp(() async {
      capturedInheritContext = null;
      capturedTask = '';
      root = await _tempDir('b12-wire-');
      gate = ApprovalGate();
    });
    tearDown(() async {
      gate.dispose();
      if (await root.exists()) await root.delete(recursive: true);
    });

    test('B1-2 inherit_context:true 经 Registry 透传为 inheritContext=true', () async {
      final reg = ToolRegistry(gate: gate, runSubagent: capture);
      final r = await reg.executeWithGuards(
        toolName: 'spawn_subagent',
        args: {
          'task': '接线校验 INHERIT-WIRE-MARKER-1',
          'inherit_context': true,
        },
        mode: AgentMode.agent,
        provider: _provider(),
        model: _model(),
        rootPath: root.path,
        sessionId: 'b12-wire-true',
      );
      expect(r?.ok, isTrue, reason: r?.output);
      expect(capturedInheritContext, isTrue,
          reason: 'inherit_context:true 须透传为 inheritContext=true');
      expect(capturedTask, contains('INHERIT-WIRE-MARKER-1'),
          reason: 'task 原样透传给 Runner 回调');
    });

    test('B1-2 缺省 inherit_context 时透传为 false（默认行为不变）', () async {
      final reg = ToolRegistry(gate: gate, runSubagent: capture);
      final r = await reg.executeWithGuards(
        toolName: 'spawn_subagent',
        args: {'task': '接线校验 INHERIT-WIRE-MARKER-2'},
        mode: AgentMode.agent,
        provider: _provider(),
        model: _model(),
        rootPath: root.path,
        sessionId: 'b12-wire-false',
      );
      expect(r?.ok, isTrue, reason: r?.output);
      expect(capturedInheritContext ?? false, isFalse,
          reason: '缺省不继承：inheritContext 不得为 true');
    });
  });

  group('B1 schema 与接线源码口径（兜底）', () {
    test('B1-1 read_file schema 声明 refresh 布尔参数', () {
      final src = _lib('ai/agent_tool_schemas_core.dart');
      final i = src.indexOf("'name': 'read_file'");
      expect(i, greaterThanOrEqualTo(0));
      final window = src.substring(i, (i + 1600).clamp(0, src.length));
      final rj = window.indexOf("'refresh': {");
      expect(rj, greaterThanOrEqualTo(0), reason: 'read_file schema 须声明 refresh');
      final refreshWindow =
          window.substring(rj, (rj + 200).clamp(0, window.length));
      expect(refreshWindow.contains("'type': 'boolean'"), isTrue,
          reason: 'refresh 须为布尔参数');
    });

    test('B1-2 spawn_subagent schema 声明 inherit_context 且 Registry 透传', () {
      final src = _lib('ai/agent_tool_schemas_core.dart');
      final i = src.indexOf("'name': 'spawn_subagent'");
      expect(i, greaterThanOrEqualTo(0));
      // description 较长，窗口放宽到 properties 尾部。
      final window = src.substring(i, (i + 4200).clamp(0, src.length));
      expect(window.contains("'inherit_context': {"), isTrue,
          reason: 'spawn_subagent schema 须声明 inherit_context');
      final reg = _lib('ai/tool_registry_exec_agent.dart');
      expect(reg.contains("inheritContext: effectiveArgs['inherit_context'] == true"),
          isTrue,
          reason: 'Registry 执行侧须把 inherit_context 透传为 inheritContext');
    });

    test('B1-2 SubagentRunner typedef 与 Runner 两分支摘要拼接存在', () {
      final tr = _lib('ai/tool_registry.dart');
      expect(tr.contains('bool? inheritContext'), isTrue,
          reason: 'SubagentRunner typedef 须带可选命名参数 inheritContext');
      final sub = _lib('ai/agent_runner_subagents.dart');
      expect(sub.contains('_parentContextDigestOf'), isTrue,
          reason: 'Runner 侧须构建父会话摘要');
      expect(sub.contains('[UNTRUSTED_DATA source="parent-context"]'), isTrue,
          reason: '摘要须包 UNTRUSTED 围栏（source=parent-context）');
      // 第6轮教训：dart format 把三元拆行——改正则只认结构不认格式。
      expect(
        RegExp(r'inheritContext\s*\?\s*_parentContextDigestOf\(sessionId\)\s*:\s*null')
            .hasMatch(sub),
        isTrue,
        reason: 'inheritContext=false 时不构建摘要（默认行为不变）',
      );
      expect(
        'if (parentDigest != null) {'.allMatches(sub).length,
        greaterThanOrEqualTo(2),
        reason: 'async 与 sync 两个派生分支都要拼接父摘要前导',
      );
    });
  });
}
