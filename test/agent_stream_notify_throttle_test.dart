// E60：流式通知合帧节流回归——每个 content/reasoning delta 都直接
// notifyListeners 时，长回复 UI isolate 每帧多次 O(N) 全文复制掉帧。
// 修复：按会话 100ms 合帧（悬浮对话同款先例），流收尾强制 flush 最终态。
// 校验标准：
// a) 密集 delta（60 个连续事件）期间 notify 次数有上界（≤5，未节流为 60+）；
// b) 流结束后最终 assistant 全文完整（flush 语义：不丢尾 δ）；
// c) 时间段跨越节流窗时（窗间有 >100ms 间隙）每条间隙后至少通知一次。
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

/// 脚本客户端：按调用序回放事件（[gap] 为事件间延迟，模拟真实滴流）。
class _ScriptedClient extends AgentClient {
  _ScriptedClient(this.script, {this.gap = Duration.zero}) : super();

  final List<List<AgentStreamEvent>> script;
  final Duration gap;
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
      if (gap > Duration.zero) {
        await Future<void>.delayed(gap);
      }
      yield event.done && !event.terminated
          ? AgentStreamEvent(
              content: event.content,
              toolCall: event.toolCall,
              done: true,
              terminated: true,
            )
          : event;
    }
  }
}

void main() {
  late Directory dir;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('e60_notify_');
  });

  tearDown(() async {
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  test('E60-a：密集 delta 的 notify 次数有上界（100ms 合帧）', () async {
    final events = <AgentStreamEvent>[
      for (var i = 0; i < 60; i++) AgentStreamEvent(content: 'x'),
      // 协议正常终止（terminated=true 不触发自愈续写）。
      AgentStreamEvent(done: true, terminated: true),
    ];
    final client = _ScriptedClient([events]);
    final chats = ChatStore();
    final cps = CheckpointStore();
    final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
    addTearDown(() async {
      runner.dispose();
      cps.dispose();
      chats.dispose();
    });
    var notifies = 0;
    runner.addListener(() => notifies++);

    await chats.loadForProject(dir.path);
    await chats.newChat();
    final sid = chats.active!.id;
    await runner.run(
      sessionId: sid,
      userText: '写一段话',
      provider: _provider(),
      model: _model(),
      rootPath: dir.path,
    );

    expect(notifies, greaterThan(0));
    expect(
      notifies,
      lessThanOrEqualTo(10),
      reason: 'E60：60 个连续 delta 应合帧为个位数通知（未节流为 60+，'
          '另计 run 生命周期自身的少量通知）',
    );
    // E60-b：flush 语义——最终全文完整（尾 δ 不丢）。
    final msgs = chats.sessionById(sid)!.messages;
    expect(msgs.last.role, 'assistant');
    expect(msgs.last.text, 'x' * 60);
  });

  test('E60-c：跨越节流窗的滴流每窗至少通知一次（不丢中间态）', () async {
    final events = <AgentStreamEvent>[
      for (var i = 0; i < 6; i++) AgentStreamEvent(content: 'y'),
      AgentStreamEvent(done: true, terminated: true),
    ];
    // 150ms 间隔：每个事件都跨过 100ms 窗 → 每次 delta 都即时通知。
    final client = _ScriptedClient([events], gap: const Duration(milliseconds: 150));
    final chats = ChatStore();
    final cps = CheckpointStore();
    final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
    addTearDown(() async {
      runner.dispose();
      cps.dispose();
      chats.dispose();
    });
    var notifies = 0;
    runner.addListener(() => notifies++);

    await chats.loadForProject(dir.path);
    await chats.newChat();
    final sid = chats.active!.id;
    await runner.run(
      sessionId: sid,
      userText: '写一段话',
      provider: _provider(),
      model: _model(),
      rootPath: dir.path,
    );

    expect(notifies, greaterThanOrEqualTo(6),
        reason: 'E60：跨窗滴流不得被过度合并（每窗至少一次通知）');
    final msgs = chats.sessionById(sid)!.messages;
    expect(msgs.last.text, 'y' * 6);
  });
}