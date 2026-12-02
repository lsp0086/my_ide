// Agent 轮级可靠性回归：/skill 硬路由失败回退全量 schema、跨供应商
// fallback 的 prompt 计费基线、失败收尾携带子代理嵌套报告、删会话清理
// 轮次绑定快照、收尾清理抛错不跳过会话解锁。
// 测试不写轮次标签（迭代规则），按能力命名。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_profiles.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/diagnostics/app_logger.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/tool_registry.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

AiProviderConfig _provider() => AiProviderConfig(
      id: 'p1',
      name: 'P1',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
      apiStyle: AiApiStyle.openaiResponses,
      models: [
        AiModelOption(id: 'main'),
        AiModelOption(id: 'fb-a'),
      ],
    );

AiProviderConfig _plainProvider() => AiProviderConfig(
      id: 'test-provider',
      name: 'Test',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

AiModelOption _model(String id) => AiModelOption(id: id);

/// 按调用序回放脚本的假客户端：记录每次请求的 messages 与 tools 供断言。
class _ScriptedClient extends AgentClient {
  _ScriptedClient(this.script) : super();

  final List<Object Function()> script;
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
    final i = requests.length - 1;
    if (i >= script.length) return;
    final out = script[i]();
    if (out is! List<AgentStreamEvent>) {
      // 脚本项为 Exception/Error：直接抛出（模拟供应商/流故障）。
      throw out;
    }
    for (final event in out) {
      yield event.done && !event.terminated
          ? AgentStreamEvent(
              content: event.content,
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

AgentStreamEvent _done([String text = '完成']) =>
    AgentStreamEvent(content: text, done: true, terminated: true);

/// 可编程 usage/断供客户端：main 链先报 usage 再断供，fb 链全量重发。
class _UsageChainClient extends AgentClient {
  final List<String> models = [];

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
    models.add(model.id);
    if (model.id == 'main') {
      // 主链：usage 抬高链式基线后断供（非瞬态，直接进回退链切换）。
      yield AgentStreamEvent(promptTokens: 5000, completionTokens: 100);
      throw StateError('主链断供');
    }
    // 备用链：全量重发本步 prompt（Responses 口径 usage 为全轮累计）。
    yield AgentStreamEvent(promptTokens: 7000, completionTokens: 100);
    yield _done('fallback-ok');
  }
}

/// 注入台账清理抛错（经注册表测试钩子）：验证收尾 finally 不跳过会话解锁。
void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  group('skill硬路由失败回退', () {
    test('skill正文加载失败：清空routedSkill回退全量schema', () async {
      final dir = await Directory.systemTemp.createTemp('skill-route-fb-');
      final skillDir =
          Directory('${dir.path}/.my_ide/skills/route-fallback-broken');
      skillDir.createSync(recursive: true);
      File('${skillDir.path}/SKILL.md').writeAsStringSync(
        '---\nname: route-fallback-broken\n'
        'description: hard route fallback regression skill\n'
        'allowed-tools: read_file\n---\n正文占位\n',
      );
      AgentRunner.debugSkillBodyLoaderForTest =
          (name) async => throw Exception('正文加载失败');
      addTearDown(() => AgentRunner.debugSkillBodyLoaderForTest = null);
      final client = _ScriptedClient([
        () => <AgentStreamEvent>[_done()],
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
      final sid = chats.active!.id;
      await runner.run(
        sessionId: sid,
        userText: '/route-fallback-broken 帮我写个文件',
        provider: _plainProvider(),
        model: _model('test-model'),
        rootPath: dir.path,
      );
      // 硬路由已触发（skill 存在且启用），但正文加载失败——
      // 工具集不得被 skill allowed-tools 收紧（此前失败静默吞但仍收紧）。
      expect(
        client.toolsPerRequest.first.contains('write_file'),
        isTrue,
        reason: '正文加载失败必须回退全量 schema，模型不能拿受限工具集空转',
      );
      expect(
        client.toolsPerRequest.first.contains('list_files'),
        isTrue,
        reason: '全量 schema 不因失败路由收紧',
      );
      // 失败路由不注入 skill 正文。
      final systemMsg = client.requests.first
          .where((m) => '${m['role']}' == 'system')
          .map((m) => '${m['content']}')
          .join('\n');
      expect(systemMsg, isNot(contains('# Skill: route-fallback-broken')));
    });
  });

  group('跨供应商fallback计费', () {
    test('主链抬高基线后备用链重发prompt全额入账', () async {
      final dir = await Directory.systemTemp.createTemp('fallback-cost-');
      final chats = ChatStore();
      final client = _UsageChainClient();
      final runner = AgentRunner(
        chats: chats,
        checkpoints: CheckpointStore(),
        client: client,
      );
      runner.retryRounds = 0;
      addTearDown(() async {
        runner.dispose();
        chats.dispose();
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;
      runner.agentProfileBindings['code'] = AgentProfileBinding(
        providerId: 'p1',
        modelId: 'main',
        fallbacks: ['p1/fb-a'],
      );
      runner.activeProfileId = 'code';
      await runner.run(
        sessionId: sid,
        userText: '你好',
        provider: _provider(),
        model: _model('main'),
        rootPath: dir.path,
        providers: [_provider()],
      );
      expect(client.models, ['main', 'fb-a'], reason: '主链断供后切备用链');
      final session = chats.sessionById(sid)!;
      final last = session.messages.last;
      expect(last.role, 'assistant');
      expect(last.text, contains('fallback-ok'));
      // 主链 5000（全轮最大）+ 备用链重发 7000 全额 = 12000。
      // 此前 prevMax 未重置：备用链只计 2000，总额低估为 7000。
      expect(last.promptTokens, 12000,
          reason: 'fallback 切换必须重置链式基线，备用链重发 prompt 全额计费');
    });
  });

  group('失败收尾子代理报告留痕', () {
    test('失败轮已完成子代理的嵌套报告随失败消息落盘', () async {
      // 回环 SSE：research 子代理一次 content 即完成，产出进入嵌套报告。
      final server = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() async => await server.close(force: true));
      server.listen((req) async {
        final body = 'data: {"choices":[{"delta":{"content":"子代理调研结论"}}],'
            '"usage":{"prompt_tokens":10,"completion_tokens":4}}\n\n'
            'data: [DONE]\n\n';
        req.response.headers.contentType = ContentType('text', 'event-stream');
        req.response.statusCode = 200;
        req.response.add(utf8.encode(body));
        await req.response.close();
      });
      final client = _ScriptedClient([
        () => <AgentStreamEvent>[
              AgentStreamEvent(
                toolCall: AgentToolCall(
                  id: 's1',
                  name: 'spawn_subagent',
                  arguments: {'task': '调研X', 'files': const <String>[]},
                ),
              ),
              _done(),
            ],
        () => throw StateError('注入失败'),
      ]);
      final dir = await Directory.systemTemp.createTemp('fail-subreport-');
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(
        chats: chats,
        checkpoints: cps,
        client: client,
      );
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
        userText: '派子代理后失败',
        provider: AiProviderConfig(
          id: 'test-provider',
          name: 'Test',
          baseUrl: 'http://127.0.0.1:${server.port}/v1/chat/completions',
          fullUrl: true,
        ),
        model: _model('test-model'),
        rootPath: dir.path,
      );
      final last = chats.sessionById(sid)!.messages.last;
      expect(last.role, 'assistant');
      expect(last.text, contains('请求失败'));
      expect(last.subAgents, isNotEmpty,
          reason: '失败/中断收尾必须携带当代子代理嵌套报告，不留到下轮被清');
      expect(last.subAgents.first.task, '调研X');
      expect(last.subAgents.first.output, contains('子代理调研结论'));
    });
  });

  group('删会话清理轮次绑定快照', () {
    test('dropSessionState后绑定桶无该会话', () async {
      final dir = await Directory.systemTemp.createTemp('drop-binding-');
      final client = _ScriptedClient([
        () => <AgentStreamEvent>[_done()],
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
      final sid = chats.active!.id;
      await runner.run(
        sessionId: sid,
        userText: '你好',
        provider: _plainProvider(),
        model: _model('test-model'),
        rootPath: dir.path,
      );
      expect(runner.turnBindingForTest(sid), isNotNull,
          reason: 'run 入口写入轮次绑定快照');
      await runner.dropSessionState(sid);
      expect(runner.turnBindingForTest(sid), isNull,
          reason: '删会话必须清轮次绑定快照（残留即泄漏且可发起幽灵请求）');
    });
  });

  group('收尾清理抛错容错', () {
    test('endSessionLedger抛错仍解锁会话', () async {
      AppLogger.instance.clearForTest();
      ToolRegistry.debugEndSessionLedgerForTest =
          (sessionId) => throw StateError('注入台账清理失败');
      addTearDown(() => ToolRegistry.debugEndSessionLedgerForTest = null);
      final dir = await Directory.systemTemp.createTemp('finally-unlock-');
      final client = _ScriptedClient([
        () => <AgentStreamEvent>[_done()],
      ]);
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(
        chats: chats,
        checkpoints: cps,
        client: client,
      );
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
      // 收尾台账清理被注入抛错：run 不得炸出、会话锁必须释放。
      await runner.run(
        sessionId: sid,
        userText: '你好',
        provider: _plainProvider(),
        model: _model('test-model'),
        rootPath: dir.path,
      );
      expect(chats.isSessionLocked(sid), isFalse,
          reason: '收尾清理抛错不得跳过 unlock（否则会话永久在途饿死）');
      expect(
        AppLogger.instance.recent
            .any((e) => e.message.contains('run 收尾清理会话台账失败')),
        isTrue,
        reason: '清理失败必须留痕',
      );
    });
  });
}
