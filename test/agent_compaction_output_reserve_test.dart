// E2 上下文压缩输出预留 + 压缩事件落账（Roo Code 默认预留 30% 窗口口径，
// 20% 输出 + 10% 缓冲）：
// - 预留比例计算正确（窗口 × 0.3），预留比例可覆盖，窗口非正不预留；
// - 预留后仍够一次响应的最低预算（窗口 - 预留 ≥ compactionMinResponseTokens）；
// - 压缩后上下文 + 预留 ≤ 窗口 的预算判定；
// - 手动压缩入口（compactNow）完成后压缩事件（触发前后 token 数、压缩
//   条数、输出预留）落账到既有 compact 日志通道；
// - 预留不足时成功文案附告警且日志有 warn 记录（不阻断压缩）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/diagnostics/app_logger.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

AiProviderConfig _provider() => AiProviderConfig(
      id: 'test-provider',
      name: 'Test',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

AiModelOption _model() =>
    AiModelOption(id: 'test-model', contextLength: 100000);

/// 假客户端：tools==null 的摘要调用回固定短摘要，主请求回普通回复。
class _FakeClient extends AgentClient {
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
    yield AgentStreamEvent(
      content: tools == null ? '【摘要】用户目标：继续改动文件。' : '收到',
    );
    yield AgentStreamEvent(done: true, terminated: true);
  }
}

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  group('E2 输出预留比例计算', () {
    test('默认 30%（20% 输出 + 10% 缓冲）：token 数与最低响应预算', () {
      expect(compactionOutputReserveRatio, 0.2);
      expect(compactionBufferReserveRatio, 0.1);
      expect(compactionOutputReserveTokens(100000), 30000);
      expect(compactionOutputReserveTokens(128000), 38400);
      // 窗口非正不预留（调用方按无窗口语义跳过校验）。
      expect(compactionOutputReserveTokens(0), 0);
      expect(compactionOutputReserveTokens(-5), 0);
      // 预留后仍够一次响应的最低预算：默认窗口下窗口 - 预留 远大于下限。
      expect(
        compactionReserveLeavesResponseBudgetForTest(100000),
        isTrue,
        reason: '100000 窗口预留 30000 后仍余 70000，够一次响应',
      );
      // 极端小窗口：预留后余量低于一次响应下限，判定不满足（提示续压/换模型）。
      expect(
        compactionReserveLeavesResponseBudgetForTest(1200),
        isFalse,
        reason: '1200 窗口预留 360 后余 840 < 下限 1000，不满足最低预算',
      );
      // 选取刚好满足"窗口 - 预留 ≥ 下限"的窗口（≥ 判定为够）。
      final fitLimit = (compactionMinResponseTokens / (1 - 0.3)).ceil() + 1;
      expect(
        compactionReserveLeavesResponseBudgetForTest(fitLimit),
        isTrue,
        reason: '窗口 - 预留 ≥ 下限即算够（≥ 判定）',
      );
    });

    test('预留比例可覆盖：改写输出比例后 token 数随之变化', () {
      final originOut = compactionOutputReserveRatio;
      final originBuf = compactionBufferReserveRatio;
      addTearDown(() {
        compactionOutputReserveRatio = originOut;
        compactionBufferReserveRatio = originBuf;
      });
      compactionOutputReserveRatio = 0.1;
      compactionBufferReserveRatio = 0.05;
      expect(compactionOutputReserveTokens(100000), 15000);
    });

    test('预算判定：压缩后上下文 + 预留 ≤ 窗口', () {
      expect(
        compactionPostBudgetFitsForTest(tokensAfter: 69000, contextLimit: 100000),
        isTrue,
        reason: '69000 + 30000 预留 = 99000 ≤ 100000',
      );
      expect(
        compactionPostBudgetFitsForTest(tokensAfter: 71000, contextLimit: 100000),
        isFalse,
        reason: '71000 + 30000 预留 = 101000 > 100000',
      );
      // 无窗口语义：不阻断（false 交由调用方跳过校验）。
      expect(
        compactionPostBudgetFitsForTest(tokensAfter: 10, contextLimit: 0),
        isFalse,
      );
    });
  });

  group('E2 压缩事件落账（compact 日志通道）', () {
    test('compactNow 完成后落账 token 前后数、压缩条数与输出预留', () async {
      AppLogger.instance.clearForTest();
      final dir = await Directory.systemTemp.createTemp('e2-log-');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      final client = _FakeClient();
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      addTearDown(() {
        runner.dispose();
        cps.dispose();
        chats.dispose();
        AppLogger.instance.clearForTest();
      });
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;
      for (var i = 1; i <= 12; i++) {
        await chats.addMessageTo(
          sessionId: sid,
          msg: ChatMessage(id: 'm$i', role: 'user', text: '第$i条历史'),
        );
      }
      final result = await runner.compactNow(
        sessionId: sid,
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      expect(result, contains('压缩完成'));
      // 事件落账：tag=compact，含前后 token、压缩条数与预留 token 数。
      final events = AppLogger.instance.recent
          .where((e) => e.tag == 'compact')
          .toList();
      expect(
        events.any(
          (e) =>
              e.message.contains('上下文压缩完成（手动入口）') &&
              e.message.contains('token ') &&
              e.message.contains('→') &&
              e.message.contains('压缩 4 条') &&
              e.message.contains('输出预留 30000'),
        ),
        isTrue,
        reason: '压缩事件必须落账（触发前后 token 数、压缩条数、输出预留）',
      );
    });

    test('预留不足时成功文案附告警且日志有 warn 记录（不阻断压缩）', () async {
      AppLogger.instance.clearForTest();
      final dir = await Directory.systemTemp.createTemp('e2-warn-');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      // 极小窗口（8000）：12 条历史压缩后保留 8 条，压缩后 token 仍可能
      // 吃掉大半窗口 → 预留不足分支。
      final client = _FakeClient();
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      addTearDown(() {
        runner.dispose();
        cps.dispose();
        chats.dispose();
        AppLogger.instance.clearForTest();
      });
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;
      // 长历史 ×2 长度：压缩后仍 > 2240（3200 窗口的预留外余量），
      // 加上 960 预留必超窗口 → 触发预留告警（压缩不阻断）。
      for (var i = 1; i <= 12; i++) {
        await chats.addMessageTo(
          sessionId: sid,
          msg: ChatMessage(id: 'm$i', role: 'user', text: '第$i条历史 ' * 220),
        );
      }
      final result = await runner.compactNow(
        sessionId: sid,
        provider: _provider(),
        // 3200 窗口：预留 960（30%）；压缩后上下文超过 2240 即触发告警。
        model: AiModelOption(id: 'tiny-model', contextLength: 3200),
        rootPath: dir.path,
      );
      expect(result, contains('压缩完成'), reason: '预留不足不得阻断压缩');
      expect(
        result,
        contains('输出预留'),
        reason: '预留不足时成功文案附告警',
      );
      final warns = AppLogger.instance.recent
          .where((e) => e.tag == 'compact' && e.level == 'W')
          .toList();
      expect(
        warns.any((e) => e.message.contains('压缩后仍超输出预留')),
        isTrue,
        reason: '预留不足必须落 warn 账',
      );
    });
  });
}