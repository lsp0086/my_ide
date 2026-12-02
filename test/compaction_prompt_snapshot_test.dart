import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/context_compactor.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:path/path.dart' as p;

AiProviderConfig _provider() => AiProviderConfig(
  id: 'test-provider',
  name: 'Test',
  baseUrl: 'http://127.0.0.1',
  fullUrl: true,
);

AiModelOption _model() =>
    AiModelOption(id: 'test-model', contextLength: 16000);

/// 记录摘要请求并回固定摘要文本的假客户端。
class _RecordingClient extends AgentClient {
  _RecordingClient();

  final List<String> prompts = [];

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
    prompts.add('${messages.last['content']}');
    yield AgentStreamEvent(content: '【摘要】测试摘要。');
    yield AgentStreamEvent(done: true, terminated: true);
  }
}

ChatMessage _msg(String id, String text) =>
    ChatMessage(id: id, role: 'user', text: text);

void main() {
  group('B9 自定义压缩摘要指令', () {
    test('非空指令替换默认要求块，历史体保留', () async {
      final client = _RecordingClient();
      final compactor = ContextCompactor(client: client)
        ..summaryInstruction = '只保留目标与文件清单，不要命令记录';
      final history = [
        for (var i = 0; i < 12; i++) _msg('m$i', '消息$i 内容'),
      ];
      final r = await compactor.compact(
        history: history,
        provider: _provider(),
        model: _model(),
      );
      expect(r.summary, '【摘要】测试摘要。');
      expect(client.prompts, hasLength(1));
      final prompt = client.prompts.first;
      expect(prompt, contains('只保留目标与文件清单，不要命令记录'));
      expect(prompt, isNot(contains('用户目标（一句话）')));
      expect(prompt, contains('对话历史'));
      // 仅被丢弃的旧消息进摘要（12 条 keep 8 → 丢 m0..m3）。
      expect(prompt, contains('消息3 内容'));
      expect(prompt, isNot(contains('消息11 内容')));
    });

    test('空/空白指令走默认要求块', () async {
      final client = _RecordingClient();
      final compactor = ContextCompactor(client: client)
        ..summaryInstruction = '   ';
      final history = [
        for (var i = 0; i < 12; i++) _msg('m$i', '消息$i'),
      ];
      await compactor.compact(
        history: history,
        provider: _provider(),
        model: _model(),
      );
      expect(client.prompts.first, contains('用户目标（一句话）'));
    });
  });

  group('B9 压缩前快照可回退', () {
    late Directory dir;
    late ChatStore chats;
    late String sid;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('b9-compaction-');
      chats = ChatStore();
      await chats.loadForProject(dir.path);
      await chats.newChat();
      sid = chats.active!.id;
      for (var i = 1; i <= 20; i++) {
        await chats.addMessageTo(
          sessionId: sid,
          msg: _msg('m$i', '正文第$i条'),
        );
      }
    });

    tearDown(() async {
      chats.dispose();
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });

    File backupFile() => File(
      p.join(dir.path, '.my_ide', 'compaction_backup', '$sid.json'),
    );

    test('真实压缩前打快照：undoLastCompaction 恢复压缩前状态且一次性', () async {
      // compactManual：丢 12 条（keepRecent 8）。
      await chats.compactManual(sid, keepRecent: 8);
      final s1 = chats.sessionById(sid)!;
      expect(s1.compactedDropped, 12);
      expect(s1.compactionSummary, isNotNull);
      expect(backupFile().existsSync(), isTrue,
          reason: '压缩落盘后应存在恢复快照');

      // 回退：恢复压缩前状态（无摘要/边界，丢弃 0）。
      final ok = await chats.undoLastCompaction(sid);
      expect(ok, isTrue);
      final s2 = chats.sessionById(sid)!;
      expect(s2.compactionSummary, isNull);
      expect(s2.compactionUntilMessageId, isNull);
      expect(s2.compactedDropped, 0);
      expect(backupFile().existsSync(), isFalse, reason: '快照一次性（恢复后删除）');

      // 无快照再回退返回 false。
      expect(await chats.undoLastCompaction(sid), isFalse);
    });

    test('第二次压缩的快照保存第一次压缩后的状态（回退到最近一次压缩前）', () async {
      await chats.compactManual(sid, keepRecent: 8);
      await chats.compactManual(sid, keepRecent: 8);
      final s = chats.sessionById(sid)!;
      expect(s.compactedDropped, greaterThan(0));

      // 回退一次 → 恢复到第二次压缩前（即第一次压缩后）状态。
      expect(await chats.undoLastCompaction(sid), isTrue);
      final restored = chats.sessionById(sid)!;
      expect(restored.compactedDropped, 12);
      expect(restored.compactionSummary, isNotNull);

      // 快照单槽一次性：再回退无快照返回 false。
      expect(await chats.undoLastCompaction(sid), isFalse);
    });

    test('droppedCount=0 或 touchMemory=false 不打快照', () async {
      await chats.saveCompaction(
        sessionId: sid,
        summary: '空压缩',
        droppedCount: 0,
      );
      expect(backupFile().existsSync(), isFalse);

      await chats.saveCompaction(
        sessionId: sid,
        summary: '借路径',
        droppedCount: 3,
        untilMessageId: 'm3',
        touchMemory: false,
      );
      expect(backupFile().existsSync(), isFalse);
      // 借路径调用不推进边界以外的语义：摘要已写入。
      expect(chats.sessionById(sid)!.compactionSummary, '借路径');
    });
  });
}
