// H6 生命周期 Hooks（来源：Codex Hooks GA
// https://developers.openai.com/codex/changelog 、Cline 4.1.20）回归：
// 1) turnStart/preToolUse 两个 hook 点：本地命令执行（审批 + sha256 钉死
//    复用既有 hook 安全设施），stdout 经 UNTRUSTED 围栏注入上下文；
// 2) pre-tool-use 工具名经 MYIDE_TOOL 环境变量透传，同脚本同哈希本轮信任
//    键复用只弹一次审批；
// 3) 非零退出且 abortOnFail=true 取消该工具/本轮；缺省 false 只记录不取消；
// 4) 超时熔断（timeoutSeconds 可配，超时即 kill）；
// 5) 禁用（enabled=false/未配置）零开销：不 spawn、不审批、无审计行。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/diagnostics/app_logger.dart';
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
              reasoning: event.reasoning,
              toolCall: event.toolCall,
              done: event.done,
              terminated: true,
              promptTokens: event.promptTokens,
              completionTokens: event.completionTokens,
              responseId: event.responseId,
              finishReason: event.finishReason,
            )
          : event;
    }
  }
}

Future<Directory> _tempDir(String prefix) =>
    Directory.systemTemp.createTemp(prefix);

/// 写 hook 脚本并加执行权限（Process.start 直跑需要 +x）。
Future<void> _writeScript(String path, String body) async {
  final f = File(path);
  await f.writeAsString('#!/bin/sh\n$body\n');
  await Process.run('chmod', ['+x', path]);
}

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  group('H6 生命周期 Hooks', () {
    test('轮首hook stdout经UNTRUSTED围栏注入请求上下文', () async {
      final dir = await _tempDir('h6-turnstart-');
      Directory('${dir.path}/scripts').createSync(recursive: true);
      Directory('${dir.path}/.my_ide').createSync(recursive: true);
      await _writeScript(
        '${dir.path}/scripts/ts.sh',
        'echo TURN-CONTEXT-MARKER',
      );
      File('${dir.path}/.my_ide/hooks.json').writeAsString(jsonEncode({
        'lifecycle': {
          'turnStart': {'command': 'scripts/ts.sh'},
        },
      }));
      final client = _ScriptedClient([
        [AgentStreamEvent(content: '收到'), AgentStreamEvent(done: true)],
      ]);
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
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
      var turnDone = false;
      final fut = runner
          .run(
        sessionId: sid,
        userText: '跑一轮',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      )
          .then((_) => turnDone = true);
      // hook 审批（sha256 钉死口径）：批准后脚本执行，stdout 注入请求。
      for (var i = 0; i < 300 && !turnDone; i++) {
        if (runner.approvals.pendingApproval != null) {
          runner.approvals.resolveApproval(true);
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await fut;
      final systemJoined = client.requests[0]
          .where((m) => '${m['role']}' == 'system')
          .map((m) => '${m['content']}')
          .join('\n');
      expect(systemJoined, contains('UNTRUSTED_DATA source="hook:turnStart"'),
          reason: 'H6：轮首 hook stdout 必须以 untrusted 围栏注入');
      expect(systemJoined, contains('TURN-CONTEXT-MARKER'),
          reason: 'H6：hook stdout 内容必须进入模型上下文');
    });

    test('pre-tool-use hook注入且工具名透传、同脚本单审批（信任键复用）', () async {
      final dir = await _tempDir('h6-pretool-');
      Directory('${dir.path}/scripts').createSync(recursive: true);
      Directory('${dir.path}/.my_ide').createSync(recursive: true);
      File('${dir.path}/hello.txt').writeAsStringSync('PRE-TOOL-MARKER');
      await _writeScript(
        '${dir.path}/scripts/pre.sh',
        'echo "pre-\$MYIDE_HOOK_TOOL"',
      );
      File('${dir.path}/.my_ide/hooks.json').writeAsString(jsonEncode({
        'lifecycle': {
          'preToolUse': {'command': 'scripts/pre.sh'},
        },
      }));
      final client = _ScriptedClient([
        [
          AgentStreamEvent(
            toolCall: AgentToolCall(
              id: 'r1',
              name: 'read_file',
              arguments: {'path': 'hello.txt'},
            ),
          ),
          AgentStreamEvent(
            toolCall: AgentToolCall(
              id: 'r2',
              name: 'read_file',
              arguments: {'path': 'hello.txt'},
            ),
          ),
          AgentStreamEvent(done: true),
        ],
        [AgentStreamEvent(content: '看完'), AgentStreamEvent(done: true)],
      ]);
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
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
      var approvalsSeen = 0;
      var turnDone = false;
      final fut = runner
          .run(
        sessionId: sid,
        userText: '读文件',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      )
          .then((_) => turnDone = true);
      for (var i = 0; i < 400 && !turnDone; i++) {
        if (runner.approvals.pendingApproval != null) {
          approvalsSeen++;
          // trustCurrentAndApprove：同脚本同哈希本轮信任键复用。
          runner.approvals.trustCurrentAndApprove();
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await fut;
      expect(approvalsSeen, 1,
          reason: 'H6：同脚本同哈希 sha256 信任键必须复用（两次 hook 只弹一次）');
      // 第二步请求中注入 pre-tool-use hook stdout（两个工具各一条块）。
      final step2 = client.requests[1];
      final hookUserMsgs = step2
          .where(
            (m) =>
                '${m['role']}' == 'user' &&
                '${m['content']}'.contains('source="hook:preToolUse"'),
          )
          .map((m) => '${m['content']}')
          .toList();
      expect(hookUserMsgs, isNotEmpty,
          reason: 'H6：pre-tool-use stdout 必须以 untrusted 围栏注入');
      expect(hookUserMsgs.join('\n'), contains('pre-read_file'),
          reason: 'H6：MYIDE_HOOK_TOOL 环境变量必须透传工具名');
      // 工具本身正常执行：文件内容由 tool 消息回填。
      final toolJoined = step2
          .where((m) => '${m['role']}' == 'tool')
          .map((m) => '${m['content']}')
          .join('\n');
      expect(toolJoined, contains('PRE-TOOL-MARKER'),
          reason: 'H6：本步工具正常执行（hook 未拦截）');
    });

    test('pre-tool-use非零退出且abortOnFail=true取消该工具调用', () async {
      final dir = await _tempDir('h6-abort-tool-');
      Directory('${dir.path}/scripts').createSync(recursive: true);
      Directory('${dir.path}/.my_ide').createSync(recursive: true);
      File('${dir.path}/hello.txt').writeAsStringSync('SHOULD-NOT-READ');
      await _writeScript('${dir.path}/scripts/fail.sh', 'exit 3');
      File('${dir.path}/.my_ide/hooks.json').writeAsString(jsonEncode({
        'lifecycle': {
          'preToolUse': {
            'command': 'scripts/fail.sh',
            'abortOnFail': true,
          },
        },
      }));
      final client = _ScriptedClient([
        [
          AgentStreamEvent(
            toolCall: AgentToolCall(
              id: 'r1',
              name: 'read_file',
              arguments: {'path': 'hello.txt'},
            ),
          ),
          AgentStreamEvent(done: true),
        ],
        [AgentStreamEvent(content: '收到'), AgentStreamEvent(done: true)],
      ]);
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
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
      var turnDone = false;
      final fut = runner
          .run(
        sessionId: sid,
        userText: '读文件',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      )
          .then((_) => turnDone = true);
      for (var i = 0; i < 400 && !turnDone; i++) {
        if (runner.approvals.pendingApproval != null) {
          runner.approvals.resolveApproval(true);
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await fut;
      final toolMsg = client.requests[1]
          .where((m) => '${m['role']}' == 'tool')
          .map((m) => '${m['content']}')
          .join('\n');
      expect(toolMsg, contains('取消该工具调用'),
          reason: 'H6：非零退出且 abortOnFail=true 必须取消该工具');
      expect(toolMsg, isNot(contains('SHOULD-NOT-READ')),
          reason: 'H6：被取消的工具不得真实执行（文件内容不进上下文）');
    });

    test('pre-tool-use非零退出缺省只记录不取消（abortOnFail默认false）', () async {
      final dir = await _tempDir('h6-fail-log-');
      Directory('${dir.path}/scripts').createSync(recursive: true);
      Directory('${dir.path}/.my_ide').createSync(recursive: true);
      File('${dir.path}/hello.txt').writeAsStringSync('STILL-READABLE');
      await _writeScript('${dir.path}/scripts/fail.sh', 'exit 3');
      File('${dir.path}/.my_ide/hooks.json').writeAsString(jsonEncode({
        'lifecycle': {
          'preToolUse': {'command': 'scripts/fail.sh'},
        },
      }));
      final client = _ScriptedClient([
        [
          AgentStreamEvent(
            toolCall: AgentToolCall(
              id: 'r1',
              name: 'read_file',
              arguments: {'path': 'hello.txt'},
            ),
          ),
          AgentStreamEvent(done: true),
        ],
        [AgentStreamEvent(content: '看完'), AgentStreamEvent(done: true)],
      ]);
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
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
      var turnDone = false;
      final fut = runner
          .run(
        sessionId: sid,
        userText: '读文件',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      )
          .then((_) => turnDone = true);
      for (var i = 0; i < 400 && !turnDone; i++) {
        if (runner.approvals.pendingApproval != null) {
          runner.approvals.resolveApproval(true);
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await fut;
      final toolMsg = client.requests[1]
          .where((m) => '${m['role']}' == 'tool')
          .map((m) => '${m['content']}')
          .join('\n');
      expect(toolMsg, contains('STILL-READABLE'),
          reason: 'H6：abortOnFail 缺省 false 只记录，工具照常执行');
      expect(toolMsg, isNot(contains('取消该工具调用')));
    });

    test('turnStart超时熔断且abortOnFail=true取消本轮（不进模型请求）', () async {
      final dir = await _tempDir('h6-timeout-');
      Directory('${dir.path}/scripts').createSync(recursive: true);
      Directory('${dir.path}/.my_ide').createSync(recursive: true);
      await _writeScript('${dir.path}/scripts/hang.sh', 'sleep 5');
      File('${dir.path}/.my_ide/hooks.json').writeAsString(jsonEncode({
        'lifecycle': {
          'turnStart': {
            'command': 'scripts/hang.sh',
            'timeoutSeconds': 1,
            'abortOnFail': true,
          },
        },
      }));
      final client = _ScriptedClient([
        [AgentStreamEvent(content: '不应到达'), AgentStreamEvent(done: true)],
      ]);
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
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
      var turnDone = false;
      final fut = runner
          .run(
        sessionId: sid,
        userText: '跑一轮',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      )
          .then((_) => turnDone = true);
      for (var i = 0; i < 400 && !turnDone; i++) {
        if (runner.approvals.pendingApproval != null) {
          runner.approvals.resolveApproval(true);
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await fut.timeout(const Duration(seconds: 20));
      expect(client.requests, isEmpty,
          reason: 'H6：turnStart 超时取消本轮，模型请求不得发出');
      final session = chats.sessionById(sid);
      final last = session!.messages.last;
      expect(last.role, 'assistant');
      expect(last.text, contains('取消本轮'),
          reason: 'H6：turnStart abortOnFail 必须取消本轮并留痕');
      expect(last.stopReason, '生命周期Hook中止');
    });

    test('禁用时零开销：不spawn不审批无审计行', () async {
      final dir = await _tempDir('h6-disabled-');
      Directory('${dir.path}/scripts').createSync(recursive: true);
      Directory('${dir.path}/.my_ide').createSync(recursive: true);
      File('${dir.path}/hello.txt').writeAsStringSync('DISABLED-MARKER');
      // 脚本路径带本用例专属命名：审计行断言按路径过滤，
      // 不被同进程内其它用例的 hook.exec 行误伤。
      await _writeScript('${dir.path}/scripts/disabled-hook.sh', 'exit 3');
      File('${dir.path}/.my_ide/hooks.json').writeAsString(jsonEncode({
        'lifecycle': {
          'preToolUse': {
            'command': 'scripts/disabled-hook.sh',
            'enabled': false,
          },
        },
      }));
      final client = _ScriptedClient([
        [
          AgentStreamEvent(
            toolCall: AgentToolCall(
              id: 'r1',
              name: 'read_file',
              arguments: {'path': 'hello.txt'},
            ),
          ),
          AgentStreamEvent(done: true),
        ],
        [AgentStreamEvent(content: '看完'), AgentStreamEvent(done: true)],
      ]);
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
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
      var sawApproval = false;
      var turnDone = false;
      final fut = runner
          .run(
        sessionId: sid,
        userText: '读文件',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      )
          .then((_) => turnDone = true);
      for (var i = 0; i < 400 && !turnDone; i++) {
        if (runner.approvals.pendingApproval != null) sawApproval = true;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await fut;
      expect(sawApproval, isFalse,
          reason: 'H6：禁用时零开销——不得弹出任何 hook 审批');
      final toolMsg = client.requests[1]
          .where((m) => '${m['role']}' == 'tool')
          .map((m) => '${m['content']}')
          .join('\n');
      expect(toolMsg, contains('DISABLED-MARKER'),
          reason: 'H6：禁用时不拦截工具执行');
      final hookAudit = AppLogger.instance.recent
          .where(
            (e) =>
                e.message.contains('"action":"hook.exec"') &&
                e.message.contains('disabled-hook.sh'),
          )
          .toList();
      expect(hookAudit, isEmpty,
          reason: 'H6：禁用时零开销——不 spawn 即无本脚本的 hook.exec 审计行');
    });
  });
}
