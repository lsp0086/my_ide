// E4 编辑后自动 lint→test 回灌循环回归（opt-in，默认关零行为变化）：
// 1) glob 命中 + 假测试命令失败 → 失败输出围栏化回灌当轮，且 ≤2 次/轮；
// 2) 关闭（开关缺省 false）时不触发；
// 3) glob/关联测试候选纯函数；生产路径复用 PostEditGate 有界执行（源码口径）。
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
    // write_file 显式 auto 规则：直落盘（与 B1 lint loop 回归同口径）。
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
    return SettingsStore.init();
  });

  tearDown(() {
    AgentAutoTestLoop.debugExecutorForTest = null;
    AgentAutoTestLoop.maxFeedbackPerTurn = 2;
  });

  group('E4 glob/候选纯函数', () {
    test('globMatchForTest：** 跨段、* 段内、? 单字符、大小写原样', () {
      expect(AgentAutoTestLoop.globMatchForTest('lib/**', 'lib/foo.dart'),
          isTrue);
      expect(
          AgentAutoTestLoop.globMatchForTest(
              'lib/**/x.dart', 'lib/a/b/x.dart'),
          isTrue);
      expect(
          AgentAutoTestLoop.globMatchForTest('lib/*.dart', 'lib/a/b.dart'),
          isFalse,
          reason: '* 不跨段');
      expect(AgentAutoTestLoop.globMatchForTest('lib/*.dart', 'lib/a.dart'),
          isTrue);
      expect(
          AgentAutoTestLoop.globMatchForTest('test/?_test.dart',
              'test/a_test.dart'),
          isTrue);
      expect(AgentAutoTestLoop.globMatchForTest('lib/**', 'web/main.ts'),
          isFalse);
    });

    test('relatedTestCandidateForTest：lib 镜像 test/_test、test 文件即自身',
        () {
      expect(
          AgentAutoTestLoop.relatedTestCandidateForTest('lib/foo.dart'),
          'test/foo_test.dart');
      expect(
          AgentAutoTestLoop.relatedTestCandidateForTest(
              'lib/a/b.dart'),
          'test/a/b_test.dart');
      expect(
          AgentAutoTestLoop.relatedTestCandidateForTest(
              'test/foo_test.dart'),
          'test/foo_test.dart');
      expect(
          AgentAutoTestLoop.relatedTestCandidateForTest('web/main.ts'),
          isNull);
    });
  });

  group('E4 回灌循环', () {
    test('glob 命中+假测试命令失败：围栏化回灌当轮，且 ≤2 次/轮', () async {
      final client = _ScriptedClient([
        // 步1：写 lib/a.dart → 触发关联测试失败回灌 1。
        [_writeCall('w1', 'lib/a.dart', 'v1'), AgentStreamEvent(done: true)],
        // 步2：再写 → 回灌 2（预算打满）。
        [_writeCall('w2', 'lib/a.dart', 'v2'), AgentStreamEvent(done: true)],
        // 步3：再写 → 预算耗尽不再回灌不再执行测试。
        [_writeCall('w3', 'lib/a.dart', 'v3'), AgentStreamEvent(done: true)],
        // 步4：终答。
        [AgentStreamEvent(content: '完成', done: true)],
      ]);
      final dir = await _tempDir('e4-loop-');
      // Flutter 项目 + 关联测试文件存在（探测前提）。
      await Directory(p.join(dir.path, 'lib')).create(recursive: true);
      await Directory(p.join(dir.path, 'test')).create(recursive: true);
      await File(p.join(dir.path, 'pubspec.yaml'))
          .writeAsString('name: demo\n');
      await File(p.join(dir.path, 'test', 'a_test.dart'))
          .writeAsString('void main() {}');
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
      var testRuns = 0;
      AgentAutoTestLoop.debugExecutorForTest =
          (exe, args, cwd) async {
        testRuns++;
        expect(exe, 'flutter');
        expect(args, ['test', 'test/a_test.dart'],
            reason: 'E4：只跑关联测试文件，不跑全量');
        return (1, 'Expected: true\n Actual: false');
      };
      await runner.run(
        sessionId: sid,
        userText: '改文件',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      // 回灌上限：测试只自动执行 2 次（第 3 次写后预算耗尽不再执行）。
      expect(testRuns, 2, reason: 'E4：回灌次数上限 2 次/轮');
      expect(runner.autoTestFeedbackCountForTest(sid), 2);
      // 回灌内容：围栏化（UNTRUSTED_DATA source）进下一步请求。
      final step2Joined = client.requests[1]
          .where((m) => '${m['role']}' == 'user')
          .map((m) => '${m['content']}')
          .join('\n');
      expect(step2Joined, contains('UNTRUSTED_DATA source="auto-test-loop:'),
          reason: 'E4：失败输出必须经 UNTRUSTED 围栏回灌');
      expect(step2Joined, contains('【自动测试回灌】'));
      expect(step2Joined, contains('flutter test test/a_test.dart'));
      expect(step2Joined, contains('Actual: false'));
      // 步2 请求（第二次回灌后）不再新增（累计仍 2 条回灌块）。
      final step4UserBlocks = client.requests[3]
          .where((m) =>
              '${m['role']}' == 'user' &&
              '${m['content']}'.contains('【自动测试回灌】'))
          .length;
      expect(step4UserBlocks, 2,
          reason: 'E4：终答请求里累计回灌块恰为 2（预算内）');
    });

    test('关闭（默认）时不触发：不执行测试、不回灌', () async {
      final client = _ScriptedClient([
        [
          _writeCall('w1', 'lib/a.dart', 'v1'),
          AgentStreamEvent(content: '已写入', done: true),
        ],
      ]);
      final dir = await _tempDir('e4-off-');
      await Directory(p.join(dir.path, 'lib')).create(recursive: true);
      await Directory(p.join(dir.path, 'test')).create(recursive: true);
      await File(p.join(dir.path, 'pubspec.yaml'))
          .writeAsString('name: demo\n');
      await File(p.join(dir.path, 'test', 'a_test.dart'))
          .writeAsString('void main() {}');
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      runner.loadSettings(SettingsStore.instance);
      // agent.autoTestLoop 缺省 false（零行为变化）。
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
      var testRuns = 0;
      AgentAutoTestLoop.debugExecutorForTest = (exe, args, cwd) async {
        testRuns++;
        return (1, 'should not run');
      };
      await runner.run(
        sessionId: sid,
        userText: '改文件',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      expect(testRuns, 0, reason: 'E4：开关关闭零行为变化');
      for (final req in client.requests) {
        expect('${req.last['content']}', isNot(contains('【自动测试回灌】')),
            reason: 'E4：关闭时不回灌');
      }
    });

    test('glob 未命中不触发；生产执行复用 PostEditGate 有界执行（源码口径）',
        () async {
      final client = _ScriptedClient([
        [
          _writeCall('w1', 'web/main.ts', 'v1'),
          AgentStreamEvent(content: '已写入', done: true),
        ],
      ]);
      final dir = await _tempDir('e4-miss-');
      await Directory(p.join(dir.path, 'web')).create(recursive: true);
      await File(p.join(dir.path, 'pubspec.yaml'))
          .writeAsString('name: demo\n');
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
      var testRuns = 0;
      AgentAutoTestLoop.debugExecutorForTest = (exe, args, cwd) async {
        testRuns++;
        return (1, 'should not run');
      };
      await runner.run(
        sessionId: sid,
        userText: '改文件',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      expect(testRuns, 0, reason: 'E4：glob 未命中不触发');
      // 生产路径源码口径：命令经 PostEditGate.run（120s 有界 + 整树追杀）。
      final src =
          File('lib/ai/agent_runner_post_edit.dart').readAsStringSync();
      expect(src.contains('PostEditGate().run('), isTrue,
          reason: 'E4：生产执行必须复用 PostEditGate 有界执行');
      expect(src.contains('SettingsStore.maybeInstance'), isTrue,
          reason: 'E4：设置读取用 maybeInstance 兜底 null=关');
    });
  });
}
