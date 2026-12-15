// 多步思考分隔：reasoning 跨工具步累积时必须留步骤边界，不能无缝拼成一段。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 两步脚本：每步先给 reasoning 再给一个只读工具调用，最后一步收尾。
class _TwoStepReasoningClient extends AgentClient {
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
    final toolTurns = messages
        .where((m) => m['role'] == 'assistant' && m['tool_calls'] != null)
        .length;
    if (toolTurns == 0) {
      yield AgentStreamEvent(reasoning: '第一步推理');
      yield AgentStreamEvent(
        toolCall: AgentToolCall(
          id: 'call-1',
          name: 'list_dir',
          arguments: {'path': '.'},
        ),
      );
      yield AgentStreamEvent(done: true, terminated: true);
      return;
    }
    if (toolTurns == 1) {
      yield AgentStreamEvent(reasoning: '第二步推理');
      yield AgentStreamEvent(
        toolCall: AgentToolCall(
          id: 'call-2',
          name: 'list_dir',
          arguments: {'path': '.'},
        ),
      );
      yield AgentStreamEvent(done: true, terminated: true);
      return;
    }
    yield AgentStreamEvent(content: '完成');
    yield AgentStreamEvent(done: true, terminated: true);
  }
}

AiProviderConfig _provider() => AiProviderConfig(
  id: 'test-provider',
  name: 'Test',
  baseUrl: 'http://127.0.0.1',
  fullUrl: true,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('多步 reasoning 累积时空行分隔，思考内容不丢', () async {
    SharedPreferences.setMockInitialValues({});
    final settings = await SettingsStore.init();
    final dir = await Directory.systemTemp.createTemp('thinksep-');
    final chats = ChatStore();
    final cps = CheckpointStore();
    final runner = AgentRunner(
      chats: chats,
      checkpoints: cps,
      client: _TwoStepReasoningClient(),
    );
    addTearDown(() async {
      runner.dispose();
      cps.dispose();
      chats.dispose();
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    runner.loadSettings(settings);
    await chats.loadForProject(dir.path);
    await chats.newChat();
    final sid = chats.active!.id;

    await runner.run(
      sessionId: sid,
      userText: '看看目录',
      provider: _provider(),
      model: AiModelOption(id: 'test-model'),
      rootPath: dir.path,
    );

    final last = chats.active!.messages.last;
    final thinking = last.thinking ?? '';
    expect(thinking, contains('第一步推理'));
    expect(thinking, contains('第二步推理'));
    // 步边界：两段推理之间至少一个空行，而不是直接拼接。
    expect(thinking, contains('第一步推理\n\n第二步推理'));
  });
}
