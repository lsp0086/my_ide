// B3 Architect/Editor 双模型分工 + B4 有序回退链回归：
// editor 绑定路由（Agent 执行跳发往 editor 模型，关闭零差异）、
// 回退链解析（fallbacks 优先/单条 fallback 兼容/坏项跳过）、
// 链端到端切换（主模型失败按链切换续跑、气泡提示、全失败才报错、
// 下一轮回主模型）。测试不写轮次标签（迭代规则），按能力命名。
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

AiProviderConfig _provider() => AiProviderConfig(
      id: 'p1',
      name: 'P1',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
      models: [
        AiModelOption(id: 'main'),
        AiModelOption(id: 'fb-a'),
        AiModelOption(id: 'fb-b'),
        AiModelOption(id: 'editor-m'),
      ],
    );

AiModelOption _model() => AiModelOption(id: 'main');

/// 可编程失败客户端：按模型 id 决定抛错或成功，并记录每次请求的模型 id。
class _ChainClient extends AgentClient {
  _ChainClient({this.failModels = const {}});

  /// 这些模型 id 的请求直接抛 429（transient 口径）。
  final Set<String> failModels;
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
    if (failModels.contains(model.id)) {
      throw Exception('HTTP 429: rate limited (model=${model.id})');
    }
    yield AgentStreamEvent(content: 'ok-via-${model.id}');
    yield AgentStreamEvent(done: true, terminated: true);
  }
}

Future<Directory> _tempDir(String prefix) =>
    Directory.systemTemp.createTemp(prefix);

AgentRunner _buildRunner({
  required ChatStore chats,
  required AgentClient client,
}) => AgentRunner(chats: chats, checkpoints: CheckpointStore(), client: client);

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  group('B4 回退链解析', () {
    test('fallbacks 多项按序成链；单条 fallback 兼容为链长 1', () {
      final provider = _provider();
      final model = _model();
      final r1 = AgentProfiles.resolveBinding(
        AgentProfileBinding(
          providerId: 'p1',
          modelId: 'main',
          fallbacks: ['p1/fb-a', 'p1/fb-b'],
        ),
        provider,
        model,
        providers: [provider],
      );
      expect(r1.fallbackChain.map((e) => e.$2.id).toList(), ['fb-a', 'fb-b']);
      expect(r1.fallbackModel?.id, 'fb-a', reason: '单条字段取链首兼容');

      final r2 = AgentProfiles.resolveBinding(
        AgentProfileBinding(
          providerId: 'p1',
          modelId: 'main',
          fallback: 'p1/fb-a',
        ),
        provider,
        model,
        providers: [provider],
      );
      expect(r2.fallbackChain.map((e) => e.$2.id).toList(), ['fb-a']);

      final r3 = AgentProfiles.resolveBinding(
        const AgentProfileBinding(providerId: 'p1', modelId: 'main'),
        provider,
        model,
        providers: [provider],
      );
      expect(r3.fallbackChain, isEmpty, reason: '未配置回退=空链，行为与旧版一致');
    });

    test('链上打错的供应商项跳过不致命，其余项照常成链', () {
      final provider = _provider();
      final r = AgentProfiles.resolveBinding(
        AgentProfileBinding(
          providerId: 'p1',
          modelId: 'main',
          fallbacks: ['nope/missing', 'p1/fb-a'],
        ),
        provider,
        _model(),
        providers: [provider],
      );
      expect(r.fallbackChain.map((e) => e.$2.id).toList(), ['fb-a']);
    });

    test('binding JSON round-trip 保留 fallbacks 与 editor 绑定', () {
      const b = AgentProfileBinding(
        providerId: 'p1',
        modelId: 'main',
        fallbacks: ['p1/fb-a', 'p1/fb-b'],
        editorProviderId: 'p1',
        editorModelId: 'editor-m',
      );
      final j = b.toJson();
      final back = AgentProfileBinding.fromJson(Map<String, dynamic>.from(j));
      expect(back.fallbacks, ['p1/fb-a', 'p1/fb-b']);
      expect(back.editorProviderId, 'p1');
      expect(back.editorModelId, 'editor-m');
    });
  });

  group('B3 editor 绑定路由', () {
    test('Agent 主链请求发往 editor 模型；未配置时沿用主绑定（零差异）', () async {
      final dir = await _tempDir('b3-editor-');
      final chats = ChatStore();
      final client = _ChainClient();
      final runner = _buildRunner(chats: chats, client: client);
      try {
        await chats.loadForProject(dir.path);
        await chats.newChat();
        final sid = chats.active!.id;
        runner.agentProfileBindings['code'] = AgentProfileBinding(
          providerId: 'p1',
          modelId: 'main',
          editorProviderId: 'p1',
          editorModelId: 'editor-m',
        );
        runner.activeProfileId = 'code';
        await runner.run(
          sessionId: sid,
          userText: '你好',
          provider: _provider(),
          model: _model(),
          rootPath: dir.path,
          providers: [_provider()],
          maxSteps: 2,
        );
        expect(client.models, isNotEmpty);
        expect(
          client.models.first,
          'editor-m',
          reason: 'Agent 执行跳应发往 editor 绑定模型（第二跳）',
        );

        // 关闭 editor：同绑定去掉 editor 两键 → 回主绑定（零差异口径）。
        final chats2 = ChatStore();
        final client2 = _ChainClient();
        final runner2 = _buildRunner(chats: chats2, client: client2);
        try {
          await chats2.loadForProject(dir.path);
          await chats2.newChat();
          final sid2 = chats2.active!.id;
          runner2.agentProfileBindings['code'] = AgentProfileBinding(
            providerId: 'p1',
            modelId: 'main',
          );
          runner2.activeProfileId = 'code';
          await runner2.run(
            sessionId: sid2,
            userText: '你好',
            provider: _provider(),
            model: _model(),
            rootPath: dir.path,
            providers: [_provider()],
            maxSteps: 2,
          );
          expect(client2.models.first, 'main');
        } finally {
          runner2.dispose();
          chats2.dispose();
        }
      } finally {
        runner.dispose();
        chats.dispose();
        safeDeleteDirSync(dir);
      }
    });
  });

  group('B4 回退链端到端', () {
    test('主模型失败按链切换续跑完成该轮；气泡有切换提示', () async {
      final dir = await _tempDir('b4-chain-');
      final chats = ChatStore();
      // main 与 fb-a 持续 429，fb-b 成功。
      final client = _ChainClient(failModels: {'main', 'fb-a'});
      final runner = _buildRunner(chats: chats, client: client);
      try {
        await chats.loadForProject(dir.path);
        await chats.newChat();
        final sid = chats.active!.id;
        runner.agentProfileBindings['code'] = AgentProfileBinding(
          providerId: 'p1',
          modelId: 'main',
          fallbacks: ['p1/fb-a', 'p1/fb-b'],
        );
        runner.activeProfileId = 'code';
        runner.retryRounds = 0;
        await runner.run(
          sessionId: sid,
          userText: '你好',
          provider: _provider(),
          model: _model(),
          rootPath: dir.path,
          providers: [_provider()],
          maxSteps: 2,
        );
        // 链顺序：main（含瞬态重试）→ fb-a（含瞬态重试）→ fb-b 成功。
        expect(client.models.first, 'main');
        expect(client.models, contains('fb-a'));
        expect(client.models, contains('fb-b'));
        expect(client.models.last, 'fb-b', reason: '链按序切换，尾项成功收尾');
        final session = chats.sessionById(sid)!;
        final reply = session.messages
            .where((m) => m.role == 'assistant')
            .map((m) => m.text)
            .join('\n');
        expect(reply, contains('模型回退'), reason: '气泡应有切换提示');
        expect(reply, contains('fb-b'));
        expect(reply, contains('ok-via-fb-b'));
      } finally {
        runner.dispose();
        chats.dispose();
        safeDeleteDirSync(dir);
      }
    });

    test('下一轮回主模型（链按轮重解析，不粘滞）', () async {
      final dir = await _tempDir('b4-reset-');
      final chats = ChatStore();
      final client = _ChainClient();
      final runner = _buildRunner(chats: chats, client: client);
      try {
        await chats.loadForProject(dir.path);
        await chats.newChat();
        final sid = chats.active!.id;
        runner.agentProfileBindings['code'] = AgentProfileBinding(
          providerId: 'p1',
          modelId: 'main',
          fallbacks: ['p1/fb-a'],
        );
        runner.activeProfileId = 'code';
        for (var i = 0; i < 2; i++) {
          await runner.run(
            sessionId: sid,
            userText: '第${i + 1}问',
            provider: _provider(),
            model: _model(),
            rootPath: dir.path,
            providers: [_provider()],
            maxSteps: 2,
          );
        }
        // 两轮的首次请求都是 main：链只在轮内生效，不跨轮粘滞。
        expect(client.models.where((m) => m == 'main').length, 2);
      } finally {
        runner.dispose();
        chats.dispose();
        safeDeleteDirSync(dir);
      }
    });
  });
}
