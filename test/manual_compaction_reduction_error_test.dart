import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/version/checkpoint_store.dart';

AiProviderConfig _provider() => AiProviderConfig(
      id: 'test-provider',
      name: 'Test',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

AiModelOption _model() =>
    AiModelOption(id: 'test-model', contextLength: 16000);

/// A6 假客户端：摘要输出远超被摘要历史的 token 量——触发 F2 压缩反涨
/// 保护（tokensAfter >= tokensBefore）。此时 droppedCount 恒为 0，旧
/// compactNow 只判 droppedCount==0，把"压缩反涨"误报成"历史较少"。
class _InflatingSummaryClient extends AgentClient {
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
    yield AgentStreamEvent(content: '膨胀摘要 ' * 4000);
    yield AgentStreamEvent(done: true, terminated: true);
  }
}

void main() {
  test('A6 compactNow 压缩反涨时返回反涨错误而非"历史较少"', () async {
    final dir = await Directory.systemTemp.createTemp('a6-compact-');
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    final client = _InflatingSummaryClient();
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
    // 12 条短历史：正常压缩本可丢弃 4 条；膨胀摘要触发反涨保护。
    for (var i = 1; i <= 12; i++) {
      await chats.addMessageTo(
        sessionId: sid,
        msg: ChatMessage(id: 'm$i', role: 'user', text: '第$i条历史'),
      );
    }
    final result = await runner.compactNow(
      sessionId: sid,
      provider: _provider(),
      model: _model(),
      rootPath: dir.path,
    );
    expect(
      result,
      contains('未下降'),
      reason: 'F2 反涨保护的错误文案必须透出，不得被"历史较少"误报吞掉',
    );
    // 反涨不推进压缩边界：历史保留，压缩摘要不落地（droppedCount 保持 0）。
    final s = chats.sessionById(sid)!;
    expect(s.compactedDropped, 0, reason: '反涨不得推进 dropped 计数');
    expect(s.compactionSummary, isNull, reason: '反涨不得写入摘要');
    // 反涨路径也不得压缩成功文案。
    expect(result, isNot(contains('压缩完成')));
  });
}