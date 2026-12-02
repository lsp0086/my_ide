// E3 具名 subagent 的 per-agent 权限与模型覆盖回归：
// 1) 模板 front-matter `permission: write: deny` 解析为写工具 deny 清单、
//    `model:` 解析为角色默认模型（缺省字段行为不变）；
// 2) Runtime 侧：deny 生效于工具注册层（写工具不进请求 schema）与执行
//    门禁层（写工具调用直接返回被拒结果，与审批 deny 同口径——不经守卫
//    链、不弹审批）；请求模型用覆盖值。
// 3) spawn 链路接线（源码口径：registry→runner→runtime 透传）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_templates.dart';
import 'package:my_ide/ai/agent_tool_schemas.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/subagent_runtime.dart';
import 'package:path/path.dart' as p;

AiProviderConfig _provider() => AiProviderConfig(
      id: 'test-provider',
      name: 'Test',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

/// 按调用序回放脚本的假客户端：记录每次请求的 model.id 与 tools 名单。
class _ScriptedClient extends AgentClient {
  _ScriptedClient(this.script) : super();

  final List<List<AgentStreamEvent>> script;
  final List<String> modelIds = [];
  final List<Set<String>> toolNamesPerRequest = [];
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
    modelIds.add(model.id);
    toolNamesPerRequest.add({
      for (final t in tools ?? const <Map<String, dynamic>>[])
        '${(t['function'] as Map<String, dynamic>?)?['name'] ?? ''}',
    });
    requests.add([for (final m in messages) Map<String, dynamic>.from(m)]);
    final idx = requests.length - 1;
    if (idx >= script.length) return;
    for (final event in script[idx]) {
      yield event;
    }
  }
}

void main() {
  late Directory workspace;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('e3-perm-');
  });

  tearDown(() async {
    if (await workspace.exists()) {
      await workspace.delete(recursive: true);
    }
  });

  Future<AgentRoleTemplate> writeExploreTemplate() async {
    final dir = Directory(p.join(workspace.path, '.my_ide', 'agents'));
    await dir.create(recursive: true);
    await File(p.join(dir.path, 'explore.md')).writeAsString('''
---
name: explore
description: 只读探索
permission:
  write: deny
model: fast-model-x
---

你是只读探索员，不写文件。
''');
    final list = await AgentTemplateManager().discover(workspace.path);
    expect(list, hasLength(1));
    return list.first;
  }

  test('E3 模板解析：permission write deny 展开写工具全集、model 覆盖值',
      () async {
    final tpl = await writeExploreTemplate();
    expect(tpl.deniedTools, isNotNull);
    // write 类展开：全部写档子代理写工具被拒。
    for (final w in AgentToolSchemas.writeSubagentNames) {
      expect(tpl.deniedTools, contains(w), reason: 'write 类 deny 须含 $w');
    }
    expect(tpl.deniedTools, isNot(contains('read_file')),
        reason: 'deny 只收紧写面，只读工具不受影响');
    // 模型覆盖值解析。
    expect(tpl.model, 'fast-model-x');
  });

  test('E3 缺省字段行为不变：无 permission/model 的模板 deniedTools 为 null',
      () async {
    final dir = Directory(p.join(workspace.path, '.my_ide', 'agents'));
    await dir.create(recursive: true);
    await File(p.join(dir.path, 'plain.md')).writeAsString(
      '---\nname: plain\ndescription: 无权限段\n---\n正文\n',
    );
    final list = await AgentTemplateManager().discover(workspace.path);
    expect(list, hasLength(1));
    expect(list.first.deniedTools, isNull);
    expect(list.first.model, isNull);
  });

  test('E3 Runtime：deny 生效于注册层（写工具不进 schema）与门禁层'
      '（写调用直接被拒、不经守卫链），请求模型用覆盖值', () async {
    final tpl = await writeExploreTemplate();
    final client = _ScriptedClient([
      [
        // 幻觉直呼被拒写工具（schema 已滤除，门禁层兜底）。
        AgentStreamEvent(
          toolCall: AgentToolCall(
            id: 'w1',
            name: 'write_file',
            arguments: {'path': 'x.txt', 'content': 'evil'},
          ),
        ),
        AgentStreamEvent(done: true),
      ],
      [AgentStreamEvent(content: '只读结论'), AgentStreamEvent(done: true)],
    ]);
    final runtime = SubagentRuntime(
      client: client,
      maxSteps: 2,
      ownerSessionId: 'sess-e3-deny',
    );
    var guardCalls = 0;
    try {
      final result = await runtime.run(
        task: '探索并写文件',
        files: const [],
        provider: _provider(),
        // E3：模板 model 覆盖值作为子代理请求模型（调用方未显式传 model
        // 时以模板为准——与 registry 侧 effectiveModelId 同源）。
        model: AiModelOption(id: tpl.model!),
        rootPath: workspace.path,
        mode: 'write',
        guardedExecute: (toolName, args) async {
          guardCalls++;
          return AgentToolResult(ok: true, output: '不应到达');
        },
        deniedTools: tpl.deniedTools,
      );
      expect(result.ok, isTrue);
      // 注册层：写工具不进请求 schema（模型不可见）。
      expect(client.toolNamesPerRequest.first, isNot(contains('write_file')));
      expect(client.toolNamesPerRequest.first, contains('read_file'));
      // 门禁层：写调用直接被拒，不经守卫链（guardCalls==0=与审批 deny
      // 同口径，未送审未执行）。
      expect(guardCalls, 0, reason: '被拒写工具不得进入守卫链/审批');
      final toolMsg = client.requests[1]
          .where((m) => '${m['role']}' == 'tool')
          .map((m) => '${m['content']}')
          .join('\n');
      expect(toolMsg, contains('permission 拒绝'));
      expect(toolMsg, contains('write_file'));
      // 请求模型用覆盖值。
      expect(client.modelIds, everyElement('fast-model-x'),
          reason: 'E3：子代理请求模型必须使用模板 model 覆盖值');
    } finally {
      runtime.dispose();
    }
  });

  test('E3 spawn 链路接线（源码口径）：registry 透传 deniedTools 与模板 model',
      () async {
    final registrySrc =
        File('lib/ai/tool_registry_exec_agent.dart').readAsStringSync();
    expect(registrySrc.contains('deniedTools: effectiveDeniedTools'), isTrue,
        reason: 'E3：spawn 必须把模板 permission deny 清单透传给 Runner');
    expect(registrySrc.contains('effectiveModelId = tpl.model!'), isTrue,
        reason: 'E3：模板 model 覆盖进子代理请求构造');
    final runnerSrc =
        File('lib/ai/agent_runner_subagents.dart').readAsStringSync();
    expect(runnerSrc.contains('deniedTools: deniedTools'), isTrue,
        reason: 'E3：Runner 必须把 deny 清单透传给 SubagentRuntime（同步+异步）');
  });
}
