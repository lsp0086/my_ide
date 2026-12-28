// B1 编辑后 lint/test 自动校验闭环回归：
// 注入失败命令→回注重试→成功路径；连续失败达上限转人工；配置未设不执行。
// 测试不写轮次标签（迭代规则），按能力命名。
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

Future<Directory> _tempDir(String prefix) =>
    Directory.systemTemp.createTemp(prefix);

/// 按调用序回放脚本的假客户端：done 自动补 terminated。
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

void main() {
  setUp(() {
    // write_file 显式 auto 规则：直落盘（与 writeback 回归同口径），
    // 避免审批挂起导致 touched 为空、lint gate 不触发。
    SharedPreferences.setMockInitialValues({
      'agentAutoApprovalRules': jsonEncode([
        {
          'tool': 'write_file',
          'pattern': '',
          'action': 'auto',
          'enabled': true,
        },
      ]),
    });
    // run() 轮首 SkillManager.ensureLoaded 会读 SettingsStore，未初始化即崩。
    return SettingsStore.init();
  });

  tearDown(() {
    AgentRunner.debugLintExecutorForTest = null;
  });

  group('B1 写后自动校验闭环', () {
    test('失败→回注重试→成功路径：修复轮后校验通过即收尾', () async {
      final client = _ScriptedClient([
        // 首次 run 步1：写 a.txt（触发写后校验）。
        [
          _writeCall('w1', 'a.txt', 'v1'),
          AgentStreamEvent(done: true),
        ],
        // 首次 run 步2：写后收尾文本。
        [
          AgentStreamEvent(content: '已写入', done: true),
        ],
        // 回注重试轮：模型回复修复完成（无工具）→ 校验通过收尾。
        [
          AgentStreamEvent(content: '已修复 lint 失败项', done: true),
        ],
      ]);
      final dir = await _tempDir('b1-ok-');
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      runner.loadSettings(SettingsStore.instance);
      runner.agentAutoLint = true;
      runner.agentLintCommand = 'flutter analyze';
      runner.agentLintMaxRetries = 2;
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
      var lintRuns = 0;
      final results = <(int, String)>[(1, 'error: line 42'), (0, 'No issues')];
      AgentRunner.debugLintExecutorForTest = (command, rootPath) async {
        lintRuns++;
        return results[(lintRuns - 1).clamp(0, results.length - 1)];
      };
      await runner.run(
        sessionId: sid,
        userText: '写文件',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      // 三次模型请求：初始写轮（工具步+收尾步）+ 失败回注重试轮；
      // 第二次校验通过不再回注。
      expect(client.requests.length, 3,
          reason: '失败回注一轮 + 校验通过后不再发起新轮');
      // 回注轮的 user 消息携带失败输出。
      expect('${client.requests[2].last['content']}', contains('自动校验'));
      expect('${client.requests[2].last['content']}', contains('line 42'));
      expect(lintRuns, 2, reason: '第二次校验通过（exit 0）计数清零不再重试');
      // SYS-NUDGE：回注轮是 Runner 自己生成的提示（文本里带
      // `flutter analyze`），不得被完成证据闸门当成本轮用户明确要求。
      // 校验走 debugLintExecutorForTest 旁路执行、不经 run_command 留轨迹，
      // 若闸门误判就会续跑两次并给终答追加“未验证”警告——此处锁定既没有
      // 第 4 次请求，也没有警告尾巴。
      final reply = chats.active!.messages.last.text;
      expect(
        reply,
        isNot(contains('系统未检测到本轮')),
        reason: '系统回注轮不该触发完成证据闸门（自问自答空转）',
      );
    });

    test('连续失败达上限转人工：不再自动回注', () async {
      final client = _ScriptedClient([
        // 首次 run：写 a.txt（步1 工具 + 步2 收尾）。
        [
          _writeCall('w1', 'a.txt', 'v1'),
          AgentStreamEvent(done: true),
        ],
        [
          AgentStreamEvent(content: '已写入', done: true),
        ],
        // 回注重试轮：模型再次写（步1 工具 + 步2 收尾）→ 校验仍失败 → 转人工。
        [
          _writeCall('w2', 'a.txt', 'v2'),
          AgentStreamEvent(done: true),
        ],
        [
          AgentStreamEvent(content: '再修', done: true),
        ],
      ]);
      final dir = await _tempDir('b1-escalate-');
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      runner.loadSettings(SettingsStore.instance);
      runner.agentAutoLint = true;
      runner.agentLintCommand = 'flutter analyze';
      runner.agentLintMaxRetries = 1;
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
      var lintRuns = 0;
      AgentRunner.debugLintExecutorForTest = (command, rootPath) async {
        lintRuns++;
        return (1, 'error: still broken');
      };
      await runner.run(
        sessionId: sid,
        userText: '写文件',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      // 三次模型请求（初始写轮两步 + 一次回注重试轮）后达上限：不再回注。
      expect(client.requests.length, 4,
          reason: '达上限后不再自动回注修复轮');
      expect(lintRuns, 2, reason: '校验共跑两次（初始 + 回注轮），随后转人工');
      // 转人工提示落为 assistant 消息。
      final last = chats.sessionById(sid)!.messages.last;
      expect(last.role, 'assistant');
      expect(last.text, contains('转人工'));
      expect(last.text, contains('连续 2 次'));
    });

    test('配置未设（开关关）：不执行校验不回注', () async {
      final client = _ScriptedClient([
        [
          _writeCall('w1', 'a.txt', 'v1'),
          AgentStreamEvent(content: '已写入', done: true),
        ],
      ]);
      final dir = await _tempDir('b1-off-');
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      runner.loadSettings(SettingsStore.instance);
      // agentAutoLint/agentAutoTest 均默认关。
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
      var lintRuns = 0;
      AgentRunner.debugLintExecutorForTest = (command, rootPath) async {
        lintRuns++;
        return (1, 'should not run');
      };
      await runner.run(
        sessionId: sid,
        userText: '写文件',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      expect(lintRuns, 0, reason: '配置未设不执行校验');
      // 无回注轮：任何一次模型请求都不得携带自动校验回注文案。
      for (final req in client.requests) {
        expect('${req.last['content']}', isNot(contains('【自动校验】')),
            reason: '配置未设不回注校验追问');
      }
    });

    test('本轮无写盘不执行校验', () async {
      final client = _ScriptedClient([
        [AgentStreamEvent(content: '只读回复', done: true)],
      ]);
      final dir = await _tempDir('b1-readonly-');
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      runner.loadSettings(SettingsStore.instance);
      runner.agentAutoLint = true;
      runner.agentLintCommand = 'flutter analyze';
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
      var lintRuns = 0;
      AgentRunner.debugLintExecutorForTest = (command, rootPath) async {
        lintRuns++;
        return (1, 'should not run');
      };
      await runner.run(
        sessionId: sid,
        userText: '只读问题',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      expect(lintRuns, 0, reason: '本轮无写盘不执行校验');
    });

    test('生产执行走 run_command 同一链（源码口径）', () {
      final src = File('lib/ai/agent_runner_lint_gate.dart').readAsStringSync();
      expect(src.contains("_executeToolWithGuards(\n        toolName: 'run_command'"),
          isTrue,
          reason: '校验命令必须走 run_command 同一执行链（三档沙箱+审批语义）');
    });
  });
}
