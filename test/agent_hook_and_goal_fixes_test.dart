// 生命周期 hook 超时可观测性与 Goal mode 入参守卫回归：
// 1) hook 超时 kill 后摘要非空（排空窗保证 stdout/stderr 尾段不截空）；
// 2) maxRounds<1 返回结构化错误报告，不误报"最大轮数停止"。
// 测试不写轮次标签（迭代规则），按能力命名。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_goal_mode.dart';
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
  _ScriptedClient() : super();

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
    // turnStart hook abortOnFail 超时即取消本轮：模型请求不应发出。
    yield AgentStreamEvent(content: '不应到达', done: true, terminated: true);
  }
}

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

  group('hook超时摘要可观测', () {
    test('超时kill后stdout摘要非空', () async {
      AppLogger.instance.clearForTest();
      final dir = await Directory.systemTemp.createTemp('hook-drain-');
      Directory('${dir.path}/scripts').createSync(recursive: true);
      Directory('${dir.path}/.my_ide').createSync(recursive: true);
      // 先产出输出再挂死：超时 kill 后摘要必须保留已产出内容。
      await _writeScript(
        '${dir.path}/scripts/hang-echo.sh',
        'echo HOOK-DRAIN-MARKER-stdout\necho HOOK-DRAIN-MARKER-stderr 1>&2\nsleep 30',
      );
      File('${dir.path}/.my_ide/hooks.json').writeAsString(jsonEncode({
        'lifecycle': {
          'turnStart': {
            'command': 'scripts/hang-echo.sh',
            'timeoutSeconds': 1,
            'abortOnFail': true,
          },
        },
      }));
      final client = _ScriptedClient();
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
      // hook 首次执行弹审批：轮询放行。
      for (var i = 0; i < 600 && !turnDone; i++) {
        if (runner.approvals.pendingApproval != null) {
          runner.approvals.resolveApproval(true);
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await fut.timeout(const Duration(seconds: 30));
      // 超时路径确实走了：本轮被 hook abort 取消，模型请求未发出。
      expect(client.requests, isEmpty,
          reason: 'abortOnFail 超时取消本轮，模型请求不得发出');
      final last = chats.sessionById(sid)!.messages.last;
      expect(last.stopReason, '生命周期Hook中止');
      // 摘要可观测：stdout/stderr 尾段不因 kill 后立即 cancel 截空。
      final logged = AppLogger.instance.recent
          .where((e) => e.message.contains('Hook 脚本执行结果'))
          .map((e) => e.message)
          .join('\n');
      expect(logged, contains('HOOK-DRAIN-MARKER-stdout'),
          reason: '超时摘要必须含已产出的 stdout 内容');
      expect(logged, contains('HOOK-DRAIN-MARKER-stderr'),
          reason: '超时摘要必须含已产出的 stderr 内容');
    });
  });

  group('Goal mode入参守卫', () {
    test('maxRounds=0返回结构化错误且不执行任何轮次', () async {
      var roundCalls = 0;
      var verifyCalls = 0;
      final controller = GoalModeController(
        spec: const GoalSpec(
          goal: '让测试变绿',
          verifyCommand: 'flutter test',
          maxRounds: 0,
        ),
        hooks: GoalModeHooks(
          runRound: (_) async {
            roundCalls++;
            return '不应执行';
          },
          runVerify: (_) async {
            verifyCalls++;
            return const GoalVerifyResult(exitCode: 0, output: 'ok');
          },
        ),
      );
      final report = await controller.drive();
      expect(report.reason, GoalStopReason.error,
          reason: 'maxRounds<1 是配置错误，须返回 error 而非误导性的 maxRounds');
      expect(report.roundsRun, 0);
      expect(roundCalls, 0, reason: '未执行任何轮次');
      expect(verifyCalls, 0, reason: '未执行任何验证');
      expect(report.traces, hasLength(1));
      expect(report.traces.first.output, contains('maxRounds'));
      expect(report.traces.first.output, contains('未执行任何轮次'));
      // 渲染文本为执行异常口径，不再出现"最大轮数停止（0 轮）"。
      final text = report.render();
      expect(text, contains('执行异常停止'));
      expect(text, isNot(contains('最大轮数停止')));
    });
  });
}
