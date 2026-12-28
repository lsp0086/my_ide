import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/chat_store.dart';

void main() {
  test('历史工具按调用/结果成对回放，最终答复位于工具结果之后', () {
    final message = ChatMessage(
      id: 'hist-order-1',
      role: 'assistant',
      text: '本轮已完成',
      toolTrace: [
        CommandRecord(
          command: 'read_file({"path":"lib/a.dart"})',
          output: 'file content',
        ),
      ],
    );

    final entries = AgentRunnerCommandTrace.historyAssistantEntriesForTest(
      message,
      {'read_file'},
    );

    expect(entries.map((m) => m['role']).toList(), [
      'assistant',
      'tool',
      'assistant',
    ]);

    final firstAssistant = entries[0];
    expect(firstAssistant['content'], isNull);
    final calls = firstAssistant['tool_calls'] as List;
    expect(calls.single['function']['name'], 'read_file');

    final tool = entries[1];
    expect(tool['tool_call_id'], calls.single['id']);
    expect(tool['content'], 'file content');

    final finalAssistant = entries[2];
    expect(finalAssistant['content'], contains('本轮已完成'));
    expect(finalAssistant.containsKey('tool_calls'), isFalse);
  });
}
