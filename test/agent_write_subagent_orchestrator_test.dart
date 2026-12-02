// B1 写能力子 Agent + Orchestrator 编排回归：
// write 模式归一、写档 schema 供给面（写工具在/命令不在）、
// 写工具经守卫链执行（不旁路本地落盘）、research 只读底线不变、
// 派生恒审批（源码口径）。测试不写轮次标签（迭代规则），按能力命名。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_tool_schemas.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/subagent_runtime.dart';
import 'package:shared_preferences/shared_preferences.dart';

AiProviderConfig _provider() => AiProviderConfig(
      id: 'p1',
      name: 'P1',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

AiModelOption _model() => AiModelOption(id: 'm1');

/// 单步脚本假客户端：回放事件后正常终止。
class _ScriptClient extends AgentClient {
  _ScriptClient(this.script);

  final List<List<AgentStreamEvent>> script;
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
    toolsPerRequest.add(
      [
        for (final t in tools ?? const [])
          '${(t['function'] as Map<String, dynamic>?)?['name'] ?? ''}',
      ],
    );
    final idx = toolsPerRequest.length - 1;
    if (idx >= script.length) return;
    for (final event in script[idx]) {
      yield event.done && !event.terminated
          ? AgentStreamEvent(
              content: event.content,
              toolCall: event.toolCall,
              done: true,
              terminated: true,
            )
          : event;
    }
  }
}

AgentStreamEvent _writeCall() => AgentStreamEvent(
      toolCall: AgentToolCall(
        id: 'call-w1',
        name: 'write_file',
        arguments: {'path': 'out-b1.txt', 'content': 'written-by-sub'},
      ),
    );

AgentStreamEvent _done([String text = '完成']) => AgentStreamEvent(
      content: text,
      done: true,
      terminated: true,
    );

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
  });

  group('B1 写档模式归一与 schema 供给面', () {
    test('normalizeSubagentModeForTest：write 归一为写档，缺省仍 research', () {
      expect(SubagentRuntime.normalizeSubagentModeForTest('write', ''), 'write');
      expect(
        SubagentRuntime.normalizeSubagentModeForTest('WRITE ', ''),
        'write',
        reason: '大小写/空白容错',
      );
      expect(
        SubagentRuntime.normalizeSubagentModeForTest('', ''),
        'research',
        reason: '缺省仍是只读调研，行为与旧版一致',
      );
      expect(
        SubagentRuntime.normalizeSubagentModeForTest('architect', ''),
        'architect',
      );
    });

    test('writeSubagent schema：含文件写工具，不含命令/终端/浏览器写', () {
      final names = AgentToolSchemas.writeSubagent()
          .map((t) => '${(t['function'] as Map)['name']}')
          .toSet();
      expect(names, containsAll(['write_file', 'edit_file', 'apply_patch']));
      for (final forbidden in [
        'run_command',
        'terminal_write',
        'terminal_create',
        'browser_click',
        'computer_click',
        'spawn_subagent',
      ]) {
        expect(names.contains(forbidden), isFalse, reason: forbidden);
      }
    });

    test('write 模式请求体 tools 含写工具；research 不含', () async {
      final dir = await Directory.systemTemp.createTemp('b1-schema-');
      try {
        final scripted = _ScriptClient([[_done()]]);
        final runtime = SubagentRuntime(
          client: scripted,
          maxSteps: 2,
          timeoutSeconds: 30,
        );
        await runtime.run(
          task: '写文件子任务',
          files: const [],
          provider: _provider(),
          model: _model(),
          rootPath: dir.path,
          mode: 'write',
        );
        expect(scripted.toolsPerRequest.first, contains('write_file'));
        expect(scripted.toolsPerRequest.first, contains('read_file'));

        final scripted2 = _ScriptClient([[_done()]]);
        final runtime2 = SubagentRuntime(
          client: scripted2,
          maxSteps: 2,
          timeoutSeconds: 30,
        );
        await runtime2.run(
          task: '只读子任务',
          files: const [],
          provider: _provider(),
          model: _model(),
          rootPath: dir.path,
        );
        expect(scripted2.toolsPerRequest.first, isNot(contains('write_file')));
      } finally {
        dir.deleteSync(recursive: true);
      }
    });
  });

  group('B1 写档执行通道', () {
    test('write 模式：写工具经守卫链执行，不旁路本地落盘', () async {
      final dir = await Directory.systemTemp.createTemp('b1-guard-');
      try {
        final scripted = _ScriptClient([
          [_writeCall(), _done()],
        ]);
        final runtime = SubagentRuntime(
          client: scripted,
          maxSteps: 3,
          timeoutSeconds: 30,
        );
        final guarded = <Map<String, dynamic>>[];
        final r = await runtime.run(
          task: '写文件子任务',
          files: const [],
          provider: _provider(),
          model: _model(),
          rootPath: dir.path,
          mode: 'write',
          guardedExecute: (tool, args) async {
            guarded.add({'tool': tool, ...args});
            return AgentToolResult(ok: true, output: 'guard-ok');
          },
        );
        expect(r.ok, isTrue);
        expect(guarded, hasLength(1), reason: '写工具应恰好走一次守卫链');
        expect(guarded.first['tool'], 'write_file');
        expect(guarded.first['path'], 'out-b1.txt');
        // 守卫链 stub 未真写：本地无文件证明未旁路本地 tools.execute。
        expect(
          File('${dir.path}/out-b1.txt').existsSync(),
          isFalse,
          reason: '写操作必须经守卫链，不得旁路直落本地',
        );
      } finally {
        dir.deleteSync(recursive: true);
      }
    });

    test('write 模式守卫拒绝（null 返回）：回填占位续轮不炸', () async {
      final dir = await Directory.systemTemp.createTemp('b1-deny-');
      try {
        final scripted = _ScriptClient([
          [_writeCall(), _done('已按拒绝口径收尾')],
        ]);
        final runtime = SubagentRuntime(
          client: scripted,
          maxSteps: 3,
          timeoutSeconds: 30,
        );
        final r = await runtime.run(
          task: '写文件子任务',
          files: const [],
          provider: _provider(),
          model: _model(),
          rootPath: dir.path,
          mode: 'write',
          guardedExecute: (tool, args) async => null,
        );
        expect(r.ok, isTrue, reason: '拒绝按占位续轮，不炸父循环');
      } finally {
        dir.deleteSync(recursive: true);
      }
    });

    test('research 底线不变：write_file 被只读门拒绝（无守卫通道）', () async {
      final dir = await Directory.systemTemp.createTemp('b1-ro-');
      try {
        final scripted = _ScriptClient([
          [_writeCall(), _done()],
        ]);
        final runtime = SubagentRuntime(
          client: scripted,
          maxSteps: 3,
          timeoutSeconds: 30,
        );
        final r = await runtime.run(
          task: '只读子任务',
          files: const [],
          provider: _provider(),
          model: _model(),
          rootPath: dir.path,
        );
        expect(r.ok, isTrue);
        expect(
          File('${dir.path}/out-b1.txt').existsSync(),
          isFalse,
          reason: 'research 模式写工具不得落盘',
        );
      } finally {
        dir.deleteSync(recursive: true);
      }
    });

    test('写档派生恒走委派级审批（源码口径）', () {
      final src = File('lib/ai/tool_registry_exec_agent.dart').readAsStringSync();
      expect(src.contains('isWriteSpawn'), isTrue);
      expect(
        src.contains('if (isWriteSpawn || !subagentExemptApproval)'),
        isTrue,
        reason: '写档派生不受委派豁免开关覆盖，恒走审批',
      );
      expect(
        src.contains('派生写档子 Agent'),
        isTrue,
        reason: '审批弹窗应明确写档语义',
      );
    });

    test('spawn_subagent schema 声明 write 模式与编排建议（源码口径）', () {
      final src =
          File('lib/ai/agent_tool_schemas_core.dart').readAsStringSync();
      expect(src.contains("'write'"), isTrue, reason: 'mode 枚举应含 write');
      expect(src.contains('编排建议'), isTrue, reason: 'orchestrator 拆解指引应入 schema');
    });
  });
}
