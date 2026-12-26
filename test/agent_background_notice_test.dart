// B5 后台任务回归：run_in_background 参数别名、poll_task 等待语义、
// 完成通知一次性送达（输出不丢不重）、轮首注入接线（源码口径）。
// 真实 /bin/sh 进程验证（与 command_process_manager_test 同 harness，
// Windows 无 /bin/sh 跳过）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/ai/command_process_manager.dart';

void main() {
  late Directory workspace;
  late CommandProcessManager manager;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('b5-bg-notice-');
    manager = CommandProcessManager();
  });

  tearDown(() async {
    await manager.dispose();
    if (await workspace.exists()) {
      await workspace.delete(recursive: true);
    }
  });

  AgentTools buildTools() =>
      AgentTools(rootPath: workspace.path, processManager: manager);

  test('run_in_background 别名与 background 等价：立即返回 taskId', () async {
    if (Platform.isWindows) {
      // ignore: avoid_print
      print('SKIP: Windows 无 /bin/sh 跳过');
      return;
    }
    final tools = buildTools();
    final r = await tools.executeCommand(
      {'command': 'echo b5-alias-ok', 'run_in_background': true, 'timeout': 15},
      sessionId: 'b5-alias',
      allowShell: true,
    );
    expect(r.ok, isTrue);
    expect(r.output, contains('已后台启动 bg-'));
    expect(r.output, contains('poll_task'));
    await tools.disposeBackgroundTasks(sessionId: 'b5-alias');
  });

  test('poll_task wait=true 阻塞至任务结束后返回输出与退出码', () async {
    if (Platform.isWindows) {
      // ignore: avoid_print
      print('SKIP: Windows 无 /bin/sh 跳过');
      return;
    }
    final tools = buildTools();
    final start = await tools.executeCommand(
      {
        'command': 'sleep 1; echo b5-wait-done',
        'background': true,
        'timeout': 15,
      },
      sessionId: 'b5-wait',
      allowShell: true,
    );
    expect(start.ok, isTrue);
    final taskId = RegExp('bg-\\d+-\\d+').firstMatch(start.output)!.group(0)!;
    final polled = await tools.execute('poll_task', {
      'taskId': taskId,
      'wait': true,
      'waitSeconds': 10,
    }, sessionId: 'b5-wait');
    expect(polled.ok, isTrue);
    expect(polled.output, contains('b5-wait-done'));
    expect(polled.output, contains('已退出 exit=0'));
    await tools.disposeBackgroundTasks(sessionId: 'b5-wait');
  });

  test('完成通知一次性送达：含输出不丢，二次取为 null，poll 不重发', () async {
    if (Platform.isWindows) {
      // ignore: avoid_print
      print('SKIP: Windows 无 /bin/sh 跳过');
      return;
    }
    final tools = buildTools();
    final start = await tools.executeCommand(
      {'command': 'echo b5-notice-payload', 'background': true, 'timeout': 15},
      sessionId: 'b5-notice',
      allowShell: true,
    );
    expect(start.ok, isTrue);
    // 等任务自然结束（不 poll，保持输出未送达）。
    for (var i = 0; i < 40; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final probe = tools.takeBackgroundNotice(sessionId: 'b5-notice');
      if (probe != null) {
        // 第一次取走即送达：摘要含退出码与输出。
        expect(probe, contains('已完成（exit=0）'));
        expect(probe, contains('b5-notice-payload'));
        break;
      }
    }
    // 二次取为 null（幂等闩）：不重复注入。
    expect(tools.takeBackgroundNotice(sessionId: 'b5-notice'), isNull);
    await tools.disposeBackgroundTasks(sessionId: 'b5-notice');
  });

  test('完成通知与 poll 输出不重不丢：通知送达的行 poll 不再重发', () async {
    if (Platform.isWindows) {
      // ignore: avoid_print
      print('SKIP: Windows 无 /bin/sh 跳过');
      return;
    }
    final tools = buildTools();
    final start = await tools.executeCommand(
      {'command': 'echo b5-dedupe-line', 'background': true, 'timeout': 15},
      sessionId: 'b5-dedupe',
      allowShell: true,
    );
    final taskId = RegExp('bg-\\d+-\\d+').firstMatch(start.output)!.group(0)!;
    for (var i = 0; i < 40; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      if (tools.takeBackgroundNotice(sessionId: 'b5-dedupe') != null) break;
    }
    final polled = await tools.execute('poll_task', {
      'taskId': taskId,
      'tail': 50,
    }, sessionId: 'b5-dedupe');
    expect(polled.output, contains('暂无新增输出'));
    await tools.disposeBackgroundTasks(sessionId: 'b5-dedupe');
  });

  test('完成通知截断 60 行：游标只推进已展示行，剩余行 poll 可取', () async {
    if (Platform.isWindows) {
      // ignore: avoid_print
      print('SKIP: Windows 无 /bin/sh 跳过');
      return;
    }
    final tools = buildTools();
    final start = await tools.executeCommand(
      {
        'command': 'for i in \$(seq 1 100); do echo line-\$i; done',
        'background': true,
        'timeout': 15,
      },
      sessionId: 'a1-notice-truncate',
      allowShell: true,
    );
    expect(start.ok, isTrue);
    final taskId = RegExp('bg-\\d+-\\d+').firstMatch(start.output)!.group(0)!;
    String? notice;
    for (var i = 0; i < 40; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      notice = tools.takeBackgroundNotice(sessionId: 'a1-notice-truncate');
      if (notice != null) break;
    }
    expect(notice, isNotNull);
    expect(notice, contains('line-60'));
    expect(notice, contains('其余 40 行用 poll_task 查看'));
    final polled = await tools.execute('poll_task', {
      'taskId': taskId,
      'tail': 200,
    }, sessionId: 'a1-notice-truncate');
    expect(polled.ok, isTrue);
    expect(polled.output, contains('line-61'));
    expect(polled.output, contains('line-100'));
    expect(polled.output, isNot(contains('line-60')));
    await tools.disposeBackgroundTasks(sessionId: 'a1-notice-truncate');
  });

  test('进程退出竞态：wait 排空尾部输出，最后一行不丢', () async {
    if (Platform.isWindows) {
      // ignore: avoid_print
      print('SKIP: Windows 无 /bin/sh 跳过');
      return;
    }
    final tools = buildTools();
    final start = await tools.executeCommand(
      {
        'command':
            'for i in \$(seq 1 500); do echo bulk-\$i; done; echo TAIL-MARKER',
        'background': true,
        'timeout': 15,
      },
      sessionId: 'a2-exit-drain',
      allowShell: true,
    );
    expect(start.ok, isTrue);
    final taskId = RegExp('bg-\\d+-\\d+').firstMatch(start.output)!.group(0)!;
    final chunks = <String>[];
    for (var i = 0; i < 5; i++) {
      final polled = await tools.execute('poll_task', {
        'taskId': taskId,
        'wait': i == 0,
        'waitSeconds': 10,
        'tail': 200,
      }, sessionId: 'a2-exit-drain');
      expect(polled.ok, isTrue);
      chunks.add(polled.output);
      if (RegExp(r'(^|\n)TAIL-MARKER(\n|$)').hasMatch(polled.output)) break;
    }
    final all = chunks.join('\n');
    expect(RegExp(r'(^|\n)TAIL-MARKER(\n|$)').hasMatch(all), isTrue);
    expect(all, contains('bulk-500'));
    await tools.disposeBackgroundTasks(sessionId: 'a2-exit-drain');
  });

  test('schema 声明 run_in_background 别名与 wait 参数（源码口径）', () {
    final src = File('lib/ai/agent_tool_schemas_exec.dart').readAsStringSync();
    expect(
      src.contains("'run_in_background'"),
      isTrue,
      reason: 'run_command schema 应声明 run_in_background 别名',
    );
    expect(src.contains("'wait'"), isTrue, reason: 'poll_task schema 应声明 wait');
    expect(
      src.contains("'waitSeconds'"),
      isTrue,
      reason: 'poll_task schema 应声明 waitSeconds',
    );
  });

  test('轮首注入完成通知（turn-prep 接线，源码口径）', () {
    final src = File('lib/ai/agent_runner_turn_prep.dart').readAsStringSync();
    expect(
      src.contains('takeBackgroundNotice'),
      isTrue,
      reason: '_loadTurnInputs 应取走后台任务完成通知',
    );
    expect(
      src.contains("source: 'background-tasks'"),
      isTrue,
      reason: '通知正文应按外部数据口径包 UNTRUSTED 围栏',
    );
  });

  test('前台超时仍终止进程树（安全语义不被 B5 改写，源码口径）', () {
    final src = File('lib/ai/agent_tools_terminal.dart').readAsStringSync();
    expect(
      src.contains("throw TimeoutException('命令执行超时"),
      isTrue,
      reason: '前台超时保持终止语义：超时不转后台，防逃逸子进程存活',
    );
  });
}
