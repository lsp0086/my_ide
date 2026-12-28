// B7 上下文可视化回归：压缩阈值默认 75%（可配 50-95）、/context 硬路由
// 不调模型且落四桶分解消息（各档之和=总数，构造恒等）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/context_compactor.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'support/safe_delete.dart';

AiProviderConfig _provider() => AiProviderConfig(
      id: 'test-provider',
      name: 'Test',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

AiModelOption _model() => AiModelOption(id: 'test-model');

/// 单步脚本假客户端：记录请求并回放一条回复。
class _OneShotClient extends AgentClient {
  _OneShotClient(this.reply);

  final String reply;
  int calls = 0;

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
    calls++;
    yield AgentStreamEvent(content: reply);
    yield AgentStreamEvent(done: true, terminated: true);
  }
}

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  test('压缩触发阈值默认 75%（Claude Code autoCompactThreshold 口径）', () {
    expect(defaultCompactTriggerRatio, 0.75);
  });

  test('/context 硬路由：不调模型，落 assistant 四桶分解消息', () async {
    final dir = Directory.systemTemp.createTempSync('b7-context');
    final chats = ChatStore();
    final cps = CheckpointStore();
    final client = _OneShotClient('普通回复');
    final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
    try {
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;
      // 先跑一轮普通消息产生真实请求分桶记录。
      await runner.run(
        sessionId: sid,
        userText: '随便聊聊' * 20,
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
        maxSteps: 2,
      );
      expect(client.calls, 1, reason: '前置普通轮应恰好一次模型调用');
      // /context：不调模型，落分解消息。
      await runner.run(
        sessionId: sid,
        userText: '/context',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
        maxSteps: 2,
      );
      expect(client.calls, 1, reason: '/context 不得再调模型（硬路由）');
      final session = chats.sessionById(sid)!;
      final last = session.messages.last;
      expect(last.role, 'assistant');
      expect(last.text, contains('【上下文用量分解】'));
      expect(last.text, contains('系统提示+规则'));
      expect(last.text, contains('工具 schema'));
      expect(last.text, contains('历史消息'));
      expect(last.text, contains('末条消息'));
      expect(last.text, contains('合计约'));
      // 上一轮真实请求记录存在：分解应基于真实分桶（含工具 schema>0）。
      final b = runner.lastContextBreakdownForTest(sid);
      expect(b, isNotNull);
      expect(b!.tools, greaterThan(0));
      final total = b.system + b.tools + b.history + b.latest;
      expect(total, greaterThan(0));
      // 各档之和=总数（构造恒等，防四桶口径漂移）。
      expect(
        last.text,
        contains('$total tok'),
        reason: '消息中的合计应等于四桶之和',
      );
    } finally {
      runner.dispose();
      cps.dispose();
      chats.dispose();
      safeDeleteDirSync(dir);
    }
  });
}
