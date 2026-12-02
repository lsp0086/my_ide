// A26：LLM 风险评分内部超时——审批门外层 scorer(...).timeout 只放弃等待
// 不取消底层流（Future.timeout 不传播取消），慢评分会后台把 SSE 流跑满
// StreamBudget 总 deadline（5 分钟）持续消耗 token。修复口径：内部对
// finished.future 加超时，finally 取消订阅断开底层连接（与 F2
// _classifyToolOutputViaLlm 同款），超时按失败返回 null 走 fail-closed。
//
// 校验标准：
// a) 挂起评分流（永不产出事件）在内部超时后立即返回 null（不等外层 10s
//    与 5min deadline）；
// b) 订阅在超时后被取消（底层流不得继续消费）；
// c) fail-closed 语义不变：审批门拿到 null 转人工（ApprovalGate 层既有
//    超时测试继续兜底）。
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

AiProviderConfig _provider() => AiProviderConfig(
      id: 'test-provider',
      name: 'Test',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

AiModelOption _model() => AiModelOption(id: 'test-model', contextLength: 16000);

PendingApproval _approval() => PendingApproval(
      kind: 'command',
      title: '执行命令',
      detail: '命令摘要：npm test',
    );

void main() {
  late Directory dir;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('risk_a26_');
  });

  tearDown(() async {
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  test('A26-1：挂起评分流在内部超时后返回 null，订阅被取消', () async {
    var subscribed = 0;
    var cancelled = false;
    final client = _HangingClient(
      onSubscribe: () => subscribed++,
      onCancel: () => cancelled = true,
    );
    final chats = ChatStore();
    final cps = CheckpointStore();
    final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
    runner.riskScoreTimeoutForTest = const Duration(milliseconds: 150);

    final started = DateTime.now();
    final result = await runner.scoreApprovalRiskForTest(
      _approval(),
      's-risk-a26',
      provider: _provider(),
      model: _model(),
    );
    final elapsed = DateTime.now().difference(started);

    expect(result, isNull,
        reason: 'A26：超时按失败处理返回 null（fail-closed 转人工）');
    expect(subscribed, 1, reason: '评分流已被订阅');
    expect(cancelled, isTrue, reason: 'A26：超时后 finally 取消订阅');
    expect(elapsed, lessThan(const Duration(seconds: 2)),
        reason: '内部超时即返回，不等外层 10s 与 5min deadline');

    runner.dispose();
    chats.dispose();
    cps.dispose();
  });
}

/// 挂起流桩：listen 到事件后永不产出，直到订阅被取消（流进入 canceled 态）。
class _HangingClient extends AgentClient {
  _HangingClient({required this.onSubscribe, required this.onCancel})
      : super();

  final void Function() onSubscribe;
  final void Function() onCancel;

  @override
  Stream<AgentStreamEvent> streamChat({
    required AiProviderConfig provider,
    required AiModelOption model,
    required List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>>? tools,
    bool toolChoiceAuto = true,
    String sessionId = '',
  }) async* {
    onSubscribe();
    try {
      // 慢滴流（模拟静默/极慢服务端）：每 5ms 漏一个空事件、永不 done，
      // 直到订阅被取消（周期产出保证 cancel() 能立即完成，不受挂起 await
      // 阻塞——验证取消传播本身）。
      while (true) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
        yield AgentStreamEvent(content: '.');
      }
    } finally {
      onCancel();
    }
  }
}