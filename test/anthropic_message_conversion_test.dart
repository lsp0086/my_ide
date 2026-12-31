import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';

/// Anthropic 协议转换回归：历史窗口裁剪后的首条角色、连续同角色合并、
/// tool_use → tool_result 配对。
void main() {
  late AgentClient client;
  setUp(() => client = AgentClient());
  tearDown(() => client.dispose());

  test('历史窗口以 assistant 开头时补一条 user 占位（Anthropic 硬要求）', () {
    final out = client.anthropicMessagesForTest([
      {'role': 'system', 'content': 'SYS'},
      // 前一条 user 已被 token 预算裁掉，边界落在 assistant 上。
      {
        'role': 'assistant',
        'content': null,
        'tool_calls': [
          {
            'id': 'c1',
            'type': 'function',
            'function': {'name': 'read_file', 'arguments': '{"path":"a"}'},
          },
        ],
      },
      {
        'role': 'tool',
        'tool_call_id': 'c1',
        'name': 'read_file',
        'content': 'body',
      },
      {'role': 'assistant', 'content': '上一轮结论'},
      {'role': 'user', 'content': '这一轮的问题'},
    ]);

    expect(out.first['role'], 'user');
    expect('${out.first['content']}', contains('接续此前'));
    // tool_use / tool_result 配对完整保留。
    expect(out[1]['role'], 'assistant');
    expect(out[2]['role'], 'user');
    expect('${out[2]['content']}', contains('tool_result'));
    expect(out.last['role'], 'user');
  });

  test('首条本身是 user 时不额外插入占位', () {
    final out = client.anthropicMessagesForTest([
      {'role': 'system', 'content': 'SYS'},
      {'role': 'user', 'content': '你好'},
      {'role': 'assistant', 'content': '在'},
    ]);
    expect(out.length, 2);
    expect(out.first['role'], 'user');
    expect('${out.first['content']}', '你好');
  });

  test('连续同角色合并为一条（不再触发 Anthropic 400）', () {
    final out = client.anthropicMessagesForTest([
      {'role': 'user', 'content': 'A'},
      {'role': 'user', 'content': 'B'},
      {'role': 'assistant', 'content': 'C'},
    ]);
    expect(out.length, 2);
    expect('${out.first['content']}', contains('A\nB'));
  });
}
