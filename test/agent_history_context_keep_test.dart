import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/version/checkpoint_store.dart';

/// 不跑真实请求的客户端桩。
class _IdleClient extends AgentClient {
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
    yield AgentStreamEvent(done: true);
  }
}

ChatMessage _msg(String id, String text, {String role = 'user'}) =>
    ChatMessage(id: id, role: role, text: text);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('C-CTX-KEEP 上下文预算：预算优先，保底只留最近 2 条', () {
    late AgentRunner runner;
    setUp(() {
      runner = AgentRunner(
        chats: ChatStore(),
        checkpoints: CheckpointStore(),
        client: _IdleClient(),
      );
    });
    tearDown(() => runner.dispose());

    test('单条即超预算时不再无条件保 8 条', () {
      // contextLength 8000 → 历史预算 5600，减去系统提示后仍有 4000 下限。
      // 每条 20000 字符（≈5000 token）都超预算：旧口径会硬留 8 条（总量
      // 约 4 万 token，直接冲破窗口），新口径只留最近 2 条。
      final model = AiModelOption(id: 'm', contextLength: 8000);
      final messages = [
        for (var i = 0; i < 10; i++)
          _msg('m$i', 'x' * 20000, role: i.isEven ? 'user' : 'assistant'),
      ];
      final kept = runner.budgetHistoryForTest(messages, model, 'sys');

      expect(kept.length, 2);
      expect(kept.last.id, 'm9', reason: '当前提问必须在窗口尾部');
      expect(kept.first.id, 'm8');
    });

    test('预算够时仍保留尽量多的历史（不被下限截断）', () {
      final model = AiModelOption(id: 'm', contextLength: 200000);
      final messages = [
        for (var i = 0; i < 20; i++) _msg('s$i', 'short line $i'),
      ];
      final kept = runner.budgetHistoryForTest(messages, model, 'sys');
      expect(kept.length, 20);
    });
  });

  group('C-CTX-4 工具轨迹：超上限保头保尾', () {
    test('45 条轨迹：前 6 条与最新一条都在，中间最旧被淘汰', () {
      final runner = AgentRunner(
        chats: ChatStore(),
        checkpoints: CheckpointStore(),
        client: _IdleClient(),
      );
      addTearDown(runner.dispose);
      for (var i = 0; i < 45; i++) {
        runner.pushCommandTraceForTest(
          <CommandRecord>[],
          'read_file',
          {'path': 'f$i.dart'},
          AgentToolResult(ok: true, output: 'ok $i'),
          sessionId: 's1',
        );
      }
      final trace = runner.toolTraceOf('s1');
      expect(trace.length, 40);
      expect(
        trace.first.command,
        contains('f0.dart'),
        reason: '本轮开头的「读规则/定方案」不能因为后续工具多就被丢掉',
      );
      expect(trace.last.command, contains('f44.dart'));
      expect(
        trace.map((t) => t.command).any((c) => c.contains('f6.dart')),
        isFalse,
        reason: '淘汰的是保头之后最旧的那条',
      );
      // 头 6 条 + 尾部最新 34 条：仍在 40 条上限内，且头尾都在。
      expect(trace.map((t) => t.command).any((c) => c.contains('f40.dart')), isTrue);
      expect(trace.map((t) => t.command).toSet().length, 40);
    });
  });

  group('探针与真实请求逐块同构（唯一组装入口）', () {
    test('探针块是真实请求块的前缀，只少压缩后才生成的重读块/折叠地图', () {
      final runner = AgentRunner(
        chats: ChatStore(),
        checkpoints: CheckpointStore(),
        client: _IdleClient(),
      );
      addTearDown(runner.dispose);
      final requestBlocks = runner.headerSystemBlocksForTest(
        mode: AgentMode.agent,
        routedSkill: 'sheet',
        routedSkillBody: '技能正文',
        compactionSummary: '摘要',
        memoryBlock: '记忆块',
        todosFocusBlock: '待办块',
        planSummaryBlock: '计划块',
        hookContextBlock: 'hook 块',
        rereadActiveBlock: '重读块',
        codeFoldMapBlock: '折叠地图',
      );
      final probeBlocks = runner.headerSystemBlocksForTest(
        mode: AgentMode.agent,
        routedSkill: 'sheet',
        routedSkillBody: '技能正文',
        compactionSummary: '摘要',
        memoryBlock: '记忆块',
        todosFocusBlock: '待办块',
        planSummaryBlock: '计划块',
        hookContextBlock: 'hook 块',
      );

      expect(requestBlocks.length, probeBlocks.length + 2);
      expect(
        requestBlocks.take(probeBlocks.length).toList(),
        probeBlocks,
        reason: '同一入口组装，探针不得少块也不得乱序',
      );
      expect(
        probeBlocks.any(
          (b) => '${b['content']}'.contains('已自动加载 Skill'),
        ),
        isTrue,
        reason: 'Skill 正文必须计入压缩估算，否则压缩触发系统性偏晚',
      );
    });
  });

  group('C-CTX-7 中间步正文进历史', () {
    test('本步叙述回放成 assistant.tool_calls.content，同一步只挂一次', () {
      final message = ChatMessage(
        id: 'hist-say-1',
        role: 'assistant',
        text: '本轮完成',
        toolTrace: [
          CommandRecord(
            command: 'read_file(lib/a.dart)',
            output: 'a',
            args: const {'path': 'lib/a.dart'},
            stepText: '先看看 a 里的接口定义',
          ),
          // 同一步的第二个工具：叙述相同，不重复挂。
          CommandRecord(
            command: 'read_file(lib/b.dart)',
            output: 'b',
            args: const {'path': 'lib/b.dart'},
            stepText: '先看看 a 里的接口定义',
          ),
          CommandRecord(
            command: 'read_file(lib/c.dart)',
            output: 'c',
            args: const {'path': 'lib/c.dart'},
            stepText: '接着核对 c 的实现',
          ),
        ],
      );

      final entries = AgentRunnerCommandTrace.historyAssistantEntriesForTest(
        message,
        {'read_file'},
      );
      final calls = entries
          .where((e) => (e['tool_calls'] as List?)?.isNotEmpty ?? false)
          .toList();
      expect(calls.length, 3);
      expect(calls[0]['content'], '先看看 a 里的接口定义');
      expect(calls[1]['content'], isNull, reason: '同一步同一段叙述不重复');
      expect(calls[2]['content'], '接着核对 c 的实现');
    });

    test('旧会话没有叙述字段：content 仍为 null，行为不变', () {
      final message = ChatMessage(
        id: 'hist-say-2',
        role: 'assistant',
        text: '上一轮改完了',
        toolTrace: [
          CommandRecord(
            command: 'read_file(lib/a.dart)',
            output: 'a',
            args: const {'path': 'lib/a.dart'},
          ),
        ],
      );
      final entries = AgentRunnerCommandTrace.historyAssistantEntriesForTest(
        message,
        {'read_file'},
      );
      expect(entries.first['content'], isNull);
    });

    test('叙述随记录落盘并可读回', () async {
      final dir = await Directory.systemTemp.createTemp('say-roundtrip-');
      final path = '${dir.path}/s.json';
      final record = CommandRecord(
        command: 'read_file(lib/a.dart)',
        output: 'a',
        args: const {'path': 'lib/a.dart'},
        stepText: '先读 a',
      );
      await File(path).writeAsString(
        jsonEncode({'trace': [record.toJson()]}),
      );
      final decoded = jsonDecode(await File(path).readAsString()) as Map;
      final back = CommandRecord.fromJson(
        (decoded['trace'] as List).single as Map<String, dynamic>,
      );
      expect(back.stepText, '先读 a');
      await dir.delete(recursive: true);
    });
  });
}
