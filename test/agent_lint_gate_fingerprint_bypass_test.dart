// B7 lint 自检指纹旁路回归：
// Runner 自身的校验命令每轮回灌重跑是同一条命令，计进重复调用指纹后
// fpCount≥5 即向结果注入"检测到重复调用"——把系统自检误报成模型卡壳。
// 修复：lint 门禁走 _executeToolWithGuards 的 skipRepeatFingerprint 旁路
// （与 _refreshStaleReads 的 executeApprovedRead 不 bump 先例同口径）。
// 注：本环境 registry 的 run_command 真实执行会挂起（既有环境问题，与本次
// 改动无关），行为用例按仓库惯例走 debugLintExecutorForTest 钩子驱动回灌
// 循环；旁路的生产接线以源码口径锁定（钩子本身即绕过 _executeToolWithGuards，
// 与旁路目标一致：系统自检不计模型指纹）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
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

/// 按调用序回放脚本的假客户端：记录每次请求收到的 messages 供断言。
class _ScriptedClient extends AgentClient {
  _ScriptedClient(this.script) : super();

  final List<List<AgentStreamEvent>> script;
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

AgentStreamEvent _writeCall(String id, String path, String content) =>
    AgentStreamEvent(
      toolCall: AgentToolCall(
        id: id,
        name: 'write_file',
        arguments: {'path': path, 'content': content},
      ),
    );

/// 每个 run 的脚本：写盘步 + 收尾步 + 若干纯文本步（回注修复轮只回文本，
/// 每轮末校验重跑同一条命令；脚本耗尽即收尾，不会挂起）。
List<List<AgentStreamEvent>> _oneRunScript() => [
      [_writeCall('w0', 'a.txt', 'v0'), AgentStreamEvent(done: true)],
      [AgentStreamEvent(content: '已修', done: true)],
      for (var i = 0; i < 6; i++)
        [AgentStreamEvent(content: '继续修 $i', done: true)],
    ];

void main() {
  setUp(() {
    // write_file 显式 auto 规则：直落盘（与 lint 回归同口径）。
    SharedPreferences.setMockInitialValues({
      'agentAutoApprovalRules': jsonEncode([
        {'tool': 'write_file', 'pattern': '', 'action': 'auto', 'enabled': true},
      ]),
    });
    return SettingsStore.init();
  });

  tearDown(() {
    AgentRunner.debugLintExecutorForTest = null;
  });

  test('B7 连续同命令 lint 重跑 ≥6 次不出现重复调用提示', () async {
    // 同一会话连续 4 个 run：每个 run 内"写盘 → 校验失败 → 回注修复轮 →
    // 再校验"，累计同命令校验 ≥6 次。指纹桶按会话跨 run 累积（仅删会话
    // 才清）——旧实现下同命令 fpCount 达 5 即向结果注入"检测到重复调用"。
    final script = <List<AgentStreamEvent>>[];
    for (var i = 0; i < 2; i++) {
      script.addAll(_oneRunScript());
    }
    final client = _ScriptedClient(script);
    final dir = await Directory.systemTemp.createTemp('b7-lint-fp-');
    final chats = ChatStore();
    final cps = CheckpointStore();
    final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
    runner.loadSettings(SettingsStore.instance);
    runner.agentAutoLint = true;
    // 同一条命令每轮回灌重跑（钩子返回失败，触发回注）。
    runner.agentLintCommand = 'flutter analyze';
    runner.agentLintMaxRetries = 5;
    addTearDown(() async {
      try {
        runner.requestCancel();
      } catch (_) {}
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
    var lintRuns = 0;
    AgentRunner.debugLintExecutorForTest = (command, rootPath) async {
      lintRuns++;
      return (1, 'error: still broken');
    };
    for (var i = 0; i < 2; i++) {
      await runner.run(
        sessionId: sid,
        userText: '写文件 $i',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
    }
    expect(lintRuns, greaterThanOrEqualTo(6),
        reason: '前置：同命令校验至少重跑 6 次（≥指纹阈值 5）');
    // 回注轮的用户消息携带校验失败输出——若自检被计成模型复读，这里会
    // 出现"检测到重复调用"提示。
    final injected = client.requests
        .map((req) => '${req.last['content']}')
        .where((c) => c.contains('【自动校验】'))
        .toList();
    expect(injected.length, greaterThanOrEqualTo(5),
        reason: '前置：同命令校验至少回注 5 次（≥指纹阈值 5）');
    for (final text in injected) {
      expect(text, isNot(contains('检测到重复调用')),
          reason: 'B7：系统自检的重复执行不得触发重复调用提示');
    }
  });

  test('B7 源码口径：lint 走不 bump 旁路且执行链不变', () {
    final lint = File('lib/ai/agent_runner_lint_gate.dart').readAsStringSync();
    expect(lint.contains('skipRepeatFingerprint: true'), isTrue,
        reason: 'B7：lint 自检必须走不 bump 指纹旁路');
    // 执行链仍走 run_command 同一守卫链（既有回归口径不被破坏）。
    expect(
      lint.contains("_executeToolWithGuards(\n        toolName: 'run_command'"),
      isTrue,
      reason: 'B7：旁路只跳过指纹计数，命令执行链不变',
    );
    final readonly =
        File('lib/ai/agent_runner_readonly_exec.dart').readAsStringSync();
    expect(readonly.contains('bool skipRepeatFingerprint = false,'), isTrue,
        reason: 'B7：_executeToolWithGuards 提供不 bump 通道');
    // 第6轮教训：dart format 重排三元为多行——改正则只认结构。
    expect(
      RegExp(r'final fpCount =\s*skipRepeatFingerprint\s*\?\s*0\s*:\s*'
              r'_bumpToolCallFingerprint\(sessionId, fp\)')
          .hasMatch(readonly),
      isTrue,
      reason: 'B7：旁路开启时不得 bump 指纹',
    );
  });
}