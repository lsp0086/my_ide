// I5 压缩细节对齐（Roo Condensation v2 轻量版）：
// - 压缩后消息序列：摘要作唯一前缀 + 最近窗口续跑，不残留旧消息长尾；
// - /skill 硬路由跨压缩：当轮路由轮触发压缩后，工具集仍按 skill
//   allowed-tools 收紧、skill 正文指令仍注入请求。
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

AiModelOption _model() =>
    AiModelOption(id: 'test-model', contextLength: 16000);

/// 按请求记录 messages 与工具名清单；tools==null 的摘要调用回固定摘要，
/// 主请求回普通回复。
class _RecordingClient extends AgentClient {
  final List<List<Map<String, dynamic>>> requests = [];
  final List<List<String>> toolsPerRequest = [];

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
    requests.add([for (final m in messages) Map<String, dynamic>.from(m)]);
    toolsPerRequest.add([
      for (final t in tools ?? const [])
        '${(t['function'] as Map<String, dynamic>?)?['name'] ?? ''}',
    ]);
    yield AgentStreamEvent(
      content: tools == null ? '【摘要】用户目标：继续改动文件。' : '收到',
    );
    // E4-SELFHEAL：脚本完成=协议正常终止，防切断自愈多发续写。
    yield AgentStreamEvent(done: true, terminated: true);
  }
}

/// 预置 6 组大文本 user/assistant（触发轮首自动压缩），跑一轮并返回
/// 假客户端收到的请求序列（[0]=摘要调用，[1]=主请求）。
Future<List<List<Map<String, dynamic>>>> _seedAndRun(
  Directory dir,
  AgentRunner runner,
  ChatStore chats,
  _RecordingClient client, {
  required String userText,
}) async {
  final sid = chats.active!.id;
  for (var i = 1; i <= 6; i++) {
    await chats.addMessageTo(
      sessionId: sid,
      msg: ChatMessage(role: 'user', text: '需求$i ' * 1500),
    );
    await chats.addMessageTo(
      sessionId: sid,
      msg: ChatMessage(role: 'assistant', text: '完成$i ' * 1500),
    );
  }
  await runner.run(
    sessionId: sid,
    userText: userText,
    provider: _provider(),
    model: _model(),
    rootPath: dir.path,
  );
  return client.requests;
}

void main() {
  setUpAll(() async {
    // run() 轮首 SkillManager.ensureLoaded 会读 SettingsStore，未初始化即崩。
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  group('压缩后消息序列：单一摘要前缀，无旧消息长尾', () {
    test('超长会话触发压缩：主请求=摘要前缀+最近窗口，被摘要消息不重发', () async {
      final dir = await Directory.systemTemp.createTemp('i5-seq-');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      final client = _RecordingClient();
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      addTearDown(() async {
        runner.dispose();
        cps.dispose();
        chats.dispose();
      });
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final requests = await _seedAndRun(
        dir,
        runner,
        chats,
        client,
        userText: '继续',
      );
      // [0]=摘要调用（触发压缩），[1]=压缩后的主请求。
      expect(requests.length, 2);
      final main = requests[1];
      // 摘要前缀存在。
      final summaryIdx = main.indexWhere(
        (m) => '${m['role']}' == 'system' && '${m['content']}'.contains('【历史摘要】'),
      );
      expect(summaryIdx, greaterThanOrEqualTo(0), reason: '压缩摘要必须作前缀注入');
      // 摘要之后才是历史原文（摘要是唯一记忆前缀）。
      final historyIdx = main.indexWhere(
        (m) => '${m['content']}'.contains('完成3'),
      );
      expect(historyIdx, greaterThan(summaryIdx));
      // 无旧消息长尾：被摘要掉的前 5 条不重发。
      for (final gone in ['需求1', '完成1', '需求2', '完成2', '需求3']) {
        expect(
          main.any((m) => '${m['content']}'.contains(gone)),
          isFalse,
          reason: '被摘要的旧消息 $gone 不得残留长尾重发',
        );
      }
      // 最近窗口与当轮 user 消息保留（keepRecent=8）。
      expect(main.any((m) => '${m['content']}'.contains('需求6')), isTrue);
      expect(main.any((m) => '${m['content']}'.contains('完成6')), isTrue);
      expect('${main.last['role']}', 'user');
      expect('${main.last['content']}', '继续');
    });

    test('压缩后下一轮仍以摘要前缀+最近窗口续跑，不回灌全量历史', () async {
      final dir = await Directory.systemTemp.createTemp('i5-seq2-');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      final client = _RecordingClient();
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      addTearDown(() async {
        runner.dispose();
        cps.dispose();
        chats.dispose();
      });
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;
      await _seedAndRun(dir, runner, chats, client, userText: '继续');
      expect(chats.sessionById(sid)!.compactionSummary, isNotEmpty);
      // 第二次 run：假客户端继续按序应答（摘要调用如有、主请求）。
      final before = client.requests.length;
      await runner.run(
        sessionId: sid,
        userText: '再继续',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      final secondTurn = client.requests.sublist(before);
      expect(secondTurn, isNotEmpty);
      final main = secondTurn.last;
      expect(
        main.any(
          (m) =>
              '${m['role']}' == 'system' &&
              '${m['content']}'.contains('【历史摘要】'),
        ),
        isTrue,
        reason: '后续轮仍以摘要前缀续跑',
      );
      for (final gone in ['需求1', '完成1', '需求2', '完成2', '需求3']) {
        expect(
          main.any((m) => '${m['content']}'.contains(gone)),
          isFalse,
          reason: '后续轮不得回灌被摘要的旧历史 $gone',
        );
      }
      expect('${main.last['content']}', '再继续');
    });
  });

  group('/skill 硬路由跨压缩保留', () {
    test('路由轮触发压缩：工具集仍收紧、skill 指令仍注入', () async {
      final dir = await Directory.systemTemp.createTemp('i5-skill-');
      final skillDir =
          Directory('${dir.path}/.my_ide/skills/compact-route-skill');
      skillDir.createSync(recursive: true);
      File('${skillDir.path}/SKILL.md').writeAsStringSync(
        '---\nname: compact-route-skill\n'
        'description: compaction alignment routed skill\n'
        'allowed-tools: read_file\n---\n正文占位\n',
      );
      AgentRunner.debugSkillBodyLoaderForTest =
          (name) async => '【SKILL正文】逐步执行-marker($name)';
      addTearDown(() => AgentRunner.debugSkillBodyLoaderForTest = null);
      final client = _RecordingClient();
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
      final requests = await _seedAndRun(
        dir,
        runner,
        chats,
        client,
        userText: '/compact-route-skill 执行任务',
      );
      expect(requests.length, 2, reason: '路由轮同样触发压缩：摘要调用+主请求');
      final main = requests[1];
      // 压缩已发生（摘要前缀在主请求中）。
      expect(
        main.any(
          (m) =>
              '${m['role']}' == 'system' &&
              '${m['content']}'.contains('【历史摘要】'),
        ),
        isTrue,
      );
      // 硬路由 skill 正文跨压缩保留（system 指令行 + 正文）。
      final skillMsg = main.firstWhere(
        (m) => '${m['content']}'.contains('【已自动加载 Skill：compact-route-skill】'),
        orElse: () => const {},
      );
      expect(skillMsg.isNotEmpty, isTrue, reason: '压缩后 skill 指令不得丢失');
      expect('${skillMsg['content']}', contains('【SKILL正文】逐步执行-marker'));
      // 工具集仍按 skill allowed-tools 收紧（不被压缩重置为全量）。
      final tools = client.toolsPerRequest[1];
      expect(tools, contains('read_file'));
      expect(tools, isNot(contains('write_file')),
          reason: '跨压缩后工具集不得回退全量 schema');
      expect(tools, isNot(contains('run_command')));
      // 当轮 /skill 用户消息在最近窗口保留。
      expect(
        main.any((m) => '${m['content']}'.contains('/compact-route-skill 执行任务')),
        isTrue,
      );
    });
  });
}
