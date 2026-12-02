// G2-A Architect 双模型管线回归（Aider architect/editor 双模型、Continue
// model-roles 口径，https://aider.chat/docs/usage/modes.html 、
// https://docs.continue.dev/customize/model-roles/00-intro）。
// 校验标准：
// (1) profile 配置规划模型绑定（planProviderId/planModelId）后：
//     Plan 模式主链请求与 /review 审查子 Agent 请求路由到绑定 provider/model；
// (2) 未配置绑定时 Plan/Review 行为不变（沿用会话 provider/model）；
//     Agent 模式主链恒用会话模型。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_profiles.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

AiProviderConfig providerOf(String id, String modelId, [String? fullUrl]) =>
    AiProviderConfig(
      id: id,
      name: id,
      baseUrl: fullUrl ?? 'http://127.0.0.1',
      fullUrl: fullUrl != null,
      models: [AiModelOption(id: modelId, enabled: true)],
    );

AiModelOption modelOf(String id) => AiModelOption(id: id);

/// 记录型假客户端：记录每次请求的 provider.id/model.id/messages。
class _RecordingClient extends AgentClient {
  final List<String> providerIds = [];
  final List<String> modelIds = [];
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
    providerIds.add(provider.id);
    modelIds.add(model.id);
    requests.add([for (final m in messages) Map<String, dynamic>.from(m)]);
    yield AgentStreamEvent(
      content: '计划：先读文件再改',
      done: true,
      terminated: true,
    );
  }
}

/// 记录+脚本混合假客户端：按调用序回放脚本并记录 provider/model，
/// [gatedRequestIndex] 命中时 done 事件前挂起（并行交错窗口用）。
class _GatedScriptClient extends AgentClient {
  _GatedScriptClient(this.script) : super();

  final List<List<AgentStreamEvent>> script;
  final List<String> providerIds = [];
  final List<String> modelIds = [];
  final List<List<Map<String, dynamic>>> requests = [];
  int? gatedRequestIndex;
  Completer<void>? doneGate;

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
    providerIds.add(provider.id);
    modelIds.add(model.id);
    requests.add([for (final m in messages) Map<String, dynamic>.from(m)]);
    final idx = requests.length - 1;
    if (idx >= script.length) return;
    for (final event in script[idx]) {
      if (event.done && gatedRequestIndex == idx && doneGate != null) {
        await doneGate!.future;
      }
      yield event.done && !event.terminated
          ? AgentStreamEvent(
              content: event.content,
              done: event.done,
              terminated: true,
            )
          : event;
    }
  }
}

/// 本地回环端点：记录子 Agent 请求体的 model 字段，统一回 SSE 文本。
Future<(HttpServer, List<String>)> _startModelRecordingServer(
  String content,
) async {
  final modelIds = <String>[];
  final server = await HttpServer.bind('127.0.0.1', 0);
  server.listen((req) async {
    try {
      final body = await utf8.decoder.bind(req).join();
      try {
        final decoded = jsonDecode(body);
        if (decoded is Map<String, dynamic>) {
          modelIds.add('${decoded['model'] ?? ''}');
        }
      } catch (_) {}
    } catch (_) {}
    final sse =
        'data: {"choices":[{"delta":{"content":${jsonEncode(content)}}}],'
        '"usage":{"prompt_tokens":100,"completion_tokens":20}}\n\n'
        'data: [DONE]\n\n';
    try {
      req.response.headers.contentType = ContentType('text', 'event-stream');
      req.response.statusCode = 200;
      req.response.add(utf8.encode(sse));
      await req.response.close();
    } catch (_) {}
  });
  return (server, modelIds);
}

AgentRunner _newRunner(ChatStore chats, AgentClient client) {
  final cps = CheckpointStore();
  final runner = AgentRunner(
    chats: chats,
    checkpoints: cps,
    client: client,
  );
  addTearDown(() {
    runner.dispose();
    cps.dispose();
  });
  return runner;
}

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  group('G2-A AgentProfileBinding 规划模型字段', () {
    test('planProviderId/planModelId 序列化往返与解析容错', () {
      const b = AgentProfileBinding(
        providerId: 'p1',
        modelId: 'm1',
        fallback: 'p1/m1',
        planProviderId: 'p2',
        planModelId: 'm2',
      );
      final restored = AgentProfileBinding.fromJson(b.toJson());
      expect(restored.planProviderId, 'p2');
      expect(restored.planModelId, 'm2');
      expect(restored.providerId, 'p1');
      expect(restored.fallback, 'p1/m1');
      // 旧数据无 plan 两键：解析为 null（沿用会话模型）。
      final legacy = AgentProfileBinding.fromJson({
        'providerId': 'p1',
        'modelId': 'm1',
      });
      expect(legacy.planProviderId, isNull);
      expect(legacy.planModelId, isNull);
      // parseBindings 透传 plan 键。
      final map = AgentProfiles.parseBindings(
        jsonEncode({
          'architect': {'planProviderId': 'px', 'planModelId': 'mx'},
        }),
      );
      expect(map['architect']?.planProviderId, 'px');
      expect(map['architect']?.planModelId, 'mx');
    });
  });

  group('G2-A Plan 模式主链路由', () {
    test('配置规划绑定后 Plan 请求路由到绑定 provider/model；Agent 模式仍用会话模型',
        () async {
      final dir = await Directory.systemTemp.createTemp('g2a_plan_');
      addTearDown(() => dir.delete(recursive: true).catchError((_) => dir));
      final mainProvider = providerOf('main-provider', 'main-model');
      final planProvider = providerOf('plan-provider', 'plan-model');
      final client = _RecordingClient();
      final chats = ChatStore();
      addTearDown(chats.dispose);
      final runner = _newRunner(chats, client);
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;

      runner.agentProfileBindings = {
        'architect': const AgentProfileBinding(
          planProviderId: 'plan-provider',
          planModelId: 'plan-model',
        ),
      };
      runner.activeProfileId = 'architect';

      // Plan 模式：主链请求路由到规划绑定。
      runner.setMode(AgentMode.plan);
      await runner.run(
        sessionId: sid,
        userText: '做个计划',
        provider: mainProvider,
        model: modelOf('main-model'),
        rootPath: dir.path,
        providers: [mainProvider, planProvider],
      );
      expect(client.providerIds, hasLength(1));
      expect(client.providerIds.first, 'plan-provider',
          reason: 'G2-A：Plan 模式请求应路由到 planProviderId');
      expect(client.modelIds.first, 'plan-model',
          reason: 'G2-A：Plan 模式请求应路由到 planModelId');
      // 规划绑定按会话分桶（并行 run() 不互踩），路由行为即断言面。

      // Agent 模式：主链仍用会话模型（双模型只影响 Plan/Review）。
      final client2 = _RecordingClient();
      final runner2 = _newRunner(chats, client2);
      await chats.newChat();
      final sid2 = chats.active!.id;
      runner2.agentProfileBindings = runner.agentProfileBindings;
      runner2.activeProfileId = 'architect';
      runner2.setMode(AgentMode.agent);
      await runner2.run(
        sessionId: sid2,
        userText: '直接改文件',
        provider: mainProvider,
        model: modelOf('main-model'),
        rootPath: dir.path,
        providers: [mainProvider, planProvider],
      );
      expect(client2.providerIds, hasLength(1));
      expect(client2.providerIds.first, 'main-provider');
      expect(client2.modelIds.first, 'main-model');
    });

    test('未配置规划绑定时 Plan 模式行为不变（沿用会话 provider/model）',
        () async {
      final dir = await Directory.systemTemp.createTemp('g2a_plain_');
      addTearDown(() => dir.delete(recursive: true).catchError((_) => dir));
      final mainProvider = providerOf('main-provider', 'main-model');
      final client = _RecordingClient();
      final chats = ChatStore();
      addTearDown(chats.dispose);
      final runner = _newRunner(chats, client);
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;

      runner.setMode(AgentMode.plan);
      await runner.run(
        sessionId: sid,
        userText: '做个计划',
        provider: mainProvider,
        model: modelOf('main-model'),
        rootPath: dir.path,
      );
      expect(client.providerIds.first, 'main-provider',
          reason: '未配置绑定：Plan 模式沿用会话 provider');
      expect(client.modelIds.first, 'main-model');
    });

    test('并行会话规划绑定按会话隔离：B 开轮不改写 A 在读的绑定', () async {
      // A（Plan+architect 绑定）在途时用户清空 profile 开 B：此前
      // planBindingProvider/Model 为实例级单份，B 的 run() 入口清残留会
      // 改写 A 正在读取的绑定，A 的下一轮 Plan 路由静默回落会话模型。
      // 修复后按会话分桶，A 后续轮次仍路由 plan-provider。
      final dir = await Directory.systemTemp.createTemp('g2a_parallel_');
      addTearDown(() => dir.delete(recursive: true).catchError((_) => dir));
      final mainProvider = providerOf('main-provider', 'main-model');
      final planProvider = providerOf('plan-provider', 'plan-model');
      final client = _GatedScriptClient([
        [AgentStreamEvent(content: 'A回复一', done: true)],
        [AgentStreamEvent(content: 'B回复', done: true)],
        [AgentStreamEvent(content: 'A回复二', done: true)],
      ]);
      final chats = ChatStore();
      addTearDown(chats.dispose);
      final runner = _newRunner(chats, client);
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sidA = chats.active!.id;
      await chats.newChat();
      final sidB = chats.active!.id;

      runner.agentProfileBindings = {
        'architect': const AgentProfileBinding(
          planProviderId: 'plan-provider',
          planModelId: 'plan-model',
        ),
      };
      runner.activeProfileId = 'architect';
      runner.setMode(AgentMode.plan);

      // A 开轮：首个请求 done 事件前挂起（在途窗口）。
      client.gatedRequestIndex = 0;
      client.doneGate = Completer<void>();
      final futA = runner.run(
        sessionId: sidA,
        userText: 'A的问题',
        provider: mainProvider,
        model: modelOf('main-model'),
        rootPath: dir.path,
        providers: [mainProvider, planProvider],
      );
      for (var i = 0; i < 100 && client.requests.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      // 排队追问：让 A 在本轮结束后继续下一轮（读绑定时点在 B run 之后）。
      runner.queueMessage('A追问', sessionId: sidA);

      // 用户清空 profile 后开 B：B 的 run 入口走"清残留"分支。
      runner.activeProfileId = null;
      await runner.run(
        sessionId: sidB,
        userText: 'B的问题',
        provider: mainProvider,
        model: modelOf('main-model'),
        rootPath: dir.path,
        providers: [mainProvider, planProvider],
      );

      // 放行 A：续轮的 provider 读取发生在 B run 入口写入之后。
      client.doneGate!.complete();
      await futA;

      expect(client.providerIds[0], 'plan-provider',
          reason: 'A 首轮按绑定路由');
      expect(client.providerIds[1], 'main-provider',
          reason: 'B 无绑定沿用会话模型');
      expect(client.providerIds[2], 'plan-provider',
          reason: 'A 续轮绑定不受 B run 入口改写影响（按会话分桶）');
    });
  });

  group('G2-A /review 审查子 Agent 路由', () {
    test('配置规划绑定后审查请求落到绑定 provider 的端点与模型', () async {
      final dir = await Directory.systemTemp.createTemp('g2a_rev_');
      addTearDown(() => dir.delete(recursive: true).catchError((_) => dir));
      // git 仓 + 工作区改动 → git diff HEAD 非空（审查来源）。
      Future<void> git(List<String> args) async {
        final r = await Process.run('git', args, workingDirectory: dir.path);
        if (r.exitCode != 0) fail('git ${args.join(" ")} 失败：${r.stderr}');
      }

      await git(['init']);
      await git(['config', 'user.email', 't@example.com']);
      await git(['config', 'user.name', 'tester']);
      final f = File('${dir.path}/lib/a.dart')..createSync(recursive: true);
      f.writeAsStringSync('int add(int a, int b) => a + b;\n');
      await git(['add', '-A']);
      await git(['commit', '-m', 'init']);
      f.writeAsStringSync(
        'int add(int a, int b) => a + b;\nint div(int a, int b) => a ~/ b;\n',
      );

      // 主/规划两个端点：审查请求应只落规划端点。
      final (mainServer, mainModels) =
          await _startModelRecordingServer('主模型输出');
      final (planServer, planModels) =
          await _startModelRecordingServer('- lib/a.dart:2 — 除零风险 — 判零');
      addTearDown(() {
        mainServer.close(force: true);
        planServer.close(force: true);
      });

      final mainProvider = providerOf(
        'main-provider',
        'main-model',
        'http://127.0.0.1:${mainServer.port}/v1/chat/completions',
      );
      final planProvider = providerOf(
        'plan-provider',
        'plan-model-x',
        'http://127.0.0.1:${planServer.port}/v1/chat/completions',
      );
      final client = _RecordingClient();
      final chats = ChatStore();
      addTearDown(chats.dispose);
      final runner = _newRunner(chats, client);
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;

      runner.agentProfileBindings = {
        'architect': const AgentProfileBinding(
          planProviderId: 'plan-provider',
          planModelId: 'plan-model-x',
        ),
      };
      runner.activeProfileId = 'architect';

      await runner.run(
        sessionId: sid,
        userText: '/review',
        provider: mainProvider,
        model: modelOf('main-model'),
        rootPath: dir.path,
        providers: [mainProvider, planProvider],
      );

      // 审查子 Agent 请求落到规划端点且带绑定模型 id。
      expect(planModels, isNotEmpty,
          reason: 'G2-A：/review 子 Agent 请求应路由到规划供应商端点');
      expect(planModels.every((m) => m == 'plan-model-x'), isTrue);
      expect(mainModels, isEmpty,
          reason: 'G2-A：主链模型不应收到 /review 审查请求');
      // 主循环零模型请求（/review 硬路由不进主循环）。
      expect(client.requests, isEmpty);
      // 结果以助手气泡回显。
      final last = chats.sessionById(sid)!.messages.last;
      expect(last.role, 'assistant');
      expect(last.text, contains('【代码审查'));
      expect(last.text, contains('除零风险'));
    });

    test('未配置绑定时 /review 行为不变（沿用会话 provider/model）', () async {
      final dir = await Directory.systemTemp.createTemp('g2a_revn_');
      addTearDown(() => dir.delete(recursive: true).catchError((_) => dir));
      Future<void> git(List<String> args) async {
        final r = await Process.run('git', args, workingDirectory: dir.path);
        if (r.exitCode != 0) fail('git ${args.join(" ")} 失败：${r.stderr}');
      }

      await git(['init']);
      await git(['config', 'user.email', 't@example.com']);
      await git(['config', 'user.name', 'tester']);
      final f = File('${dir.path}/a.txt')..createSync(recursive: true);
      f.writeAsStringSync('one\n');
      await git(['add', '-A']);
      await git(['commit', '-m', 'init']);
      f.writeAsStringSync('one\ntwo\n');

      final (mainServer, mainModels) =
          await _startModelRecordingServer('未发现问题');
      addTearDown(() => mainServer.close(force: true));
      final mainProvider = providerOf(
        'main-provider',
        'main-model',
        'http://127.0.0.1:${mainServer.port}/v1/chat/completions',
      );
      final client = _RecordingClient();
      final chats = ChatStore();
      addTearDown(chats.dispose);
      final runner = _newRunner(chats, client);
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;

      await runner.run(
        sessionId: sid,
        userText: '/review',
        provider: mainProvider,
        model: modelOf('main-model'),
        rootPath: dir.path,
      );
      expect(mainModels, isNotEmpty);
      expect(mainModels.every((m) => m == 'main-model'), isTrue);
      final last = chats.sessionById(sid)!.messages.last;
      expect(last.role, 'assistant');
      expect(last.text, contains('【代码审查'));
    });
  });
}
