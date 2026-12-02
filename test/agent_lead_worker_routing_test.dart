// F5 Lead/Worker 双模型分工（Goose lead-worker 口径）：
// 三态路由（初始 lead / 连续 K 轮普通执行步降级 worker / 失败 M 轮或关键动作回切
// lead）+ 未配置 worker 时行为与现状完全一致。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_lead_worker.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 记录每次请求实际使用的 provider/model，并按脚本回放（支持按下标抛错
/// 模拟 worker 轮请求失败）。
class _LeadWorkerClient extends AgentClient {
  _LeadWorkerClient(this.script, {this.failAtIndexes = const {}}) : super();

  final List<List<AgentStreamEvent>> script;
  final Set<int> failAtIndexes;
  final List<List<Map<String, dynamic>>> requests = [];
  final List<String> modelIds = [];
  final List<String> providerIds = [];

  @override
  Stream<AgentStreamEvent> streamChatWithTools({
    required AiProviderConfig provider,
    required AiModelOption model,
    required List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>>? tools,
    bool toolChoiceAuto = true,
    String? previousResponseId,
    String sessionId = '',
    int? maxTokens,
  }) async* {
    requests.add([for (final m in messages) Map<String, dynamic>.from(m)]);
    modelIds.add(model.id);
    providerIds.add(provider.id);
    final idx = requests.length - 1;
    if (failAtIndexes.contains(idx)) {
      throw Exception('HTTP 500: worker boom');
    }
    if (idx >= script.length) return;
    for (final event in script[idx]) {
      yield event.done && !event.terminated
          ? AgentStreamEvent(
              content: event.content,
              done: true,
              terminated: true,
            )
          : event;
    }
  }
}

AiProviderConfig _provider(String id) => AiProviderConfig(
      id: id,
      name: id,
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
      models: [
        AiModelOption(id: id == 'p1' ? 'lead-model' : 'worker-model'),
      ],
    );

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  tearDown(() async {
    // 清理绑定与策略键，避免用例间泄漏（mock prefs 为进程内共享）。
    await SettingsStore.instance.setString('agentProfileBindings', '');
    await SettingsStore.instance.setString('agentActiveProfile', '');
    await SettingsStore.instance.setInt('agentLeadWorkerRouteK', 3);
    await SettingsStore.instance.setInt('agentLeadWorkerFailM', 2);
  });

  group('F5 路由纯函数', () {
    test('未配置 worker 恒 lead（含普通轮数已达标/失败在场）', () {
      expect(
        AgentLeadWorkerRouter.routeForNextTurn(
          workerConfigured: false,
          consecutiveOrdinaryTurns: 99,
          workerConsecutiveFailures: 0,
          criticalAction: false,
        ),
        AgentModelRole.lead,
      );
      expect(
        AgentLeadWorkerRouter.routeForNextTurn(
          workerConfigured: false,
          consecutiveOrdinaryTurns: 0,
          workerConsecutiveFailures: 5,
          criticalAction: false,
        ),
        AgentModelRole.lead,
      );
    });

    test('三态：初始 lead → 连续 K 轮普通执行步降级 worker → 失败 M 轮回切 lead', () {
      const k = 3;
      const m = 2;
      bool lead(AgentModelRole r) => r == AgentModelRole.lead;
      // 初始与累计期恒 lead。
      for (var i = 0; i < k; i++) {
        expect(
          lead(
            AgentLeadWorkerRouter.routeForNextTurn(
              workerConfigured: true,
              consecutiveOrdinaryTurns: i,
              workerConsecutiveFailures: 0,
              criticalAction: false,
              routeAfterOrdinaryTurns: k,
              maxWorkerFailures: m,
            ),
          ),
          isTrue,
          reason: '连续普通轮 $i < K 应保持 lead',
        );
      }
      // 达 K 降级 worker。
      expect(
        AgentLeadWorkerRouter.routeForNextTurn(
          workerConfigured: true,
          consecutiveOrdinaryTurns: k,
          workerConsecutiveFailures: 0,
          criticalAction: false,
          routeAfterOrdinaryTurns: k,
          maxWorkerFailures: m,
        ),
        AgentModelRole.worker,
      );
      // worker 失败未达 M：再给一次机会仍 worker。
      expect(
        AgentLeadWorkerRouter.routeForNextTurn(
          workerConfigured: true,
          consecutiveOrdinaryTurns: 0,
          workerConsecutiveFailures: m - 1,
          criticalAction: false,
          routeAfterOrdinaryTurns: k,
          maxWorkerFailures: m,
        ),
        AgentModelRole.worker,
      );
      // worker 连续失败达 M：回切 lead。
      expect(
        AgentLeadWorkerRouter.routeForNextTurn(
          workerConfigured: true,
          consecutiveOrdinaryTurns: 0,
          workerConsecutiveFailures: m,
          criticalAction: false,
          routeAfterOrdinaryTurns: k,
          maxWorkerFailures: m,
        ),
        AgentModelRole.lead,
      );
      // 关键动作（Plan/Review/压缩）恒 lead。
      expect(
        AgentLeadWorkerRouter.routeForNextTurn(
          workerConfigured: true,
          consecutiveOrdinaryTurns: k,
          workerConsecutiveFailures: 0,
          criticalAction: true,
          routeAfterOrdinaryTurns: k,
          maxWorkerFailures: m,
        ),
        AgentModelRole.lead,
      );
    });

    test('状态机：普通轮累计、失败计数归属 worker、关键动作整体清零', () {
      final router = AgentLeadWorkerRouter(
        routeAfterOrdinaryTurns: 2,
        maxWorkerFailures: 2,
      );
      // 两轮 lead 普通执行。
      expect(
        router.route(workerConfigured: true, criticalAction: false),
        AgentModelRole.lead,
      );
      router.recordTurn(const LeadWorkerTurnSummary(ordinary: true));
      expect(
        router.route(workerConfigured: true, criticalAction: false),
        AgentModelRole.lead,
      );
      router.recordTurn(const LeadWorkerTurnSummary(ordinary: true));
      // 第 3 轮降级 worker。
      expect(
        router.route(workerConfigured: true, criticalAction: false),
        AgentModelRole.worker,
      );
      expect(router.onWorker, isTrue);
      router.recordTurn(const LeadWorkerTurnSummary(ordinary: true));
      // worker 失败 1 轮（<M）：仍 worker。
      router.recordTurn(const LeadWorkerTurnSummary(failed: true));
      expect(router.workerConsecutiveFailures, 1);
      expect(
        router.route(workerConfigured: true, criticalAction: false),
        AgentModelRole.worker,
      );
      // 再失败 1 轮（达 M）：回切 lead，且关键动作清零全部计数。
      router.recordTurn(const LeadWorkerTurnSummary(failed: true));
      expect(router.workerConsecutiveFailures, 2);
      expect(
        router.route(workerConfigured: true, criticalAction: false),
        AgentModelRole.lead,
      );
      router.route(workerConfigured: true, criticalAction: false);
      router.recordTurn(
        const LeadWorkerTurnSummary(critical: true),
      );
      expect(router.consecutiveOrdinaryTurns, 0);
      expect(router.workerConsecutiveFailures, 0);
      expect(router.onWorker, isFalse);
    });
  });

  group('F5 主链路由接入', () {
    test('未配置 worker：两轮请求均用会话模型（与现状一致）', () async {
      final dir = await Directory.systemTemp.createTemp('f5-unchanged-');
      // 绑定只配 lead 主模型（不含 worker 键）。
      await SettingsStore.instance.setString(
        'agentProfileBindings',
        jsonEncode({
          'code': {'providerId': 'p1', 'modelId': 'lead-model'},
        }),
      );
      await SettingsStore.instance.setString('agentActiveProfile', 'code');
      final client = _LeadWorkerClient([
        [AgentStreamEvent(content: 'A'), AgentStreamEvent(done: true)],
        [AgentStreamEvent(content: 'B'), AgentStreamEvent(done: true)],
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
      runner.loadSettings(SettingsStore.instance);
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;

      await runner.run(
        sessionId: sid,
        userText: '第一问',
        provider: _provider('p1'),
        model: AiModelOption(id: 'lead-model'),
        rootPath: dir.path,
      );
      await runner.run(
        sessionId: sid,
        userText: '第二问',
        provider: _provider('p1'),
        model: AiModelOption(id: 'lead-model'),
        rootPath: dir.path,
      );

      expect(client.modelIds, ['lead-model', 'lead-model']);
      expect(client.providerIds, ['p1', 'p1']);
    });

    test('配置 worker 且 K=1：首轮 lead，连续普通执行轮后降级 worker', () async {
      final dir = await Directory.systemTemp.createTemp('f5-degrade-');
      await SettingsStore.instance.setString(
        'agentProfileBindings',
        jsonEncode({
          'code': {'workerProviderId': 'p2', 'workerModelId': 'worker-model'},
        }),
      );
      await SettingsStore.instance.setString('agentActiveProfile', 'code');
      await SettingsStore.instance.setInt('agentLeadWorkerRouteK', 1);
      final client = _LeadWorkerClient([
        [AgentStreamEvent(content: 'A'), AgentStreamEvent(done: true)],
        [AgentStreamEvent(content: 'B'), AgentStreamEvent(done: true)],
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
      runner.loadSettings(SettingsStore.instance);
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;

      await runner.run(
        sessionId: sid,
        userText: '第一问',
        provider: _provider('p1'),
        model: AiModelOption(id: 'lead-model'),
        rootPath: dir.path,
        providers: [_provider('p1'), _provider('p2')],
      );
      // 首次 run 普通完成：连续普通执行步=1 ≥ K=1。
      await runner.run(
        sessionId: sid,
        userText: '第二问',
        provider: _provider('p1'),
        model: AiModelOption(id: 'lead-model'),
        rootPath: dir.path,
        providers: [_provider('p1'), _provider('p2')],
      );

      expect(client.modelIds, ['lead-model', 'worker-model']);
      expect(client.providerIds, ['p1', 'p2']);
    });

    test('worker 连续失败达 M=1：回切 lead', () async {
      final dir = await Directory.systemTemp.createTemp('f5-failback-');
      await SettingsStore.instance.setString(
        'agentProfileBindings',
        jsonEncode({
          'code': {'workerProviderId': 'p2', 'workerModelId': 'worker-model'},
        }),
      );
      await SettingsStore.instance.setString('agentActiveProfile', 'code');
      await SettingsStore.instance.setInt('agentLeadWorkerRouteK', 1);
      await SettingsStore.instance.setInt('agentLeadWorkerFailM', 1);
      final client = _LeadWorkerClient(
        [
          [AgentStreamEvent(content: 'A'), AgentStreamEvent(done: true)],
          const [],
          [AgentStreamEvent(content: 'C'), AgentStreamEvent(done: true)],
        ],
        failAtIndexes: {1},
      );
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
      runner.loadSettings(SettingsStore.instance);
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;

      // 轮1 lead 普通；轮2 worker 请求失败（failed 计入 M）；轮3 回切 lead。
      await runner.run(
        sessionId: sid,
        userText: '第一问',
        provider: _provider('p1'),
        model: AiModelOption(id: 'lead-model'),
        rootPath: dir.path,
        providers: [_provider('p1'), _provider('p2')],
      );
      await runner.run(
        sessionId: sid,
        userText: '第二问',
        provider: _provider('p1'),
        model: AiModelOption(id: 'lead-model'),
        rootPath: dir.path,
        providers: [_provider('p1'), _provider('p2')],
      );
      await runner.run(
        sessionId: sid,
        userText: '第三问',
        provider: _provider('p1'),
        model: AiModelOption(id: 'lead-model'),
        rootPath: dir.path,
        providers: [_provider('p1'), _provider('p2')],
      );

      expect(client.modelIds, ['lead-model', 'worker-model', 'lead-model']);
      expect(client.providerIds, ['p1', 'p2', 'p1']);
    });
  });
}
