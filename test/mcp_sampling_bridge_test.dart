import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/mcp/mcp_sampling.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// F6 集成测试：sampling/createMessage → 现有模型通道有界补全桥
/// （McpSamplingBridge）。口径：maxTokens 请求上限钳 16~1024、systemPrompt
/// 前置、role 收敛 user/assistant、结果回填 role/content{type:text}/model、
/// 通道失败/空消息返回 null（协议侧按结构化拒绝收敛，不挂死 server）。

AiProviderConfig _provider() => AiProviderConfig(
      id: 'p1',
      name: 'P1',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

AiModelOption _model() => AiModelOption(id: 'm-1');

http.StreamedResponse _sse(String text) => http.StreamedResponse(
      Stream<List<int>>.value(utf8.encode(
          'data: {"choices":[{"delta":{"content":"$text"}}]}\n\ndata: [DONE]\n\n')),
      200,
    );

void main() {
  test('forward：systemPrompt 前置、role 收敛、maxTokens 封顶 1024、结果回填', () async {
    String? capturedBody;
    final client = AgentClient(
      httpClient: MockClient.streaming((req, bodyStream) async {
        capturedBody = (req as http.Request).body;
        return _sse('采样回答');
      }),
    );
    addTearDown(client.dispose);
    final bridge = McpSamplingBridge(client: client);
    final result = await bridge.forward(
      {
        'systemPrompt': '你是 MCP 采样助手',
        'messages': [
          {
            'role': 'user',
            'content': {'type': 'text', 'text': '你好'},
          },
          // 非法 role 收敛为 user；纯串 content 直取。
          {'role': 'weird-role', 'content': '纯串内容'},
        ],
        // server 请求超上限：钳到 maxTokensCap。
        'maxTokens': 999999,
      },
      provider: _provider(),
      model: _model(),
    );
    expect(result, isNotNull);
    // 结果形态：role/content{type:text}/model 回填。
    expect(result!['role'], 'assistant');
    expect((result['content'] as Map)['type'], 'text');
    expect((result['content'] as Map)['text'], '采样回答');
    expect(result['model'], 'm-1');
    // 请求体：system 前置、role 收敛、max_tokens 封顶、不挂工具。
    final body = jsonDecode(capturedBody!) as Map;
    final msgs = body['messages'] as List;
    expect((msgs.first as Map)['role'], 'system');
    expect((msgs.first as Map)['content'], '你是 MCP 采样助手');
    expect((msgs[1] as Map)['role'], 'user');
    expect((msgs[1] as Map)['content'], '你好');
    expect((msgs[2] as Map)['role'], 'user');
    expect(body['max_tokens'], McpSamplingBridge.maxTokensCap);
    expect(body.containsKey('tools'), isFalse);
  });

  test('forward：maxTokens 低于 16 钳到 16（服务端下限口径）', () async {
    String? capturedBody;
    final client = AgentClient(
      httpClient: MockClient.streaming((req, bodyStream) async {
        capturedBody = (req as http.Request).body;
        return _sse('x');
      }),
    );
    addTearDown(client.dispose);
    await McpSamplingBridge(client: client).forward(
      {
        'messages': [
          {'role': 'user', 'content': 'hi'},
        ],
        'maxTokens': 1,
      },
      provider: _provider(),
      model: _model(),
    );
    expect((jsonDecode(capturedBody!) as Map)['max_tokens'], 16);
  });

  test('forward：maxTokens 缺省 512', () async {
    String? capturedBody;
    final client = AgentClient(
      httpClient: MockClient.streaming((req, bodyStream) async {
        capturedBody = (req as http.Request).body;
        return _sse('x');
      }),
    );
    addTearDown(client.dispose);
    await McpSamplingBridge(client: client).forward(
      {
        'messages': [
          {'role': 'user', 'content': 'hi'},
        ],
      },
      provider: _provider(),
      model: _model(),
    );
    expect((jsonDecode(capturedBody!) as Map)['max_tokens'], 512);
  });

  test('forward：消息为空返回 null，不发起模型请求', () async {
    var called = false;
    final client = AgentClient(
      httpClient: MockClient.streaming((req, bodyStream) async {
        called = true;
        return _sse('x');
      }),
    );
    addTearDown(client.dispose);
    final result = await McpSamplingBridge(client: client).forward(
      {'messages': <dynamic>[]},
      provider: _provider(),
      model: _model(),
    );
    expect(result, isNull);
    expect(called, isFalse);
  });

  test('forward：模型通道异常返回 null（不向 server 抛裸错）', () async {
    final client = AgentClient(
      httpClient: MockClient.streaming((req, bodyStream) async {
        throw StateError('连接失败');
      }),
    );
    addTearDown(client.dispose);
    final result = await McpSamplingBridge(client: client).forward(
      {
        'messages': [
          {'role': 'user', 'content': 'hi'},
        ],
      },
      provider: _provider(),
      model: _model(),
    );
    expect(result, isNull);
  });

  test('resolveActiveModel：未配置供应商/模型返回 null；已配置返回配对', () async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    expect(
      McpSamplingBridge().resolveActiveModel(SettingsStore.instance),
      isNull,
      reason: '无 activeProviderId 不转发',
    );

    SharedPreferences.setMockInitialValues({
      'aiProviders': jsonEncode([
        {
          'id': 'p1',
          'name': 'P1',
          'baseUrl': 'http://127.0.0.1:1/v1/chat/completions',
          'fullUrl': true,
          'token': 't',
          'models': [
            {'id': 'm-1', 'enabled': true},
          ],
        },
      ]),
      'activeProviderId': 'p1',
      'activeModelId': 'm-1',
    });
    await SettingsStore.init();
    final resolved =
        McpSamplingBridge().resolveActiveModel(SettingsStore.instance);
    expect(resolved, isNotNull);
    expect(resolved!.provider.id, 'p1');
    expect(resolved.model.id, 'm-1');

    // 供应商已选但模型未选：返回 null。
    SharedPreferences.setMockInitialValues({
      'aiProviders': jsonEncode([
        {
          'id': 'p1',
          'name': 'P1',
          'baseUrl': 'http://127.0.0.1:1/v1/chat/completions',
          'fullUrl': true,
          'models': [
            {'id': 'm-1', 'enabled': true},
          ],
        },
      ]),
      'activeProviderId': 'p1',
    });
    await SettingsStore.init();
    expect(
      McpSamplingBridge().resolveActiveModel(SettingsStore.instance),
      isNull,
    );
  });
}
