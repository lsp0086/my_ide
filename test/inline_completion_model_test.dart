// E1：inline 补全独立小模型（Continue Autocomplete 独立模型口径）。
// 校验标准：
// 1) 未配置（无 SettingsStore 实例 / 字段为空）时请求走主模型——行为与
//    现状完全一致；
// 2) 配置 providerId+modelId 后请求用该 provider 的 baseUrl/apiStyle 与
//    该 model（模型名可手填，不在供应商模型列表也能发）；apiStyle 可选
//    覆盖生效，缺省跟随 provider；
// 3) 独立模型请求失败（流出错）降级回主模型重试一次，降级 warn 只记一次。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/inline_completion_service.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/diagnostics/app_logger.dart';
import 'package:my_ide/settings/secret_vault.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 记录型假客户端：记录每次 streamChat 的 provider/model 并返回可控流
///（与 ui_panel_regression_test 的 D8 桩同模式）。
class _FakeInlineClient extends AgentClient {
  final providers = <AiProviderConfig>[];
  final modelIds = <String>[];
  final streams = <_TrackedStream>[];

  @override
  Stream<AgentStreamEvent> streamChat({
    required AiProviderConfig provider,
    required AiModelOption model,
    required List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>>? tools,
    bool toolChoiceAuto = true,
    String sessionId = '',
  }) {
    providers.add(provider);
    modelIds.add(model.id);
    final s = _TrackedStream();
    streams.add(s);
    return s.controller.stream;
  }
}

class _TrackedStream {
  final controller = StreamController<AgentStreamEvent>();
  bool cancelled = false;

  _TrackedStream() {
    controller.onCancel = () async {
      cancelled = true;
    };
  }
}

AiProviderConfig _mainProvider() => AiProviderConfig(
      id: 'main',
      name: 'main',
      baseUrl: 'https://main.test',
      fullUrl: false,
    );

Map<String, dynamic> _providerJson(
  String id, {
  String apiStyle = 'openaiCompatible',
}) =>
    {
      'id': id,
      'name': id,
      'baseUrl': 'https://$id.test',
      'fullUrl': false,
      'token': 'tok-$id',
      'apiStyle': apiStyle,
      'models': [
        {'id': 'm-1', 'enabled': true},
      ],
    };

Future<SettingsStore> _initStore({
  List<Map<String, dynamic>> providers = const [],
  String? inlineProvider,
  String? inlineModel,
  String? inlineApiStyle,
}) async {
  SharedPreferences.setMockInitialValues({
    'activeProviderId': 'main',
    'activeModelId': 'main-model',
    'aiProviders': jsonEncode(providers),
    'inlineCompletionProviderId': ?inlineProvider,
    'inlineCompletionModelId': ?inlineModel,
    'inlineCompletionApiStyle': ?inlineApiStyle,
  });
  return SettingsStore.init();
}

void main() {
  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('inline_e1_');
    SecretVault.setTestSupportDir(dir.path);
    SecretVault.setTestKeychain(available: false);
  });

  tearDown(() {
    SecretVault.setTestSupportDir(null);
    SecretVault.setTestKeychain(available: null);
  });

  // —— 未配置回退主模型（现状路径） ——

  test('无 SettingsStore 实例时走主模型（现状路径）', () async {
    // 本文件首个测试：尚未 init 过，maybeInstance 应为 null。
    expect(SettingsStore.maybeInstance, isNull);
    final client = _FakeInlineClient();
    final service = InlineCompletionService(client: client);
    addTearDown(service.dispose);

    final req = service.request(
      before: 'int x = ',
      after: '',
      language: 'dart',
      provider: _mainProvider(),
      model: AiModelOption(id: 'main-model'),
    );
    await Future<void>.delayed(Duration.zero);
    expect(client.providers, hasLength(1));
    expect(client.providers.single.id, 'main');
    expect(client.modelIds.single, 'main-model');
    client.streams.single.controller
        .add(AgentStreamEvent(content: '1;', done: true));
    await client.streams.single.controller.close();
    expect(await req, '1;');
  });

  test('store 存在但未配置独立补全模型时仍走主模型', () async {
    await _initStore(providers: [_providerJson('main')]);
    final client = _FakeInlineClient();
    final service = InlineCompletionService(client: client);
    addTearDown(service.dispose);

    final req = service.request(
      before: 'a',
      after: '',
      language: 'dart',
      provider: _mainProvider(),
      model: AiModelOption(id: 'main-model'),
    );
    await Future<void>.delayed(Duration.zero);
    expect(client.providers.single.id, 'main');
    expect(client.modelIds.single, 'main-model');
    client.streams.single.controller
        .add(AgentStreamEvent(content: 'ok', done: true));
    await client.streams.single.controller.close();
    expect(await req, 'ok');
    expect(client.streams, hasLength(1));
  });

  // —— 配置后请求用独立 provider/model ——

  test('配置独立补全模型后请求用该 provider/model（手填模型名可发）', () async {
    await _initStore(
      providers: [
        _providerJson('main'),
        _providerJson('small', apiStyle: 'anthropic'),
      ],
      inlineProvider: 'small',
      inlineModel: 'hand-typed-model',
    );
    final client = _FakeInlineClient();
    final service = InlineCompletionService(client: client);
    addTearDown(service.dispose);

    final req = service.request(
      before: 'a',
      after: '',
      language: 'dart',
      provider: _mainProvider(),
      model: AiModelOption(id: 'main-model'),
    );
    await Future<void>.delayed(Duration.zero);
    expect(client.streams, hasLength(1));
    // 用独立 provider 的配置（baseUrl 跟随所选供应商），协议缺省跟随
    // provider 自身（anthropic）。
    expect(client.providers.single.id, 'small');
    expect(client.providers.single.baseUrl, 'https://small.test');
    expect(client.providers.single.isAnthropic, isTrue);
    // 模型名不在供应商模型列表：手填 id 直接发（Continue 口径）。
    expect(client.modelIds.single, 'hand-typed-model');
    client.streams.single.controller
        .add(AgentStreamEvent(content: 's', done: true));
    await client.streams.single.controller.close();
    expect(await req, 's');
  });

  test('模型在供应商列表内时用列表项，apiStyle 覆盖生效', () async {
    await _initStore(
      providers: [_providerJson('small')],
      inlineProvider: 'small',
      inlineModel: 'm-1',
      inlineApiStyle: 'openaiResponses',
    );
    final client = _FakeInlineClient();
    final service = InlineCompletionService(client: client);
    addTearDown(service.dispose);

    final req = service.request(
      before: 'a',
      after: '',
      language: 'dart',
      provider: _mainProvider(),
      model: AiModelOption(id: 'main-model'),
    );
    await Future<void>.delayed(Duration.zero);
    expect(client.providers.single.isResponses, isTrue);
    expect(client.modelIds.single, 'm-1');
    client.streams.single.controller
        .add(AgentStreamEvent(content: 's', done: true));
    await client.streams.single.controller.close();
    expect(await req, 's');
  });

  // —— 失败降级回主模型 ——

  test('独立补全模型请求失败降级回主模型，降级 warn 只记一次', () async {
    AppLogger.instance.clearForTest();
    await _initStore(
      providers: [_providerJson('main'), _providerJson('small')],
      inlineProvider: 'small',
      inlineModel: 'm-1',
    );
    final client = _FakeInlineClient();
    final service = InlineCompletionService(client: client);
    addTearDown(service.dispose);

    final req = service.request(
      before: 'a',
      after: '',
      language: 'dart',
      provider: _mainProvider(),
      model: AiModelOption(id: 'main-model'),
    );
    await Future<void>.delayed(Duration.zero);
    expect(client.providers.single.id, 'small');
    // 独立模型流出错 → 降级主模型重试一次。
    client.streams[0].controller.addError(StateError('boom'));
    await client.streams[0].controller.close();
    await Future<void>.delayed(Duration.zero);
    expect(client.streams, hasLength(2));
    expect(client.providers[1].id, 'main');
    expect(client.providers[1].baseUrl, 'https://main.test');
    expect(client.modelIds[1], 'main-model');
    client.streams[1].controller
        .add(AgentStreamEvent(content: 'fb', done: true));
    await client.streams[1].controller.close();
    expect(await req, 'fb');
    final warns = AppLogger.instance.recent
        .where((e) => e.level == 'W' && e.tag == 'inline')
        .toList();
    expect(warns, hasLength(1));
    expect(warns.single.message, contains('small/m-1'));
    expect(warns.single.message, contains('main/main-model'));
  });

  test('独立模型正常返回时不降级不重试', () async {
    AppLogger.instance.clearForTest();
    await _initStore(
      providers: [_providerJson('main'), _providerJson('small')],
      inlineProvider: 'small',
      inlineModel: 'm-1',
    );
    final client = _FakeInlineClient();
    final service = InlineCompletionService(client: client);
    addTearDown(service.dispose);

    final req = service.request(
      before: 'a',
      after: '',
      language: 'dart',
      provider: _mainProvider(),
      model: AiModelOption(id: 'main-model'),
    );
    await Future<void>.delayed(Duration.zero);
    client.streams.single.controller
        .add(AgentStreamEvent(content: 'fast', done: true));
    await client.streams.single.controller.close();
    expect(await req, 'fast');
    expect(client.streams, hasLength(1));
    expect(
      AppLogger.instance.recent
          .where((e) => e.level == 'W' && e.tag == 'inline'),
      isEmpty,
    );
  });

  // —— SettingsStore 字段持久化与归一 ——

  test('独立补全模型字段持久化、空白归 null、apiStyle 白名单', () async {
    final store = await _initStore();
    await store.setInlineCompletionProviderId(' small ');
    await store.setInlineCompletionModelId('m-1');
    expect(store.inlineCompletionProviderId, 'small');
    expect(store.inlineCompletionModelId, 'm-1');
    // 空白串=未配置：置空即 remove 落盘。
    await store.setInlineCompletionModelId('  ');
    expect(store.inlineCompletionModelId, isNull);
    // 重新 init 后读盘一致。
    final store2 = await SettingsStore.init();
    expect(store2.inlineCompletionProviderId, 'small');
    expect(store2.inlineCompletionModelId, isNull);
    // apiStyle 非白名单值归一为 null（跟随 provider），白名单值原样落盘。
    await store2.setInlineCompletionApiStyle('bogus');
    expect(store2.inlineCompletionApiStyle, isNull);
    await store2.setInlineCompletionApiStyle('anthropic');
    expect(store2.inlineCompletionApiStyle, 'anthropic');
  });
}
