// F4 LLM 循环检测（Gemini CLI disableLoopDetection 口径）：
// 同指纹连续 N 次熔断本轮、用户"继续"后重置计数、阈值可配可关。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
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

AgentStreamEvent _readCall(String id, String path) => AgentStreamEvent(
      toolCall: AgentToolCall(
        id: id,
        name: 'read_file',
        arguments: {'path': path},
      ),
    );

AiProviderConfig _provider() => AiProviderConfig(
      id: 'test-provider',
      name: 'Test',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

void main() {
  setUpAll(() async {
    // run() 轮首 SkillManager.ensureLoaded 会读 SettingsStore，未初始化即崩。
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  group('F4 AgentLoopGuard 纯守卫', () {
    test('同指纹连续计数达阈值触发；指纹变化重新起算；重置清零；0 关闭', () {
      final guard = AgentLoopGuard(threshold: 5);
      for (var i = 0; i < 4; i++) {
        expect(guard.record('fp-a'), i + 1);
        expect(guard.tripped, isFalse);
      }
      expect(guard.record('fp-a'), 5);
      expect(guard.tripped, isTrue);
      // 换指纹：连续计数从 1 重新起算，不再触发。
      expect(guard.record('fp-b'), 1);
      expect(guard.tripped, isFalse);
      // 重置口径 = 轮首重建实例（A12：实例级 reset() 死代码已删除）。
      guard.record('fp-c');
      guard.record('fp-c');
      final fresh = AgentLoopGuard(threshold: 5);
      expect(fresh.consecutive, 0);
      expect(fresh.record('fp-c'), 1);
      // 阈值 0 = 关闭：任意次重复都不触发。
      final off = AgentLoopGuard(threshold: 0);
      for (var i = 0; i < 10; i++) {
        off.record('fp-x');
      }
      expect(off.tripped, isFalse);
    });

    test('阈值 1 = 首现豁免，同指纹第二次出现即熔断', () {
      final guard = AgentLoopGuard(threshold: 1);
      expect(guard.record('fp-a'), 1);
      expect(guard.tripped, isFalse, reason: '首现豁免一次');
      expect(guard.record('fp-a'), 2);
      expect(guard.tripped, isTrue, reason: '第二次即熔断');
      // wouldTrip 与 tripped 同熔断线（主循环判定用）。
      expect(guard.wouldTrip(1), isFalse);
      expect(guard.wouldTrip(2), isTrue);
    });

    test('默认阈值为 5', () {
      expect(AgentLoopGuard().threshold, 5);
      expect(AgentLoopGuard.defaultLoopDetectThreshold, 5);
    });
  });

  group('F4 主循环熔断', () {
    test('相同 read_file 连续第 5 次到达即熔断：不再执行也不再发请求', () async {
      final dir = await Directory.systemTemp.createTemp('f4-loop-');
      final file = File('${dir.path}/a.txt');
      await file.writeAsString('hello loop');
      // 硬熔断默认关闭（用户口径：不设默认硬限制），这里显式开启 5 走设置链路。
      await SettingsStore.instance.setInt('agentLoopDetectThreshold', 5);
      // 6 个脚本项：第 5 步熔断后第 6 项永不消费。
      final client = _ScriptedClient([
        for (var i = 1; i <= 6; i++)
          [_readCall('call-$i', file.path), AgentStreamEvent(done: true)],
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
      addTearDown(
        () => SettingsStore.instance.setInt('agentLoopDetectThreshold', 0),
      );
      runner.loadSettings(SettingsStore.instance);
      expect(runner.loopDetectThreshold, 5);
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;

      await runner.run(
        sessionId: sid,
        userText: '反复读文件',
        provider: _provider(),
        model: AiModelOption(id: 'test-model'),
        rootPath: dir.path,
      );

      // 第 5 次相同调用被拦截：只发出 5 次请求（4 次真实执行 + 1 次触发）。
      expect(client.requests.length, 5);
      final msgs = chats.sessionById(sid)!.messages;
      expect(msgs.last.role, 'assistant');
      expect(msgs.last.text, contains('检测到模型空转'));
      expect(msgs.last.text, contains('重复计数将重置'));
      expect(msgs.last.stopReason, '循环检测熔断');
    });

    test('继续后重置计数：同指纹再来 3 次不触发，正常完成', () async {
      final dir = await Directory.systemTemp.createTemp('f4-resume-');
      final file = File('${dir.path}/a.txt');
      await file.writeAsString('hello loop');
      await SettingsStore.instance.setInt('agentLoopDetectThreshold', 5);
      // 前 5 项供首轮（第 5 步熔断），后 4 项供继续轮（3 读 + 终答）。
      final client = _ScriptedClient([
        for (var i = 1; i <= 5; i++)
          [_readCall('call-$i', file.path), AgentStreamEvent(done: true)],
        for (var i = 6; i <= 8; i++)
          [_readCall('call-$i', file.path), AgentStreamEvent(done: true)],
        [AgentStreamEvent(content: '已读完，收工'), AgentStreamEvent(done: true)],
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
      addTearDown(
        () => SettingsStore.instance.setInt('agentLoopDetectThreshold', 0),
      );
      runner.loadSettings(SettingsStore.instance);
      expect(runner.loopDetectThreshold, 5);
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;

      await runner.run(
        sessionId: sid,
        userText: '反复读文件',
        provider: _provider(),
        model: AiModelOption(id: 'test-model'),
        rootPath: dir.path,
      );
      expect(client.requests.length, 5);
      expect(
        chats.sessionById(sid)!.messages.last.stopReason,
        '循环检测熔断',
      );

      // 用户"继续"：轮首重建守卫即重置连续计数，3 次同指纹 + 终答不再熔断。
      await runner.run(
        sessionId: sid,
        userText: '继续',
        provider: _provider(),
        model: AiModelOption(id: 'test-model'),
        rootPath: dir.path,
      );
      expect(client.requests.length, 9);
      final msgs = chats.sessionById(sid)!.messages;
      expect(msgs.last.role, 'assistant');
      expect(msgs.last.text, '已读完，收工');
      expect(msgs.last.stopReason, '完成');
    });

    test('阈值设 1（设置链路）：第一次执行、第二次同调用即熔断', () async {
      final dir = await Directory.systemTemp.createTemp('f4-t1-');
      final file = File('${dir.path}/a.txt');
      await file.writeAsString('hello loop');
      await SettingsStore.instance.setInt('agentLoopDetectThreshold', 1);
      final client = _ScriptedClient([
        [_readCall('call-1', file.path), AgentStreamEvent(done: true)],
        [_readCall('call-2', file.path), AgentStreamEvent(done: true)],
        [AgentStreamEvent(content: '不应到达'), AgentStreamEvent(done: true)],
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
        // 还原到默认关闭，避免泄漏到后续用例。
        await SettingsStore.instance.setInt('agentLoopDetectThreshold', 0);
      });
      runner.loadSettings(SettingsStore.instance);
      expect(runner.loopDetectThreshold, 1);
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;

      await runner.run(
        sessionId: sid,
        userText: '反复读文件',
        provider: _provider(),
        model: AiModelOption(id: 'test-model'),
        rootPath: dir.path,
      );

      // 第一次调用放行执行，第二次同指纹调用执行前熔断：只发 2 次请求。
      expect(client.requests.length, 2);
      final msgs = chats.sessionById(sid)!.messages;
      expect(msgs.last.role, 'assistant');
      expect(msgs.last.text, contains('检测到模型空转'));
      expect(msgs.last.stopReason, '循环检测熔断');
    });

    test('阈值设 0（关闭）走设置链路：5 次重复照常执行不熔断', () async {
      final dir = await Directory.systemTemp.createTemp('f4-off-');
      final file = File('${dir.path}/a.txt');
      await file.writeAsString('hello loop');
      await SettingsStore.instance.setInt('agentLoopDetectThreshold', 0);
      final client = _ScriptedClient([
        for (var i = 1; i <= 5; i++)
          [_readCall('call-$i', file.path), AgentStreamEvent(done: true)],
        [AgentStreamEvent(content: '完成'), AgentStreamEvent(done: true)],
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
        // 还原到默认关闭，避免泄漏到后续用例。
        await SettingsStore.instance.setInt('agentLoopDetectThreshold', 0);
      });
      runner.loadSettings(SettingsStore.instance);
      expect(runner.loopDetectThreshold, 0);
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;

      await runner.run(
        sessionId: sid,
        userText: '反复读文件',
        provider: _provider(),
        model: AiModelOption(id: 'test-model'),
        rootPath: dir.path,
      );

      // 关闭时 5 次重复全部执行，第 6 次请求为终答。
      expect(client.requests.length, 6);
      final msgs = chats.sessionById(sid)!.messages;
      expect(msgs.last.stopReason, '完成');
      expect(msgs.last.text, '完成');
    });
  });
}
