// 瞬态流重试的步级缓冲回滚回归：
// 流已吐出半截正文后以瞬态网络错误（Connection closed）中断，turn 侧
// 退避重发同一请求。重试前必须同时清空会话级流缓冲（_resetStreamParts +
// 截断）与 turn 局部 contentBuf/reasoningBuf——_resetStreamParts 触不到
// 局部 buf，漏清会让失败半截残留在 contentBuf，重发成功后新 delta 追加在
// 其后，最终 assistant 落库成“半截+完整”重复拼接。与 404 清链重试、
// length 简洁重试两条路径的 clear 口径对齐。
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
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

AiModelOption _model() => AiModelOption(id: 'test-model');

Future<Directory> _tempDir() =>
    Directory.systemTemp.createTemp('transient_retry_buf_');

/// 第 1 次请求：流出半截正文后以瞬态 Connection closed 中断；
/// 第 2 次（重试）：完整回答并正常结束。
class _HalfThenTransientClient extends AgentClient {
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
  }) async* {
    requests.add([for (final m in messages) Map<String, dynamic>.from(m)]);
    final idx = requests.length - 1;
    if (idx == 0) {
      yield AgentStreamEvent(content: '半截');
      throw http.ClientException(
        'Connection closed while receiving data',
      );
    }
    yield AgentStreamEvent(content: '完整回答');
    yield AgentStreamEvent(done: true, terminated: true);
  }
}

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  test('瞬态重试：失败半截不与重发完整内容重复拼进 assistant 落库', () async {
    final client = _HalfThenTransientClient();
    final dir = await _tempDir();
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
    final sid = chats.active!.id;

    await runner.run(
      sessionId: sid,
      userText: '问题',
      provider: _provider(),
      model: _model(),
      rootPath: dir.path,
    );

    expect(client.requests, hasLength(2),
        reason: '半截内容 + 瞬态断流应退避重试一次');

    final assistantText = chats
        .sessionById(sid)!
        .messages
        .where((m) => m.role == 'assistant')
        .map((m) => m.text)
        .join('\n');

    expect(assistantText, contains('完整回答'));
    expect(
      assistantText,
      isNot(contains('半截')),
      reason: '失败半截必须在重试前清空局部 contentBuf，'
          '不得与重发的完整内容重复拼接后落库',
    );
  });
}
