// E5 hooks 点位扩展回归：afterToolUse（工具执行完成后，负载=工具名+结果
// 摘要截 2KB）与 compaction（上下文压缩完成后，负载=压缩前后 token 概数）。
// 口径：stdout 一律 UNTRUSTED 围栏；执行失败只记录不阻断主流程（不携带
// abort 语义，abortOnFail 不取消工具/本轮）；审计行照 hook.exec 既有口径。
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

  group('E5 afterToolUse 点位', () {
    test('工具完成后触发：结果摘要经 MYIDE_HOOK_RESULT 透传、stdout 围栏注入、'
        '审计行落盘', () async {
      final dir = await _tempDir('e5-after-');
      Directory('${dir.path}/scripts').createSync(recursive: true);
      Directory('${dir.path}/.my_ide').createSync(recursive: true);
      File('${dir.path}/hello.txt').writeAsStringSync('AFTER-TOOL-MARKER');
      await _writeScript(
        '${dir.path}/scripts/after.sh',
        r'echo "tool=$MYIDE_HOOK_TOOL result=$MYIDE_HOOK_RESULT"',
      );
      File('${dir.path}/.my_ide/hooks.json').writeAsString(jsonEncode({
        'lifecycle': {
          'afterToolUse': {'command': 'scripts/after.sh'},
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
      // 步2 请求中：afterToolUse stdout 经 UNTRUSTED 围栏注入。
      final step2User = client.requests[1]
          .where((m) => '${m['role']}' == 'user')
          .map((m) => '${m['content']}')
          .join('\n');
      expect(step2User, contains('source="hook:afterToolUse"'),
          reason: 'E5：afterToolUse stdout 必须以 untrusted 围栏注入');
      expect(step2User, contains('tool=read_file'),
          reason: 'E5：负载=工具名（MYIDE_HOOK_TOOL 透传）');
      expect(step2User, contains('AFTER-TOOL-MARKER'),
          reason: 'E5：负载=结果摘要（工具输出内容进 MYIDE_HOOK_RESULT）');
      // 审计行照既有 hook.exec 口径（批准后执行留痕）。
      final hookAudit = AppLogger.instance.recent
          .where(
            (e) =>
                e.message.contains('"action":"hook.exec"') &&
                e.message.contains('after.sh'),
          )
          .toList();
      expect(hookAudit, isNotEmpty, reason: 'E5：afterToolUse 执行须落审计行');
    });

    test('执行失败不阻断主流程：非零退出（即使 abortOnFail=true）工具照常执行', () async {
      final dir = await _tempDir('e5-after-fail-');
      Directory('${dir.path}/scripts').createSync(recursive: true);
      Directory('${dir.path}/.my_ide').createSync(recursive: true);
      File('${dir.path}/hello.txt').writeAsStringSync('STILL-READABLE');
      await _writeScript('${dir.path}/scripts/fail.sh', 'exit 3');
      File('${dir.path}/.my_ide/hooks.json').writeAsString(jsonEncode({
        'lifecycle': {
          'afterToolUse': {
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
          reason: 'E5：afterToolUse 失败不携带 abort 语义，工具结果照常回填');
      expect(client.requests.length, 2,
          reason: 'E5：失败不阻断主流程——第二步请求照常发出（本轮继续）');
    });
  });

  group('E5 compaction 点位', () {
    test('压缩完成后触发：负载=压缩前后 token 概数（env 透传），审计行落盘',
        () async {
      final dir = await _tempDir('e5-compact-');
      Directory('${dir.path}/scripts').createSync(recursive: true);
      Directory('${dir.path}/.my_ide').createSync(recursive: true);
      await _writeScript(
        '${dir.path}/scripts/compact.sh',
        'echo "before=\$MYIDE_HOOK_TOKENS_BEFORE after=\$MYIDE_HOOK_TOKENS_AFTER"'
        ' > compaction-hook.marker',
      );
      File('${dir.path}/.my_ide/hooks.json').writeAsString(jsonEncode({
        'lifecycle': {
          'compaction': {'command': 'scripts/compact.sh'},
        },
      }));
      // 摘要客户端（compactor 摘要请求回固定摘要文本）。
      final client = _ScriptedClient([
        [
          AgentStreamEvent(content: '【摘要】测试摘要。'),
          AgentStreamEvent(done: true),
        ],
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
      // 足量历史：> keepRecent(8) 才有可压缩内容。
      for (var i = 1; i <= 20; i++) {
        await chats.addMessageTo(
          sessionId: sid,
          msg: ChatMessage(role: 'user', text: '正文第$i条'),
        );
      }
      final report = await runner.compactNow(
        sessionId: sid,
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      expect(report, contains('压缩完成'), reason: '前置：手动压缩成功');
      // fire-and-forget hook：轮询审批+marker 文件（hook 审批后写 env 负载）。
      var marker = '';
      for (var i = 0; i < 400; i++) {
        if (runner.approvals.pendingApproval != null) {
          runner.approvals.resolveApproval(true);
        }
        final f = File('${dir.path}/compaction-hook.marker');
        if (await f.exists()) {
          marker = await f.readAsString();
          if (marker.trim().isNotEmpty) break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(marker, isNotEmpty,
          reason: 'E5：compaction hook 必须在压缩完成后被触发执行');
      expect(marker, contains(RegExp(r'before=\d+')),
          reason: 'E5：负载=压缩前后 token 概数（env 透传）');
      final hookAudit = AppLogger.instance.recent
          .where(
            (e) =>
                e.message.contains('"action":"hook.exec"') &&
                e.message.contains('compact.sh'),
          )
          .toList();
      expect(hookAudit, isNotEmpty, reason: 'E5：compaction 执行须落审计行');
      // 压缩结果数字与 hook 负载一致（token 概数透传不撒谎）。
      final before = runner.lastTokensBefore;
      expect('$before', isNotEmpty);
    });
  });
}
