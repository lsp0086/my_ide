// B2/B8 会话桶清理回归：
// 1) B2：E4 auto-test 回灌计数（库级 _autoTestLoopFeedbackBySession）随
//    dropSessionState 摘除——清 20+ 桶漏它即常驻泄漏/误判预算用尽；
// 2) B8：写串行 stall 桶（_writeStallBySession）随 dropSessionState 摘除，
//    且 stall 看门狗登记/摘除本身按 sessionId 键正常；
// 3) resetAutoTestLoopStateForTest 全清入口保留（与 dropSessionState 并存）。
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
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

AiProviderConfig _provider() => AiProviderConfig(
      id: 'test-provider',
      name: 'Test',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

AiModelOption _model() => AiModelOption(id: 'test-model');

/// 按调用序回放脚本的假客户端：done 事件自动补 terminated。
class _ScriptedClient extends AgentClient {
  _ScriptedClient(this.script) : super();

  final List<List<AgentStreamEvent>> script;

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
    final idx = _served++;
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

  int _served = 0;
}

AgentStreamEvent _writeCall(String id, String path, String content) =>
    AgentStreamEvent(
      toolCall: AgentToolCall(
        id: id,
        name: 'write_file',
        arguments: {'path': path, 'content': content},
      ),
    );

/// Flutter 项目 + 关联测试文件（E4 探测前提）。
Future<void> _seedFlutterProject(Directory dir) async {
  await Directory(p.join(dir.path, 'lib')).create(recursive: true);
  await Directory(p.join(dir.path, 'test')).create(recursive: true);
  await File(p.join(dir.path, 'pubspec.yaml')).writeAsString('name: demo\n');
  await File(p.join(dir.path, 'test', 'a_test.dart'))
      .writeAsString('void main() {}');
}

void main() {
  setUp(() {
    // write_file / run_command 显式 auto 规则：直落盘/直执行（与 E4/lint
    // 回归同口径）。
    SharedPreferences.setMockInitialValues({
      'agentAutoApprovalRules': jsonEncode([
        {'tool': 'write_file', 'pattern': '', 'action': 'auto', 'enabled': true},
        {'tool': 'run_command', 'pattern': '', 'action': 'auto', 'enabled': true},
      ]),
    });
    return SettingsStore.init();
  });

  tearDown(() {
    AgentAutoTestLoop.debugExecutorForTest = null;
    AgentAutoTestLoop.maxFeedbackPerTurn = 2;
  });

  test('B2 行为：auto-test 回灌计数随 dropSessionState 摘除', () async {
    final client = _ScriptedClient([
      [_writeCall('w1', 'lib/a.dart', 'v1'), AgentStreamEvent(done: true)],
      [_writeCall('w2', 'lib/a.dart', 'v2'), AgentStreamEvent(done: true)],
      [AgentStreamEvent(content: '完成', done: true)],
    ]);
    final dir = await Directory.systemTemp.createTemp('b2-autotest-');
    await _seedFlutterProject(dir);
    final chats = ChatStore();
    final cps = CheckpointStore();
    final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
    runner.loadSettings(SettingsStore.instance);
    await SettingsStore.instance.setBool('agent.autoTestLoop', true);
    await SettingsStore.instance.setString(
      'agent.autoTestGlobs',
      jsonEncode(['lib/**']),
    );
    addTearDown(() async {
      runner.resetAutoTestLoopStateForTest();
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
    AgentAutoTestLoop.debugExecutorForTest = (exe, args, cwd) async {
      expect(exe, 'flutter');
      return (1, 'Expected: true\n Actual: false');
    };
    await runner.run(
      sessionId: sid,
      userText: '改文件',
      provider: _provider(),
      model: _model(),
      rootPath: dir.path,
    );
    expect(runner.autoTestFeedbackCountForTest(sid), 2,
        reason: '前置：E4 回灌两次后计数桶有值');
    // B2：删会话后计数桶必须摘除（此前漏清即常驻泄漏）。
    await runner.dropSessionState(sid);
    expect(runner.autoTestFeedbackCountForTest(sid), 0,
        reason: 'B2：dropSessionState 须清 auto-test 回灌计数桶');
  });

  test('B2 源码口径：dropSessionState 清回灌计数桶且全清入口保留', () {
    final lifecycle =
        File('lib/ai/agent_runner_lifecycle.dart').readAsStringSync();
    expect(
      lifecycle.contains('_autoTestLoopFeedbackBySession.remove(sessionId)'),
      isTrue,
      reason: 'B2：dropSessionState 必须摘回灌计数桶',
    );
    // 全清测试入口保留（与 dropSessionState 并存，互不替代）。
    final postEdit =
        File('lib/ai/agent_runner_post_edit.dart').readAsStringSync();
    expect(postEdit.contains('void resetAutoTestLoopStateForTest()'), isTrue);
    expect(postEdit.contains('_autoTestLoopFeedbackBySession.clear()'), isTrue);
    // 库级顶层 Map 声明仍在（扩展不能声明实例字段的既有设计不变）。
    expect(
      postEdit.contains('final Map<String, (DateTime, int)> '
          '_autoTestLoopFeedbackBySession = {}'),
      isTrue,
    );
  });

  test('B8 行为：写 stall 桶按会话登记/摘除，dropSessionState 后无残留', () async {
    // 显式 ask：命令审批挂起 → 写工具看门狗（注入 30ms）
    // 登记 stall 且工具长期不返回。
    // 这是 stall 残留的真实场景，且不依赖真实进程执行。
    final client = _ScriptedClient([
      [
        AgentStreamEvent(
          toolCall: AgentToolCall(
            id: 'c1',
            name: 'run_command',
            arguments: {'command': 'flutter analyze'},
          ),
        ),
        AgentStreamEvent(done: true),
      ],
      [AgentStreamEvent(content: '命令结束', done: true)],
    ]);
    final dir = await Directory.systemTemp.createTemp('b8-stall-');
    final chats = ChatStore();
    final cps = CheckpointStore();
    final runner = AgentRunner(chats: chats, checkpoints: cps, client: client)
      ..approveCommand = ApprovalAction.ask
      ..writeToolWatchdogForTest = const Duration(milliseconds: 30);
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
    expect(runner.writeStallOfForTest(sid), isNull);
    final runFut = runner.run(
      sessionId: sid,
      userText: '跑命令',
      provider: _provider(),
      model: _model(),
      rootPath: dir.path,
    );
    // 等看门狗登记 stall（30ms 触发；审批挂起不返回，stall 一直留着）。
    var waited = 0;
    while (runner.writeStallOfForTest(sid) == null && waited < 100) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      waited++;
    }
    expect(runner.writeStallOfForTest(sid), 'run_command',
        reason: 'B8：写工具看门狗超时应登记 stall（按会话键）');
    // 取消会话：审批被拒、写工具返回 → finally 摘除 stall。
    runner.requestCancel(sessionId: sid);
    await runFut;
    expect(runner.writeStallOfForTest(sid), isNull,
        reason: '写工具返回后 finally 摘除 stall');
    // B8：run 收尾后再删会话，桶不得残留（此前全库无人摘）。
    await runner.dropSessionState(sid);
    expect(runner.writeStallOfForTest(sid), isNull,
        reason: 'B8：dropSessionState 后 stall 桶无残留');
  });

  test('B8 源码口径：dropSessionState 清写 stall 桶', () {
    final lifecycle =
        File('lib/ai/agent_runner_lifecycle.dart').readAsStringSync();
    expect(
      lifecycle.contains('_writeStallBySession.remove(sessionId)'),
      isTrue,
      reason: 'B8：dropSessionState 必须摘写 stall 桶',
    );
  });
}