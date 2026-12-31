import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/provider_config.dart';

AiModelOption _model() =>
    AiModelOption(id: 'test-model', contextLength: 16000);

AiProviderConfig _provider({AiApiStyle style = AiApiStyle.openaiCompatible}) =>
    AiProviderConfig(
      id: 'p',
      name: 'P',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
      apiStyle: style,
    );

/// 抓一次请求体；SSE 只回一个结束标记，正文内容与本组断言无关。
Future<Map<String, dynamic>> _captureBody(
  AgentClient client,
  AiProviderConfig provider,
) async {
  try {
    await client
        .streamChatWithTools(
          provider: provider,
          model: _model(),
          messages: const [
            {'role': 'user', 'content': 'hi'},
          ],
        )
        .drain<void>();
  } catch (_) {
    // 空 SSE 可能让解析层报错收尾，请求体已经抓到，忽略。
  }
  return jsonDecode(client.debugCapturedBodies.last) as Map<String, dynamic>;
}

void main() {
  group('输出上限口径', () {
    test('0 = 不设置：effectiveMaxTokens 返回 null', () {
      final client = AgentClient();
      addTearDown(client.dispose);
      expect(client.maxOutputTokens, 0);
      expect(client.effectiveMaxTokens(null), isNull);
    });

    test('设置项生效；显式入参优先', () {
      final client = AgentClient()..maxOutputTokens = 9000;
      addTearDown(client.dispose);
      expect(client.effectiveMaxTokens(null), 9000);
      expect(
        client.effectiveMaxTokens(100),
        100,
        reason: '有界补全（MCP sampling）的小上限不得被设置项顶大',
      );
    });
  });

  group('三协议按各自字段名下发输出上限', () {
    test('chat completions：设置后发 max_tokens，未设置不发', () async {
      late final AgentClient client;
      client = AgentClient(
        httpClient: MockClient.streaming((request, bodyStream) async {
          client.debugCaptureBody(await bodyStream.bytesToString());
          return http.StreamedResponse(
            Stream<List<int>>.value(utf8.encode('data: [DONE]\n\n')),
            200,
          );
        }),
      );
      addTearDown(client.dispose);

      final before = await _captureBody(client, _provider());
      expect(
        before.containsKey('max_tokens'),
        isFalse,
        reason: '未设置时保持旧行为：不发该字段，按服务端默认',
      );

      client.maxOutputTokens = 9000;
      final after = await _captureBody(client, _provider());
      expect(after['max_tokens'], 9000);
    });

    test('responses：下发 max_output_tokens', () async {
      late final AgentClient client;
      client = AgentClient(
        httpClient: MockClient.streaming((request, bodyStream) async {
          client.debugCaptureBody(await bodyStream.bytesToString());
          return http.StreamedResponse(
            Stream<List<int>>.value(utf8.encode('data: [DONE]\n\n')),
            200,
          );
        }),
      )..maxOutputTokens = 12000;
      addTearDown(client.dispose);

      final body = await _captureBody(
        client,
        _provider(style: AiApiStyle.openaiResponses),
      );
      expect(body['max_output_tokens'], 12000);
    });

    test('anthropic：设置项可抬到默认推算之上，显式入参仍只收小', () async {
      late final AgentClient client;
      client = AgentClient(
        httpClient: MockClient.streaming((request, bodyStream) async {
          client.debugCaptureBody(await bodyStream.bytesToString());
          return http.StreamedResponse(
            Stream<List<int>>.value(utf8.encode('data: [DONE]\n\n')),
            200,
          );
        }),
      )..maxOutputTokens = 20000;
      addTearDown(client.dispose);

      final provider = _provider(style: AiApiStyle.anthropic);
      final body = await _captureBody(client, provider);
      expect(
        body['max_tokens'],
        20000,
        reason: '用户显式声明单模型输出上限，不再被 contextLength*0.2 夹住',
      );

      // 有界补全：只收小不放大。
      try {
        await client
            .streamChatBounded(
              provider: provider,
              model: _model(),
              messages: const [
                {'role': 'user', 'content': 'hi'},
              ],
              maxTokens: 512,
            )
            .drain<void>();
      } catch (_) {}
      final bounded = jsonDecode(client.debugCapturedBodies.last)
          as Map<String, dynamic>;
      expect(bounded['max_tokens'], 512);
    });
  });
}
