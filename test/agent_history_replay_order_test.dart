import 'dart:convert';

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
          command: 'read_file(lib/a.dart)',
          output: 'file content',
          args: const {'path': 'lib/a.dart'},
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
    // C-CTX-6：回放的是真实入参 JSON（与工具 schema 同构），
    // 不是 {"args": "人类可读摘要"}。
    expect(calls.single['function']['arguments'], jsonEncode({'path': 'lib/a.dart'}));

    final tool = entries[1];
    expect(tool['tool_call_id'], calls.single['id']);
    expect(tool['content'], 'file content');

    final finalAssistant = entries[2];
    expect(finalAssistant['content'], contains('本轮已完成'));
    expect(finalAssistant.containsKey('tool_calls'), isFalse);
  });

  test('旧会话无结构化入参：降级为文本轨迹块，不伪造 {"args": 摘要}', () {
    final message = ChatMessage(
      id: 'hist-order-2',
      role: 'assistant',
      text: '上一轮改完了',
      toolTrace: [
        CommandRecord(command: 'read_file(lib/a.dart)', output: 'file content'),
      ],
    );

    final entries = AgentRunnerCommandTrace.historyAssistantEntriesForTest(
      message,
      {'read_file'},
    );

    // 单条纯文本 assistant（无 tool_calls），且摘要以文本形式保留。
    expect(entries.length, 1);
    expect(entries.single['role'], 'assistant');
    expect(entries.single.containsKey('tool_calls'), isFalse);
    final content = '${entries.single['content']}';
    expect(content, contains('read_file(lib/a.dart)'));
    expect(content, contains('file content'));
    expect(content, isNot(contains('"args"')));
  });

  test('失败结果回放带失败标，模型不会误判成功', () {
    final message = ChatMessage(
      id: 'hist-order-3',
      role: 'assistant',
      text: '',
      toolTrace: [
        CommandRecord(
          command: 'read_file(lib/missing.dart)',
          output: '',
          ok: false,
          args: const {'path': 'lib/missing.dart'},
        ),
      ],
    );

    final entries = AgentRunnerCommandTrace.historyAssistantEntriesForTest(
      message,
      {'read_file'},
    );
    expect(entries[1]['role'], 'tool');
    expect('${entries[1]['content']}', startsWith('【失败】'));
    expect('${entries[1]['content']}', contains('无输出'));
  });

  test('结构化入参随落盘往返保留；旧会话缺字段为 null（不臆造）', () {
    final rec = CommandRecord(
      command: 'read_file(lib/a.dart)',
      output: 'body',
      args: const {
        'path': 'lib/a.dart',
        'limit': 100,
        'nested': {'flag': true},
      },
    );
    final encoded = jsonDecode(jsonEncode(rec.toJson())) as Map<String, dynamic>;
    final back = CommandRecord.fromJson(encoded);
    expect(back.args, isNotNull);
    expect(back.args!['path'], 'lib/a.dart');
    expect(back.args!['limit'], 100);
    expect(back.args!['nested'], {'flag': true});

    final legacy = CommandRecord.fromJson({
      'command': 'read_file(lib/a.dart)',
      'ok': true,
    });
    expect(legacy.args, isNull);
  });

  test('入参清洗：脱敏、限长、超限整体降级', () {
    final ok = AgentRunnerCommandTrace.sanitizeToolArgs({
      'path': 'lib/a.dart',
      'count': 3,
      'nested': {'deep': ['x']},
    }, maxTotal: 6000);
    expect(ok, isNotNull);
    expect(ok!['path'], 'lib/a.dart');
    expect(ok['count'], 3);

    // 单值超长 → 截到 600 rune + 省略号（整文件内容不进历史）。
    final big = AgentRunnerCommandTrace.sanitizeToolArgs({
      'path': 'lib/a.dart',
      'content': 'x' * 20000,
    });
    expect(big, isNotNull);
    expect('${big!['content']}'.length, lessThan(700));
    expect('${big['content']}', endsWith('…（入参过长已截断）'));

    // 多项合计超 6000 字符 → 整体放弃结构化回放（返回 null 走文本降级）。
    final tooBig = AgentRunnerCommandTrace.sanitizeToolArgs({
      for (var i = 0; i < 40; i++) 'k$i': 'v' * 200,
    });
    expect(tooBig, isNull);

    final huge = AgentRunnerCommandTrace.sanitizeToolArgs({
      'command': 'y' * 5000,
    });
    expect('${huge!['command']}', endsWith('…（入参过长已截断）'));
    expect('${huge['command']}'.length, lessThan(700));

    expect(AgentRunnerCommandTrace.sanitizeToolArgs(const {}), isNull);
  });
}
