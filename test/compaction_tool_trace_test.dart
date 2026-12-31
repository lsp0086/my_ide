// T1（2026-12-31）：压缩摘要保留「观测/读取类」toolTrace 结果。
// 来源：Cline 4.1.29「Compaction summaries keep the output of run_commands」
// （https://github.com/cline/cline/blob/main/CHANGELOG.md ）——本项目命令输出
// 已由 compaction_command_output_test 覆盖，但 read_file/list_files/search/
// LSP/浏览器/computer 等非命令工具结果此前完全不进摘要 prompt，而
// estimateChatMessage 已把 toolTrace 计入压缩体量；旧消息被切走后这些读取
// 结果永久丢失。本文件锁定：解包→rune 安全尾部截断→重新围栏、命令类不与
// commands 块重复、预算/超长不抛、空 output 跳过。
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/context_compactor.dart';
import 'package:my_ide/ai/external_content.dart';
import 'package:my_ide/ai/provider_config.dart';

AiProviderConfig _provider() => AiProviderConfig(
  id: 'test-provider',
  name: 'Test',
  baseUrl: 'http://127.0.0.1',
  fullUrl: true,
);

AiModelOption _model() => AiModelOption(id: 'test-model', contextLength: 16000);

class _RecordingClient extends AgentClient {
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
    prompts.add('${messages.first['content']}');
    yield AgentStreamEvent(content: '【摘要】ok');
    yield AgentStreamEvent(done: true);
  }
}

String _envelope(String source, String body) =>
    wrapUntrustedToolOutput(source: source, body: body);

CommandRecord _trace(String title, String output) =>
    CommandRecord(command: title, output: output);

ChatMessage _msg(
  List<CommandRecord> trace, {
  List<CommandRecord> commands = const [],
}) => ChatMessage(
  role: 'assistant',
  text: '',
  toolTrace: trace,
  commands: commands,
);

Future<String> _condense(
  _RecordingClient client,
  List<ChatMessage> messages,
) async {
  await DefaultCompactionCondenser(
    client,
  ).condense(messages: messages, provider: _provider(), model: _model());
  return client.prompts.single;
}

void main() {
  test('(1) read_file 结果（带 UNTRUSTED 信封）进摘要 prompt 且重新围栏', () async {
    final client = _RecordingClient();
    final prompt = await _condense(client, [
      _msg([
        _trace(
          'read_file(lib/a.dart)',
          _envelope('read_file:lib/a.dart', 'READ_MARKER_42 关键实现'),
        ),
      ]),
    ]);
    expect(prompt, contains('READ_MARKER_42'));
    // 重新围栏：来源换成 compact:tool:<name>，正文仍在 UNTRUSTED 信封内。
    // （围栏开括号在源码为 ASCII，这里用 source 属性子串避免全/半角歧义。）
    expect(prompt, contains('UNTRUSTED_DATA source="compact:tool:read_file"'));
    expect(prompt, contains('/UNTRUSTED_DATA]'));
    expect(prompt, contains('compact:tool:read_file'));
    expect(prompt, contains('工具 read_file 的结果'));
  });

  test('(2) 命令类 toolTrace 不与 commands 块重复注入', () async {
    final client = _RecordingClient();
    final prompt = await _condense(client, [
      _msg(
        // toolTrace 里也有同一条 run_command（统一钩子会双写），但分类为
        // null，不得再以 compact:tool 通道注入一遍。
        [
          _trace(
            'run_command(flutter test)',
            _envelope('run_command:flutter test', 'TRACE_CMD_MARKER_9'),
          ),
        ],
        // commands 块：命令输出走 compact:command 通道。
        commands: [
          CommandRecord(
            command: 'flutter test',
            output: _envelope('run_command:flutter test', 'CMD_MARKER_7'),
            exitCode: 0,
          ),
        ],
      ),
    ]);
    expect(prompt, contains('CMD_MARKER_7'));
    expect(prompt, contains('compact:command:flutter test'));
    expect(prompt, isNot(contains('TRACE_CMD_MARKER_9')));
    expect(prompt, isNot(contains('compact:tool:run_command')));
    expect(prompt, isNot(contains('工具 run_command 的结果')));
  });

  test('(3) 单条超长输出取尾部、全局预算耗尽不抛且丢弃后续轨迹', () async {
    final client = _RecordingClient();
    // 单条 5000+ 字符：头部标记应被尾部截断丢弃，尾部标记保留。
    final longBody =
        'HEAD_MARKER_X '
        '${'x' * 5000} TAIL_MARKER_Y';
    // 8 条消息 × 每条 3 条 = 24 条观测轨迹，每条尾部约 400 rune；
    // 全局预算 6000 rune 只够约 15 条，靠后的唯一标记应被预算丢弃。
    final messages = <ChatMessage>[
      _msg([
        _trace(
          'read_file(big.dart)',
          _envelope('read_file:big.dart', longBody),
        ),
      ]),
      for (var mi = 0; mi < 8; mi++)
        _msg([
          for (var ti = 0; ti < 3; ti++)
            _trace(
              'search_text(q$mi-$ti)',
              _envelope('search_text:q', '${'r' * 480} MARK_${mi}_$ti'),
            ),
        ]),
    ];
    final prompt = await _condense(client, messages);
    // 单条尾部截断：头丢尾留。
    expect(prompt, isNot(contains('HEAD_MARKER_X')));
    expect(prompt, contains('TAIL_MARKER_Y'));
    // 预算：最早的轨迹保留，最后一条（第 8 条消息第 3 项 = 7_2）被丢弃。
    expect(prompt, contains('MARK_0_0'));
    expect(prompt, isNot(contains('MARK_7_2')));
    // 所有注入的观测结果都在围栏内（来源标签计数与正文标记一致即可，
    // 这里只断言 prompt 正常生成且含围栏，不依赖具体条数）。
    expect(prompt, contains('compact:tool:search_text'));
  });

  test('(4) 空 output / 纯空白轨迹跳过，不产生空围栏块', () async {
    final client = _RecordingClient();
    final prompt = await _condense(client, [
      _msg([
        _trace('read_file(empty.dart)', ''),
        _trace('list_files()', '   \n\t  '),
        _trace(
          'read_file(real.dart)',
          _envelope('read_file:real.dart', 'REAL_MARKER_1'),
        ),
      ]),
    ]);
    expect(prompt, contains('REAL_MARKER_1'));
    // 只有一条有效轨迹 → 只出现一次 compact:tool:read_file 来源标签。
    expect('compact:tool:read_file'.allMatches(prompt).length, 1);
    expect(prompt, isNot(contains('compact:tool:list_files')));
  });

  test('(5) 写文件类工具轨迹不进观测块（已由 files 块承载）', () async {
    final client = _RecordingClient();
    final prompt = await _condense(client, [
      ChatMessage(
        role: 'assistant',
        text: '',
        files: const ['lib/new.dart'],
        toolTrace: [
          _trace(
            'write_file(lib/new.dart)',
            _envelope('write_file:lib/new.dart', 'WRITE_BODY_SHOULD_NOT_DUMP'),
          ),
        ],
      ),
    ]);
    expect(prompt, contains('操作文件：lib/new.dart'));
    expect(prompt, isNot(contains('WRITE_BODY_SHOULD_NOT_DUMP')));
    expect(prompt, isNot(contains('compact:tool:write_file')));
  });
}
