// D4/D5 runner 核心缺陷回归：
// D4：/review 无 diff 源（source==null）时"代码审查子 Agent 运行中"
//     状态必须同步复位——此前空分支不清，状态残留到下一次工具步。
// D5：/context 硬路由必须在 profile 绑定解析之后执行——此前先于绑定，
//     Plan 模式展示的是会话模型窗口，而实际请求走 planBinding 模型，
//     两处分叉（窗口占比按错误 limit 计算）。
import 'dart:async';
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
import 'support/safe_delete.dart';

AiProviderConfig providerOf(String id, String modelId, [int? ctxLen]) =>
    AiProviderConfig(
      id: id,
      name: id,
      baseUrl: 'http://127.0.0.1',
      fullUrl: false,
      models: [
        AiModelOption(id: modelId, enabled: true, contextLength: ctxLen ?? 8000),
      ],
    );

/// 规划绑定专用 provider：plan 模型上下文窗口与会话模型明显不同（64000
/// vs 8000），/context 输出"窗口 X tok"即可分辨展示口径取自哪个模型。
AiProviderConfig planProviderOf(String id, String modelId) => AiProviderConfig(
      id: id,
      name: id,
      baseUrl: 'http://127.0.0.1',
      fullUrl: false,
      models: [
        AiModelOption(id: modelId, enabled: true, contextLength: 64000),
      ],
    );

/// 记录型假客户端：回放一条普通回复并记录 provider/model。
class _RecordingClient extends AgentClient {
  final List<String> providerIds = [];
  final List<String> modelIds = [];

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
    yield AgentStreamEvent(
      content: '好的',
      done: true,
      terminated: true,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    // run() 轮首与子 Agent 路径会触碰 SettingsStore，未初始化即崩。
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  group('D5 /context 绑定解析后执行（Plan 模式展示 planBinding 窗口）', () {
    test('Plan + planBinding：/context 窗口 = planBinding 模型 64000', () async {
      final dir = Directory.systemTemp.createTempSync('d5-context');
      final chats = ChatStore();
      final cps = CheckpointStore();
      final client = _RecordingClient();
      final runner = AgentRunner(
        chats: chats,
        checkpoints: cps,
        client: client,
      );
      try {
        await chats.loadForProject(dir.path);
        await chats.newChat();
        final sid = chats.active!.id;

        final mainProvider = providerOf('main-provider', 'main-model');
        final planProvider = planProviderOf('plan-provider', 'plan-model');
        runner.agentProfileBindings = {
          'architect': const AgentProfileBinding(
            planProviderId: 'plan-provider',
            planModelId: 'plan-model',
          ),
        };
        runner.activeProfileId = 'architect';
        runner.setMode(AgentMode.plan);

        // 前置一轮真实请求（路由到 planBinding，产生请求分桶记录）。
        await runner.run(
          sessionId: sid,
          userText: '先看看项目',
          provider: mainProvider,
          model: AiModelOption(id: 'main-model', contextLength: 8000),
          rootPath: dir.path,
          providers: [mainProvider, planProvider],
        );
        expect(client.providerIds, ['plan-provider'],
            reason: 'Plan 模式请求应路由到规划绑定');

        // /context：不调模型；窗口应按 planBinding 模型（64000）展示。
        await runner.run(
          sessionId: sid,
          userText: '/context',
          provider: mainProvider,
          model: AiModelOption(id: 'main-model', contextLength: 8000),
          rootPath: dir.path,
          providers: [mainProvider, planProvider],
        );
        expect(client.providerIds, hasLength(1),
            reason: '/context 是硬路由，不得再调模型');
        final text = chats.sessionById(sid)!.messages.last.text;
        expect(text, contains('【上下文用量分解】'));
        expect(text, contains('窗口 64000 tok'),
            reason: 'D5：Plan 模式 /context 窗口应取 planBinding 模型');
        expect(text, isNot(contains('窗口 8000 tok')),
            reason: 'D5：不得展示会话模型窗口（此前先于绑定解析的分叉）');
      } finally {
        runner.dispose();
        cps.dispose();
        safeDeleteDirSync(dir);
      }
    });

    test('Agent 模式无 planBinding：/context 窗口 = 会话模型 8000', () async {
      final dir = Directory.systemTemp.createTempSync('d5-agent');
      final chats = ChatStore();
      final cps = CheckpointStore();
      final client = _RecordingClient();
      final runner = AgentRunner(
        chats: chats,
        checkpoints: cps,
        client: client,
      );
      try {
        await chats.loadForProject(dir.path);
        await chats.newChat();
        final sid = chats.active!.id;

        final mainProvider = providerOf('main-provider', 'main-model');
        runner.setMode(AgentMode.agent);
        await runner.run(
          sessionId: sid,
          userText: '先看看项目',
          provider: mainProvider,
          model: AiModelOption(id: 'main-model', contextLength: 8000),
          rootPath: dir.path,
          providers: [mainProvider],
        );
        await runner.run(
          sessionId: sid,
          userText: '/context',
          provider: mainProvider,
          model: AiModelOption(id: 'main-model', contextLength: 8000),
          rootPath: dir.path,
          providers: [mainProvider],
        );
        final text = chats.sessionById(sid)!.messages.last.text;
        expect(text, contains('窗口 8000 tok'),
            reason: 'Agent 模式无 planBinding，沿用会话模型窗口');
      } finally {
        runner.dispose();
        cps.dispose();
        safeDeleteDirSync(dir);
      }
    });
  });

  group('D4 /review 无 diff 源状态复位', () {
    test('无工作区（source 恒空）：运行中状态复位不残留', () async {
      final chats = ChatStore();
      final cps = CheckpointStore();
      final client = _RecordingClient();
      final runner = AgentRunner(
        chats: chats,
        checkpoints: cps,
        client: client,
      );
      try {
        await chats.loadForProject('/tmp');
        await chats.newChat();
        final sid = chats.active!.id;
        await runner.run(
          sessionId: sid,
          userText: '/review',
          provider: providerOf('p', 'm'),
          model: AiModelOption(id: 'm', contextLength: 8000),
          rootPath: null,
        );
        // 无工作区分支：回复含提示，且当前工具状态不得残留"运行中"。
        expect(chats.sessionById(sid)!.messages.last.text, contains('/review'));
        expect(runner.currentToolOf(sid), isNull,
            reason: 'D4：无 diff 源分支不得残留"代码审查子 Agent 运行中"');
      } finally {
        runner.dispose();
        cps.dispose();
      }
    });
  });
}