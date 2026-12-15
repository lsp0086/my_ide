// B3 StreamBudget 配额异常分类回归：
// 1) 四处超限抛 StreamBudgetExceededException（StateError 子类，既有
//    捕获口径不变）且文案可读（无 "Bad state:" 前缀）；
// 2) 两个错误分类函数分流：本地配额熔断不进流重试、不落"疑似实现缺陷"；
// 3) 端到端：工具参数超限时用户气泡可读且不写"疑似实现缺陷"error 日志。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/stream_budget.dart';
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

AiModelOption _model() => AiModelOption(id: 'test-model');

/// 极窄工具参数预算的真实客户端：SSE 里的 tool_call arguments 一超限即抛
/// StreamBudgetExceededException（走生产解析链，不是脚本假事件）。
class _TinyToolArgsBudgetClient extends AgentClient {
  _TinyToolArgsBudgetClient({required super.httpClient, super.maxRetries});

  @override
  StreamBudget createStreamBudget() =>
      StreamBudget(maxToolArgsBytes: 16, idleTimeout: const Duration(seconds: 5));
}

void main() {
  setUpAll(() async {
    // run() 轮首 SkillManager.ensureLoaded 会读 SettingsStore，未初始化即崩。
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  test('四处配额超限均抛 StreamBudgetExceededException 且文案可读', () {
    final b1 = StreamBudget(maxTotalBytes: 10);
    b1.addBytes(6);
    expect(
      () => b1.addBytes(5),
      throwsA(isA<StreamBudgetExceededException>()),
    );
    final b2 = StreamBudget(maxBufferBytes: 8);
    expect(() => b2.checkBuffer(9), throwsA(isA<StreamBudgetExceededException>()));
    final b3 = StreamBudget(maxLineBytes: 4);
    expect(() => b3.checkLine(5), throwsA(isA<StreamBudgetExceededException>()));
    final b4 = StreamBudget(maxToolArgsBytes: 5);
    expect(() => b4.checkToolArgs(6), throwsA(isA<StreamBudgetExceededException>()));
    // 既有 StateError 捕获口径不变（stream_budget_test 断言依赖）。
    expect(
      () => StreamBudget(maxToolArgsBytes: 5).checkToolArgs(6),
      throwsStateError,
    );
    // 文案直出：用户气泡/日志可读，不带 "Bad state:" 前缀。
    final e = StreamBudgetExceededException('工具参数超过 16 字节');
    expect('$e', '工具参数超过 16 字节');
    expect('$e', isNot(contains('Bad state')));
    expect(e, isA<Exception>());
  });

  test('本地配额熔断分流：不进流重试、不落疑似实现缺陷', () {
    final budget = StreamBudgetExceededException('响应累计超过 1 字节');
    // 流侧：原链重发只会再烧一遍预算，不重试。
    expect(AgentRunner.isTransientStreamErrorStatic(budget), isFalse);
    // 整轮侧：预期终态而非编程缺陷——不得落"疑似实现缺陷"error 日志。
    expect(AgentRunner.isTransientTurnErrorStatic(budget), isTrue);
    // 对照：真正的编程错误仍非瞬态（留痕分支不变）。
    expect(AgentRunner.isTransientTurnErrorStatic(TypeError()), isFalse);
    expect(
      AgentRunner.isTransientTurnErrorStatic(StateError('Bad state: no element')),
      isFalse,
    );
    // 对照：裸 StateError（旧形态）仍走留痕——修复只认专用类型。
    expect(
      AgentRunner.isTransientTurnErrorStatic(StateError('响应累计超过 1 字节')),
      isFalse,
    );
  });

  test('端到端：工具参数超限不写疑似实现缺陷日志、气泡文案可读', () async {
    AppLogger.instance.clearForTest();
    addTearDown(() async {
      await AppLogger.instance.flush();
      AppLogger.instance.clearForTest();
    });
    // 一个 arguments 明显超过 16 字节的 tool_call：生产解析链 checkToolArgs 抛错。
    final longArgs = jsonEncode({
      'path': 'a.txt',
      'padding': 'x' * 200,
    });
    // arguments 是 JSON 字符串：二次编码后嵌入 SSE（内层引号已转义）。
    final body = 'data: {"choices":[{"delta":{"tool_calls":['
        '{"index":0,"id":"c1","function":{"name":"read_file",'
        '"arguments":${jsonEncode(longArgs)}}}]}}]}\n\n'
        'data: [DONE]\n\n';
    final client = _TinyToolArgsBudgetClient(
      httpClient: MockClient.streaming(
        (request, bodyStream) async =>
            http.StreamedResponse(Stream.value(utf8.encode(body)), 200),
      ),
      maxRetries: 0,
    );
    addTearDown(client.dispose);
    final dir = await Directory.systemTemp.createTemp('b3-budget-');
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
      userText: '读文件',
      provider: _provider(),
      model: _model(),
      rootPath: dir.path,
    );
    final last = chats.sessionById(sid)!.messages.last;
    expect(last.role, 'assistant');
    expect(last.text, contains('工具参数超过 16 字节'),
        reason: 'B3：配额异常文案必须可读地进用户气泡');
    expect(last.text, isNot(contains('Bad state')));
    // 关键回归：不得落"疑似实现缺陷"error 日志（本地配额熔断是预期终态）。
    final defectLogs = AppLogger.instance.recent
        .where((e) => e.message.contains('疑似实现缺陷'))
        .toList();
    expect(
      defectLogs,
      isEmpty,
      reason: 'B3：StreamBudget 配额超限不得被判为实现缺陷',
    );
  });
}