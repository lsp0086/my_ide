import "dart:io";
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/diagnostics/app_logger.dart';

AiProviderConfig _provider() => AiProviderConfig(
  id: 't',
  name: 'T',
  baseUrl: 'http://127.0.0.1',
  fullUrl: true,
);

AiModelOption _model() => AiModelOption(id: 'm', contextLength: 16000);

void main() {
  group('模型首包超时可配（对话老中断的根因）', () {
    test('预算工厂按 connectTimeoutSec 构造，不再固定 15s', () {
      final client = AgentClient(
        httpClient: MockClient.streaming((_, _) async {
          return http.StreamedResponse(const Stream<List<int>>.empty(), 200);
        }),
      );
      addTearDown(client.dispose);
      // 缺省 60s（旧版是 StreamBudget 的 15s，推理模型首字常在 15s 之后）。
      expect(client.connectTimeoutSec, 60);
      expect(
        client.createStreamBudget().connectTimeout,
        const Duration(seconds: 60),
      );
      client.connectTimeoutSec = 7;
      client.idleTimeoutSec = 33;
      final budget = client.createStreamBudget();
      expect(budget.connectTimeout, const Duration(seconds: 7));
      expect(budget.idleTimeout, const Duration(seconds: 33));
    });

    test('响应头迟到即按首包超时失败，并落一条可归因日志', () async {
      AppLogger.instance.clearForTest();
      final client = AgentClient(
        httpClient: MockClient.streaming((_, _) async {
          // 延迟 2s 才给响应头：模拟推理模型思考阶段服务端无任何字节。
          await Future<void>.delayed(const Duration(seconds: 2));
          return http.StreamedResponse(const Stream<List<int>>.empty(), 200);
        }),
        maxRetries: 0,
      );
      addTearDown(client.dispose);
      client.connectTimeoutSec = 1;

      await expectLater(
        client
            .streamChat(
              provider: _provider(),
              model: _model(),
              messages: const [
                {'role': 'user', 'content': 'hi'},
              ],
            )
            .drain<void>(),
        throwsA(isA<TimeoutException>()),
      );
      final logged = AppLogger.instance.recent
          .map((e) => e.message)
          .where((m) => m.contains('模型首包失败'))
          .toList();
      expect(logged, isNotEmpty, reason: '首包阶段失败必须留痕，否则「对话老是中断」事后无法判断原因');
      expect(logged.first, contains('首包超时=1s'));
    });

    test('设置接线：prefs 键 → Runner → Client，含设置页滑块', () {
      final settings = _read('lib/ai/agent_runner_settings.dart');
      expect(settings, contains("'agentModelConnectTimeoutSec'"));
      expect(
        settings,
        contains('_client.connectTimeoutSec = modelConnectTimeoutSec;'),
      );
      final runner = _read('lib/ai/agent_runner.dart');
      expect(runner, contains('int modelConnectTimeoutSec = 60;'));
      final card = _read('lib/ui/ide_shell_settings_agent_agent_card.dart');
      expect(card, contains("title: '模型首包超时'"));
      expect(card, contains("'agentModelConnectTimeoutSec'"));
      // 超时文案要能直接指引到设置项，而不是只报一句「请求失败」。
      final turn = _read('lib/ai/agent_runner_turn.dart');
      expect(turn, contains('模型响应超时（首包'));
      expect(turn, contains('本轮因网络/超时中止'));
    });
  });
}

String _read(String rel) => File(rel).readAsStringSync();
