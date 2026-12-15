// H5 请求级成本核算+花费上限：
// 1) 模型定价表解析（坏条目跳过/同键覆盖/*兜底档）；2) 定价解析命中与回落；
// 3) 账本按表价计费；4) 会话/日双上限的会话侧：上限触发后请求被拒且
// 错误归类为终态（不进重试、不误伤正常轮）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/usage_ledger.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 按调用序回放脚本的假客户端（脚本流代表协议正常完成，done 自动补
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
    int? maxTokens,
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

AiProviderConfig _provider() => AiProviderConfig(
      id: 'test-provider',
      name: 'Test',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

/// 定价表：test-provider/test-model 每 1K prompt 0.5、completion 0——
/// 脚本轮带 promptTokens:1000 即单轮费用恰为 0.5，便于越线断言。
String _testModelPrices() => jsonEncode([
      {
        'provider': 'test-provider',
        'model': 'test-model',
        'promptPricePer1K': 0.5,
        'completionPricePer1K': 0.0,
      },
    ]);

void main() {
  setUpAll(() async {
    // run() 轮首 SkillManager.ensureLoaded 会读 SettingsStore，未初始化即崩。
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  group('H5 模型定价表解析', () {
    test('合法条目解析；坏条目跳过；同键后写覆盖；provider 空归一为 *', () {
      final table = UsageLedger.parseModelPrices(jsonEncode([
        {
          'provider': 'p1',
          'model': 'm1',
          'promptPricePer1K': 2,
          'completionPricePer1K': 10,
        },
        {
          'provider': '',
          'model': 'm2',
          'promptPricePer1K': 1,
          'completionPricePer1K': 1,
        },
        // 缺 provider → model-only 兜底档（归一 *）。
        {'model': 'm3', 'promptPricePer1K': 1, 'completionPricePer1K': 1},
        // 同键后写覆盖前者。
        {
          'provider': 'p1',
          'model': 'm1',
          'promptPricePer1K': 3,
          'completionPricePer1K': 30,
        },
        // 坏条目：缺 model / 负单价 / 缺 completion / 非对象——全部跳过。
        {'provider': 'p1', 'model': '', 'promptPricePer1K': 1, 'completionPricePer1K': 1},
        {'provider': 'p1', 'model': 'm4', 'promptPricePer1K': -1, 'completionPricePer1K': 1},
        {'provider': 'p1', 'model': 'm5', 'promptPricePer1K': 1},
        'not-a-map',
      ]));
      expect(table.length, 3);
      final m1 = table.firstWhere((e) => e.model == 'm1');
      expect(m1.provider, 'p1');
      expect(m1.promptPricePer1K, 3);
      expect(m1.completionPricePer1K, 30);
      expect(table.where((e) => e.model == 'm4' || e.model == 'm5'), isEmpty);
      expect(table.where((e) => e.provider == '*').length, 2);
    });

    test('非 JSON / 非数组 / 空串返回空表', () {
      expect(UsageLedger.parseModelPrices(''), isEmpty);
      expect(UsageLedger.parseModelPrices('not json'), isEmpty);
      expect(UsageLedger.parseModelPrices('{"a":1}'), isEmpty);
      expect(UsageLedger.parseModelPrices('null'), isEmpty);
    });
  });

  group('H5 定价解析与账本计费', () {
    test('resolveModelPrice：精确 provider+model 优先，* 兜底，未命中 null', () {
      final table = UsageLedger.parseModelPrices(jsonEncode([
        {'provider': '*', 'model': 'm1', 'promptPricePer1K': 1, 'completionPricePer1K': 2},
        {'provider': 'p1', 'model': 'm1', 'promptPricePer1K': 5, 'completionPricePer1K': 6},
        {'provider': 'p2', 'model': 'm2', 'promptPricePer1K': 7, 'completionPricePer1K': 8},
      ]));
      final exact = UsageLedger.resolveModelPrice(table, 'p1', 'm1');
      expect(exact, isNotNull);
      expect(exact!.$1, 5);
      expect(exact.$2, 6);
      // 无精确命中回落 * 兜底档。
      final wildcard = UsageLedger.resolveModelPrice(table, 'other', 'm1');
      expect(wildcard, isNotNull);
      expect(wildcard!.$1, 1);
      expect(wildcard.$2, 2);
      expect(UsageLedger.resolveModelPrice(table, 'p2', 'm2'), isNotNull);
      expect(UsageLedger.resolveModelPrice(table, 'p2', 'm9'), isNull);
      expect(UsageLedger.resolveModelPrice(table, 'p2', ''), isNull);
    });

    test('recordAndSave：定价表命中按分档单价计费，未命中回落全局单价', () async {
      final at = DateTime(2026, 1, 1);
      SharedPreferences.setMockInitialValues({
        'usagePricePer1K': 1.0,
        'usageModelPrices': jsonEncode([
          {
            'provider': 'p1',
            'model': 'm1',
            'promptPricePer1K': 2.0,
            'completionPricePer1K': 10.0,
          },
        ]),
      });
      // p1/m1 命中表价：2000/1000*2 + 1000/1000*10 = 14。
      await UsageLedger.recordAndSave(
        promptTokens: 2000,
        completionTokens: 1000,
        pricePer1K: 1.0,
        provider: 'p1',
        model: 'm1',
        at: at,
      );
      // p2/m2 未命中回落全局：(1000+1000)/1000*1 = 2。
      await UsageLedger.recordAndSave(
        promptTokens: 1000,
        completionTokens: 1000,
        pricePer1K: 1.0,
        provider: 'p2',
        model: 'm2',
        at: at,
      );
      final ledger = await UsageLedger.load();
      final day = ledger.day(UsageLedger.dayKey(at));
      expect(day, isNotNull);
      expect(day!.cost, closeTo(16.0, 1e-9));
      expect(day.models['p1/m1']!.cost, closeTo(14.0, 1e-9));
      expect(day.models['p2/m2']!.cost, closeTo(2.0, 1e-9));
    });
  });

  group('H5 会话费用上限判定', () {
    test('sessionCostExceededForTest：<=0/非有限值不限，>=阈值即超', () {
      expect(UsageLedger.sessionCostExceededForTest(0.4, 0.5), isFalse);
      expect(UsageLedger.sessionCostExceededForTest(0.5, 0.5), isTrue);
      expect(UsageLedger.sessionCostExceededForTest(1.0, 0.5), isTrue);
      expect(UsageLedger.sessionCostExceededForTest(0.5, 0), isFalse);
      expect(UsageLedger.sessionCostExceededForTest(0.5, -1), isFalse);
      expect(UsageLedger.sessionCostExceededForTest(double.nan, 0.5), isFalse);
      expect(UsageLedger.sessionCostExceededForTest(0.5, double.nan), isFalse);
      expect(
        UsageLedger.sessionCostExceededForTest(double.infinity, 0.5),
        isFalse,
        reason: '毒化账本非有限值按不限，不永久熔断',
      );
    });

    test('loadSessionCostLimit：double/字符串双读，非法/缺失为 0', () async {
      SharedPreferences.setMockInitialValues({'agentSessionCostLimit': 5.0});
      expect(await UsageLedger.loadSessionCostLimit(), 5.0);
      SharedPreferences.setMockInitialValues({'agentSessionCostLimit': '3.5'});
      expect(await UsageLedger.loadSessionCostLimit(), 3.5);
      SharedPreferences.setMockInitialValues({'agentSessionCostLimit': 'abc'});
      expect(await UsageLedger.loadSessionCostLimit(), 0.0);
      SharedPreferences.setMockInitialValues({});
      expect(await UsageLedger.loadSessionCostLimit(), 0.0);
    });
  });

  group('H5 配额错误归类（终态）', () {
    test('isQuotaError：类型与文案命中，通用异常不命中', () {
      final session = AgentQuotaExceededException(
        kind: 'session',
        limit: 1,
        cost: 2,
      );
      expect(session.toString(), contains('会话费用已达上限'));
      expect(AgentQuotaExceededException.isQuotaError(session), isTrue);
      final day = AgentQuotaExceededException(kind: 'day', limit: 1, cost: 2);
      expect(day.toString(), contains('今日费用已达上限'));
      expect(AgentQuotaExceededException.isQuotaError(day), isTrue);
      // 服务端配额错误体文案同样归类为配额错误。
      expect(
        AgentQuotaExceededException.isQuotaError('HTTP 429: insufficient_quota'),
        isTrue,
      );
      expect(
        AgentQuotaExceededException.isQuotaError('RESOURCE_EXHAUSTED: quota'),
        isTrue,
      );
      expect(AgentQuotaExceededException.isQuotaError(Exception('boom')), isFalse);
    });

    test('配额错误为终态：不进瞬态重试集合', () {
      final quota = AgentQuotaExceededException(
        kind: 'session',
        limit: 1,
        cost: 2,
      );
      expect(AgentRunner.isTransientTurnErrorStatic(quota), isFalse);
      expect(AgentRunner.isTransientStreamErrorStatic(quota), isFalse);
    });
  });

  group('H5 主链会话上限拦截', () {
    test('上限触发后新请求被拒：不再发模型请求，落终态 stopReason', () async {
      final dir = await Directory.systemTemp.createTemp('h5-quota-');
      SharedPreferences.setMockInitialValues({
        'agentSessionCostLimit': 0.5,
        'usageModelPrices': _testModelPrices(),
      });
      // 脚本第 2 项：上限生效时永不消费；若误放行即请求数与断言不符。
      final client = _ScriptedClient([
        [
          AgentStreamEvent(content: '第一问完成', promptTokens: 1000, done: true),
        ],
        [AgentStreamEvent(content: '不应到达', done: true)],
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

      // 第 1 轮正常完成（费用 0.5 恰达上限，本轮不拒绝、状态 finished）。
      await runner.run(
        sessionId: sid,
        userText: '第一问',
        provider: _provider(),
        model: AiModelOption(id: 'test-model'),
        rootPath: dir.path,
      );
      expect(client.requests.length, 1);
      expect(runner.sessionCostForTest(sid), closeTo(0.5, 1e-9));
      final msgsAfterTurn1 = chats.sessionById(sid)!.messages;
      expect(msgsAfterTurn1.last.stopReason, '完成');

      // 第 2 轮：轮首拦截——不发任何模型请求，落终态拒绝消息。
      await runner.run(
        sessionId: sid,
        userText: '第二问',
        provider: _provider(),
        model: AiModelOption(id: 'test-model'),
        rootPath: dir.path,
      );
      expect(client.requests.length, 1, reason: '越线后不得再发模型请求');
      final msgs = chats.sessionById(sid)!.messages;
      expect(msgs.last.role, 'assistant');
      expect(msgs.last.text, contains('会话费用已达上限'));
      expect(msgs.last.text, contains('终态'));
      expect(msgs.last.stopReason, '会话费用超限');
      // 终态而非中断：拒绝消息不判为中断轮。
      expect(msgs.last.isInterrupted, isFalse);
    });

    test('排队续轮越线：轮间复检拒绝且队列原样保留', () async {
      final dir = await Directory.systemTemp.createTemp('h5-queue-');
      SharedPreferences.setMockInitialValues({
        'agentSessionCostLimit': 0.5,
        'usageModelPrices': _testModelPrices(),
      });
      final client = _ScriptedClient([
        [
          AgentStreamEvent(content: '第一问完成', promptTokens: 1000, done: true),
        ],
        [AgentStreamEvent(content: '不应到达', done: true)],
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
      // 运行前排入追问：第 1 轮完成后轮间复检命中上限，追问不得被消费。
      runner.queueMessage('排队追问', sessionId: sid);
      expect(runner.pendingQueueOf(sid), ['排队追问']);

      await runner.run(
        sessionId: sid,
        userText: '第一问',
        provider: _provider(),
        model: AiModelOption(id: 'test-model'),
        rootPath: dir.path,
      );
      expect(client.requests.length, 1, reason: '轮间复检拒绝后续轮');
      expect(runner.pendingQueueOf(sid), ['排队追问'], reason: '队列原样保留');
      final msgs = chats.sessionById(sid)!.messages;
      expect(msgs.last.stopReason, '会话费用超限');
      expect(msgs.last.text, contains('会话费用已达上限'));
    });

    test('未配置上限（默认关）：同量级费用正常续轮不拒绝', () async {
      final dir = await Directory.systemTemp.createTemp('h5-off-');
      SharedPreferences.setMockInitialValues({
        'usageModelPrices': _testModelPrices(),
      });
      final client = _ScriptedClient([
        [
          AgentStreamEvent(content: '第一问完成', promptTokens: 1000, done: true),
        ],
        [
          AgentStreamEvent(content: '第二问完成', promptTokens: 1000, done: true),
        ],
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
        userText: '第一问',
        provider: _provider(),
        model: AiModelOption(id: 'test-model'),
        rootPath: dir.path,
      );
      await runner.run(
        sessionId: sid,
        userText: '第二问',
        provider: _provider(),
        model: AiModelOption(id: 'test-model'),
        rootPath: dir.path,
      );
      // 无上限：两轮都真实执行，累计费用只记账不拦截。
      expect(client.requests.length, 2);
      expect(runner.sessionCostForTest(sid), closeTo(1.0, 1e-9));
      final msgs = chats.sessionById(sid)!.messages;
      expect(msgs.last.stopReason, '完成');
      expect(msgs.last.text, '第二问完成');
    });
  });

  group('B10 会话成本 UI 数据源', () {
    test('跑一轮后 sessionCostOf 读到累计成本且与 H5 桶同源', () async {
      final dir = await Directory.systemTemp.createTemp('b10-cost-');
      SharedPreferences.setMockInitialValues({
        'usageModelPrices': _testModelPrices(),
      });
      final client = _ScriptedClient([
        [
          AgentStreamEvent(content: '第一问完成', promptTokens: 1000, done: true),
        ],
        [
          AgentStreamEvent(content: '第二问完成', promptTokens: 1000, done: true),
        ],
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
      Future<double> readCost() => runner.sessionCostOf(
            sid,
            provider: _provider(),
            model: AiModelOption(id: 'test-model'),
          );

      // 未跑轮：历史无 token 记录 → 成本 0（UI 隐藏角标）。
      expect(await readCost(), 0.0);

      // 轮 1：promptTokens 1000 × 0.5/1K = 0.5。
      await runner.run(
        sessionId: sid,
        userText: '第一问',
        provider: _provider(),
        model: AiModelOption(id: 'test-model'),
        rootPath: dir.path,
      );
      final cost1 = await readCost();
      expect(cost1, closeTo(0.5, 1e-9));
      // 同源：sessionCostOf 与 H5 上限读同一桶（_sessionCostBySession）。
      expect(cost1, runner.sessionCostForTest(sid));

      // 轮 2：增量累计 1.0。
      await runner.run(
        sessionId: sid,
        userText: '第二问',
        provider: _provider(),
        model: AiModelOption(id: 'test-model'),
        rootPath: dir.path,
      );
      final cost2 = await readCost();
      expect(cost2, closeTo(1.0, 1e-9));
      expect(cost2, runner.sessionCostForTest(sid));
    });

    test('成本角标缓存键含桶当前值（源码口径，避免冻结在首次快照）', () async {
      // 桶按轮累加，而 (sessionId, provider, model) 在同一会话内不变：
      // 若缓存键只含这三项，FutureBuilder 会永远显示首次快照。
      final src = await File(
        'lib/ui/ide_shell_chat_build.dart',
      ).readAsString();
      final start = src.indexOf('String _keyOf() =>');
      expect(start, greaterThan(0));
      // 表达式含 `${...}` 插值，不能按第一个 '}' 截断：取到下一个成员声明。
      final end = src.indexOf('Widget build(BuildContext context)', start);
      expect(end, greaterThan(start));
      final seg = src.substring(start, end);
      expect(seg.contains('sessionCostValueOf('), isTrue);
      expect(seg.contains('sessionId'), isTrue);
      expect(seg.contains('provider'), isTrue);
      expect(seg.contains('model'), isTrue);
    });
  });
}
