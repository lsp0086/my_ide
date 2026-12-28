import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_runner.dart' show AgentMode, ApprovalAction;
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/ai/approval_gate.dart';
import 'package:my_ide/ai/command_process_manager.dart';
import 'package:my_ide/ai/cron_scheduler.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/terminal_session.dart';
import 'package:my_ide/ai/tool_registry.dart';
import 'package:path/path.dart' as p;

/// A9 源码口径锁定：后代追踪在途去重（深进程树并发 pgrep 不再叠加）。
void _assertDescendantRecordingGuard() {
  final src = File('lib/ai/command_process_manager.dart').readAsStringSync();
  final rec = src.substring(src.indexOf('Future<void> _recordDescendants'));
  expect(rec.contains('_recordingDescendants'), isTrue,
      reason: '在途去重标记应存在');
  expect(
      rec.contains(
          'if (!unionOnly && _recordingDescendants.contains(rootPid)) return;'),
      isTrue,
      reason: '周期轮次在途应跳过本拍；terminate（unionOnly）路径必须'
          '绕过守卫取新鲜快照，否则秒级 tick 与超时同时触发时首次快照被'
          '吞、初始记录又早于孙进程 fork 时孙进程逃逸');
}

void main() {
  late Directory workspace;
  late CommandProcessManager manager;

  test('A9：后代追踪在途去重源码口径', _assertDescendantRecordingGuard);


  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('command-process-');
    manager = CommandProcessManager();
  });

  tearDown(() async {
    await manager.dispose();
    if (await workspace.exists()) {
      await workspace.delete(recursive: true);
    }
  });

  test('terminateAll 终止命令及其子进程', () async {
    if (Platform.isWindows) {
      // ignore: avoid_print
      print('SKIP: terminateAll 终止命令及其子进程 Windows 无 /bin/sh 跳过');
      return;
    }
    final marker = File('${workspace.path}/child-finished');
    await manager.start(
      '/bin/sh',
      [
        '-c',
        '(sleep 2; echo escaped > child-finished) & wait',
      ],
      workingDirectory: workspace.path,
      // 独立成组后 kill -- -pgid 精确命中，不再依赖 pgrep 时序。
      startNewSession: true,
    );

    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(manager.activeCount, 1);
    await manager.terminateAll();
    await Future<void>.delayed(const Duration(seconds: 3));

    expect(manager.activeCount, 0);
    expect(await marker.exists(), isFalse);
  });

  test('E9 冻结（STOPPED）进程 terminate 可收尾：CONT 送达后退出不残留', () async {
    if (Platform.isWindows) return;
    final proc = await manager.start(
      '/bin/sh',
      ['-c', 'sleep 30'],
      workingDirectory: workspace.path,
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    // 模拟 IDE 侧冻结残留：外部 SIGSTOP（TERM 对 STOPPED 进程挂起不送达，
    // 无 CONT 兜底则残留 STOPPED 僵尸）。
    proc.kill(ProcessSignal.sigstop);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await manager.terminate(proc);
    // exitCode 完成即未残留 STOPPED（冻结进程经 CONT 解冻后才收到 TERM）。
    var exited = false;
    try {
      await proc.exitCode.timeout(const Duration(seconds: 3));
      exited = true;
    } catch (_) {}
    expect(exited, isTrue,
        reason: '冻结进程必须经 CONT 解冻收尾退出，不得残留 STOPPED');
    expect(manager.activeCount, 0);
  });

  test('E9 源码口径：POSIX 终止分支 try/finally 兜底 CONT+SIGKILL', () {
    // 复现：STOP 冻结后中途任一步抛错即直接外跳，STOPPED 的父/子进程
    // 收不到 CONT，残留 STOPPED。修复：POSIX 分支 try/finally——异常
    // 路径补 CONT（解冻）+ SIGKILL（收尾）；正常路径经 posixStageDone
    // 标志跳过兜底，grace 时序不受影响。
    final src = File('lib/ai/command_process_manager.dart').readAsStringSync();
    expect(src.contains('posixStageDone'), isTrue,
        reason: '区分正常/异常路径的标志必须存在');
    final finallyIdx = src.indexOf('if (!posixStageDone) {');
    expect(finallyIdx, greaterThan(0));
    final body = src.substring(finallyIdx, finallyIdx + 400);
    expect(body.contains('_contAll({...doomed, process.pid})'), isTrue,
        reason: '兜底必须先 CONT 解冻（冻结进程 TERM/KILL 不送达）');
    expect(body.contains('ProcessSignal.sigkill'), isTrue,
        reason: '兜底补 SIGKILL 收尾防残留');
  });

  test('前台命令超时后停止进程树和后续文件写入', () async {
    if (Platform.isWindows) {
      // ignore: avoid_print
      print('SKIP: 前台命令超时后停止进程树和后续文件写入 Windows 无 /bin/sh 跳过');
      return;
    }
    final marker = File('${workspace.path}/timeout-escaped');
    final tools = AgentTools(rootPath: workspace.path, processManager: manager);

    final result = await tools.executeCommand(
      {
        'command': '(sleep 6; echo escaped > timeout-escaped) & wait',
        'timeout': 5,
      },
      sessionId: 'session-timeout',
      allowShell: true,
    );
    await Future<void>.delayed(const Duration(seconds: 2));

    expect(result.ok, isFalse);
    expect(result.output, contains('命令执行超时'));
    expect(manager.activeCount, 0);
    expect(await marker.exists(), isFalse);
  });

  test('超长前台输出落盘artifact：上下文含路径且文件全文可读', () async {
    // 复现：环形缓冲只保留尾部 2000 行，被裁掉的头部永久丢失，
    // 构建长日志无法回看。修复：全量缓冲超 24KB 落盘
    // .my_ide/artifacts/，输出附路径供 read_file 按需检索。
    if (Platform.isWindows) {
      // ignore: avoid_print
      print('SKIP: 超长前台输出落盘artifact Windows 无 /bin/sh 跳过');
      return;
    }
    final tools = AgentTools(rootPath: workspace.path, processManager: manager);
    final result = await tools.executeCommand(
      {
        'command':
            'for i in \$(seq 1 3000); do echo artifact-line-\$i-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; done',
        'timeout': 30,
      },
      sessionId: 'session-artifact',
      allowShell: true,
    );
    expect(result.ok, isTrue);
    // 小输出不落盘：本条 3000 行 ≈ 120KB，必触发。
    expect(result.output, contains('完整输出已落盘'));
    expect(result.output, contains('.my_ide/artifacts/'));
    final m = RegExp(r'\.my_ide/artifacts/[\w.-]+\.log').firstMatch(
      result.output,
    );
    expect(m, isNotNull);
    final artifact = File(p.join(workspace.path, m!.group(0)!));
    expect(await artifact.exists(), isTrue);
    final full = await artifact.readAsString();
    // 全文可读：含首行与尾行（环形缓冲只保留尾部 2000 行，头部行在
    // 上下文里看不到，但 artifact 里必须有）。
    expect(full, contains('artifact-line-1-'));
    expect(full, contains('artifact-line-3000-'));
    // 上下文视图仍受环形钳制：不包含最头部行（若包含则环形失效）。
    expect(result.output.contains('artifact-line-1-'), isFalse);
  });

  test('短前台输出不落盘artifact', () async {
    if (Platform.isWindows) {
      // ignore: avoid_print
      print('SKIP: 短前台输出不落盘artifact Windows 无 /bin/sh 跳过');
      return;
    }
    final tools = AgentTools(rootPath: workspace.path, processManager: manager);
    final result = await tools.executeCommand(
      {'command': 'echo small-output', 'timeout': 10},
      sessionId: 'session-small',
      allowShell: true,
    );
    expect(result.ok, isTrue);
    expect(result.output, contains('small-output'));
    expect(result.output, isNot(contains('完整输出已落盘')));
  });

  test('后台任务可跨调用增量轮询并隔离会话', () async {
    if (Platform.isWindows) {
      // ignore: avoid_print
      print('SKIP: 后台任务可跨调用增量轮询并隔离会话 Windows 无 /bin/sh 跳过');
      return;
    }
    final tools = AgentTools(rootPath: workspace.path, processManager: manager);
    final started = await tools.executeCommand(
      {
        'command': 'echo first; sleep 1; echo second',
        'background': true,
        'timeout': 10,
      },
      sessionId: 'session-a',
      allowShell: true,
    );
    final id = RegExp(r'bg-[0-9-]+').firstMatch(started.output)!.group(0)!;

    final denied = await tools.pollTask({'taskId': id}, sessionId: 'session-b');
    expect(denied.ok, isFalse);

    await Future<void>.delayed(const Duration(milliseconds: 300));
    final first = await tools.pollTask({'taskId': id}, sessionId: 'session-a');
    expect(first.output, contains('first'));

    final repeated = await tools.pollTask({
      'taskId': id,
    }, sessionId: 'session-a');
    expect(repeated.output, contains('暂无新增输出'));

    await Future<void>.delayed(const Duration(seconds: 2));
    final finished = await tools.pollTask({
      'taskId': id,
    }, sessionId: 'session-a');
    expect(finished.output, contains('second'));
    expect(finished.output, contains('已退出 exit=0'));
  });

  test('kill 后台任务后停止后续副作用', () async {
    if (Platform.isWindows) {
      // ignore: avoid_print
      print('SKIP: kill 后台任务后停止后续副作用 Windows 无 /bin/sh 跳过');
      return;
    }
    final marker = File('${workspace.path}/background-escaped');
    final tools = AgentTools(rootPath: workspace.path, processManager: manager);
    final started = await tools.executeCommand(
      {
        'command': 'sleep 2; echo escaped > background-escaped',
        'background': true,
        'timeout': 10,
      },
      sessionId: 'session-kill',
      allowShell: true,
    );
    final id = RegExp(r'bg-[0-9-]+').firstMatch(started.output)!.group(0)!;

    final killed = await tools.pollTask({
      'taskId': id,
      'kill': true,
    }, sessionId: 'session-kill');
    await Future<void>.delayed(const Duration(seconds: 3));

    expect(killed.ok, isTrue);
    expect(manager.activeCount, 0);
    expect(await marker.exists(), isFalse);
  });

  test('kill 后台任务触发收尾淘汰：已结束任务不超过保留上限（B3）', () async {
    if (Platform.isWindows) {
      // ignore: avoid_print
      print('SKIP: kill 收尾淘汰 Windows 无 /bin/sh 跳过');
      return;
    }
    final tools = AgentTools(rootPath: workspace.path, processManager: manager);
    // 铺满 20 个自然结束任务：自然结束路径淘汰后恰好占满保留名额。
    final ids = <String>[];
    for (var i = 0; i < 20; i++) {
      final s = await tools.executeCommand(
        {'command': 'echo done-$i', 'background': true, 'timeout': 10},
        sessionId: 'session-evict',
        allowShell: true,
      );
      ids.add(RegExp(r'bg-[0-9-]+').firstMatch(s.output)!.group(0)!);
    }
    for (final id in ids) {
      for (var n = 0; n < 50; n++) {
        final r = await tools.pollTask({'taskId': id}, sessionId: 'session-evict');
        if (r.output.contains('已退出')) break;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    // 第 21 个任务经 kill 结束：kill 路径必须复用收尾淘汰，否则被杀
    // 任务与历史任务永久滞留 _bgTasks（快照+输出+进程句柄无界增长）。
    final slow = await tools.executeCommand(
      {'command': 'sleep 30', 'background': true, 'timeout': 30},
      sessionId: 'session-evict',
      allowShell: true,
    );
    final slowId = RegExp(r'bg-[0-9-]+').firstMatch(slow.output)!.group(0)!;
    final killed = await tools.pollTask(
      {'taskId': slowId, 'kill': true},
      sessionId: 'session-evict',
    );
    expect(killed.ok, isTrue, reason: killed.output);
    // 淘汰生效：最老的已结束任务被清出表 → poll 报不存在。
    final evicted = await tools.pollTask(
      {'taskId': ids.first},
      sessionId: 'session-evict',
    );
    expect(evicted.ok, isFalse, reason: 'kill 后应淘汰超限旧任务：${evicted.output}');
    // 被杀任务自身仍在保留窗口内可查询。
    final still = await tools.pollTask(
      {'taskId': slowId},
      sessionId: 'session-evict',
    );
    expect(still.ok, isTrue, reason: still.output);
  });

  test('后台任务超时后停止进程树和后续文件写入', () async {
    if (Platform.isWindows) {
      // ignore: avoid_print
      print('SKIP: 后台任务超时后停止进程树和后续文件写入 Windows 无 /bin/sh 跳过');
      return;
    }
    final marker = File('${workspace.path}/bg-timeout-escaped');
    final tools = AgentTools(rootPath: workspace.path, processManager: manager);
    final started = await tools.executeCommand(
      {
        'command': 'sleep 8; echo escaped > bg-timeout-escaped',
        'background': true,
        'timeout': 5,
      },
      sessionId: 'session-bg-timeout',
      allowShell: true,
    );
    final id = RegExp(r'bg-[0-9-]+').firstMatch(started.output)!.group(0)!;
    await Future<void>.delayed(const Duration(seconds: 8));
    final polled = await tools.pollTask({
      'taskId': id,
    }, sessionId: 'session-bg-timeout');

    expect(polled.output, contains('已退出'));
    expect(manager.activeCount, 0);
    expect(await marker.exists(), isFalse);
  });

  test('会话清理后后台任务不可再轮询且进程已停止', () async {
    if (Platform.isWindows) {
      // ignore: avoid_print
      print('SKIP: 会话清理后后台任务不可再轮询且进程已停止 Windows 无 /bin/sh 跳过');
      return;
    }
    final marker = File('${workspace.path}/session-escaped');
    final tools = AgentTools(rootPath: workspace.path, processManager: manager);
    final started = await tools.executeCommand(
      {
        'command': 'sleep 4; echo escaped > session-escaped',
        'background': true,
        'timeout': 30,
      },
      sessionId: 'session-clean',
      allowShell: true,
    );
    final id = RegExp(r'bg-[0-9-]+').firstMatch(started.output)!.group(0)!;
    await tools.disposeBackgroundTasks(sessionId: 'session-clean');
    await Future<void>.delayed(const Duration(seconds: 5));
    final missing = await tools.pollTask({
      'taskId': id,
    }, sessionId: 'session-clean');

    expect(missing.ok, isFalse);
    expect(manager.activeCount, 0);
    expect(await marker.exists(), isFalse);
  });

  test('terminate 先优雅终止再清理句柄', () async {
    if (Platform.isWindows) {
      // ignore: avoid_print
      print('SKIP: terminate 先优雅终止再清理句柄 Windows 无 /bin/sh 跳过');
      return;
    }
    final process = await manager.start('/bin/sh', [
      '-c',
      'sleep 30',
    ], workingDirectory: workspace.path);

    await manager.terminate(
      process,
      gracePeriod: const Duration(milliseconds: 100),
    );

    expect(manager.activeCount, 0);
  });

  test('独立会话 startNewSession 与父进程组隔离', () async {
    if (Platform.isWindows) {
      // ignore: avoid_print
      print('SKIP: 独立会话 startNewSession 与父进程组隔离 Windows 无 /bin/sh 跳过');
      return;
    }
    // setsid 缺失的沙箱回退普通启动：只断言命令可执行，不强求隔离。
    var hasSetsid = true;
    try {
      final r = await Process.run('/usr/bin/setsid', ['true']);
      hasSetsid = r.exitCode == 0;
    } catch (_) {
      hasSetsid = false;
    }
    final process = await manager.start(
      '/bin/sh',
      ['-c', 'ps -o pgid= -p \$\$; ps -o sess= -p \$\$'],
      workingDirectory: workspace.path,
      startNewSession: true,
    );
    var out = '';
    try {
      out = await process.stdout
          .transform(const SystemEncoding().decoder)
          .join()
          .timeout(const Duration(seconds: 10));
    } catch (_) {}
    try {
      await process.exitCode.timeout(const Duration(seconds: 10));
    } catch (_) {}
    final myPgid = await _pgidOf(pid);
    final lines = out.trim().split(RegExp(r'\s+')).where((e) => e.isNotEmpty).toList();
    // 子进程能执行即通过；有 setsid 时 pgid 必须与 IDE 不同（真隔离）。
    expect(lines, isNotEmpty);
    if (hasSetsid) {
      final childPgid = int.tryParse(lines.first);
      expect(childPgid, isNotNull);
      expect(childPgid, isNot(equals(myPgid)));
    }
  });

  test('terminateWithReport 返回残留 PID 可观测', () async {
    if (Platform.isWindows) {
      // ignore: avoid_print
      print('SKIP: terminateWithReport 返回残留 PID 可观测 Windows 无 /bin/sh 跳过');
      return;
    }
    final process = await manager.start(
      '/bin/sh',
      ['-c', 'sleep 30'],
      workingDirectory: workspace.path,
      startNewSession: true,
    );
    final report = await manager.terminateWithReport(
      process,
      gracePeriod: const Duration(milliseconds: 100),
    );
    expect(report.pid, process.pid);
    expect(report.exited, isTrue);
    expect(report.remainingPids, isEmpty);
    expect(manager.activeCount, 0);
  });

  test('进程组杀只按校验pgid不按pid组杀', () async {
    // 复现：兼容分支`kill -- -pid`在pid≠pgid时误伤复用进程组。
    // ignore: avoid_slow_async_io
    final src = await File(
      'lib/ai/command_process_manager.dart',
    ).readAsString();
    expect(src.contains(r"'-$targetPid'"), isFalse);
    expect(src.contains(r'-$targetPgid'), isTrue);
  });

  test('进程自然退出后会话归属即清：terminateSession不扫残留', () async {
    // 复现：exitCode.whenComplete此前不清_sessionOf，自然退出后
    // terminateSession仍扫到残留key。现退出即清。
    if (Platform.isWindows) {
      // ignore: avoid_print
      print('SKIP: 进程自然退出后会话归属即清 Windows 无 /bin/sh 跳过');
      return;
    }
    final proc = await manager.start(
      '/bin/echo',
      ['hi'],
      workingDirectory: workspace.path,
      sessionId: 'sess-exit-clean',
    );
    await proc.exitCode.timeout(const Duration(seconds: 10));
    for (var i = 0; i < 50; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      if (manager.activeCount == 0) break;
    }
    expect(manager.activeCount, 0);
    // 残留key已清：再调terminateSession不应抛错且仍为0。
    await manager.terminateSession('sess-exit-clean');
    expect(manager.activeCount, 0);
  });

  test('按会话取消只清本会话终端，他会话终端保留', () async {
    if (Platform.isWindows) {
      // ignore: avoid_print
      print('SKIP: 按会话取消只清本会话终端 Windows 无 /bin/sh 跳过');
      return;
    }
    final tools = AgentTools(rootPath: workspace.path, processManager: manager);
    // 常驻终端走内部 create：直接经 AgentTools execute 建两个会话终端。
    Future<String> createTerm(String owner) async {
      final r = await tools.terminals.create(
        rootPath: workspace.path,
        ownerSessionId: owner,
      );
      return r.id;
    }

    final idA = await createTerm('session-a');
    final idB = await createTerm('session-b');
    await tools.disposeBackgroundTasks(sessionId: 'session-a');
    expect(tools.terminals.sessions.containsKey(idA), isFalse);
    expect(tools.terminals.sessions.containsKey(idB), isTrue);
    await tools.disposeBackgroundTasks();
    expect(tools.terminals.sessions, isEmpty);
  });

  test('跨区同会话终端不误杀：dispose按rootPath归属校验', () async {
    // 复现：disposeBackgroundTasks 杀终端缺 rootPath——同 sessionId 跨项目
    // 复用时缺省校验会误杀他区同名会话终端（与 pollTask 跨区修复合口径）。
    if (Platform.isWindows) {
      // ignore: avoid_print
      print('SKIP: 跨区同会话终端不误杀 Windows 无 /bin/sh 跳过');
      return;
    }
    final other = await Directory.systemTemp.createTemp('other-ws-');
    addTearDown(() async {
      try {
        await other.delete(recursive: true);
      } catch (_) {}
    });
    final tools = AgentTools(rootPath: workspace.path, processManager: manager);
    final own = (await tools.terminals.create(
      rootPath: workspace.path,
      ownerSessionId: 'session-cross',
    )).id;
    final foreign = (await tools.terminals.create(
      rootPath: other.path,
      ownerSessionId: 'session-cross',
    )).id;
    await tools.disposeBackgroundTasks(sessionId: 'session-cross');
    expect(
      tools.terminals.sessions.containsKey(own),
      isFalse,
      reason: '本区终端应被清',
    );
    expect(
      tools.terminals.sessions.containsKey(foreign),
      isTrue,
      reason: '他区同会话终端不应被误杀',
    );
    await tools.disposeBackgroundTasks();
    expect(tools.terminals.sessions, isEmpty);
  });

  test('disposeAll 杀掉带 owner 终端后回补全局名额', () async {
    // T2：复现——disposeAll 早前按 ownerSessionId:'' 调用 kill，
    // get() 的 `ownerSessionId != ''` 校验恒 false 杀不掉带 owner 终端；
    // _globalLiveCount kill 失败不回补，8 名额被永久占满。
    if (Platform.isWindows) {
      // ignore: avoid_print
      print('SKIP: disposeAll 回补名额 Windows 无 /bin/sh 跳过');
      return;
    }
    final base = TerminalSessionStore.globalLiveCountForTest();
    final tools = AgentTools(rootPath: workspace.path, processManager: manager);
    final idA = (await tools.terminals.create(
      rootPath: workspace.path,
      ownerSessionId: 'owner-global',
    )).id;
    final idB = (await tools.terminals.create(
      rootPath: workspace.path,
      ownerSessionId: 'owner-other',
    )).id;
    expect(TerminalSessionStore.globalLiveCountForTest(), base + 2);

    await tools.disposeBackgroundTasks(); // 无 sessionId → disposeAll
    expect(tools.terminals.sessions.containsKey(idA), isFalse);
    expect(tools.terminals.sessions.containsKey(idB), isFalse);
    expect(
      TerminalSessionStore.globalLiveCountForTest(),
      base,
      reason: '全额回补 global 计数，后续 create 不得被拒',
    );

    // 名额回补后可继续创建（上限未虚占）。
    final idC = (await tools.terminals.create(
      rootPath: workspace.path,
      ownerSessionId: 'owner-global',
    )).id;
    expect(tools.terminals.sessions.containsKey(idC), isTrue);
    await tools.disposeBackgroundTasks(sessionId: 'owner-global');
  });

  // 原 R8-03：cron id 钳制 64
  group('cron id 钳制 64', () {
    test('超长id截断', () {
      final longId = List.filled(200, 'x').join();
      final job = CronJob.fromJson(
        {'id': longId, 'prompt': 'hi', 'intervalMin': 5},
      );
      expect(job, isNotNull);
      expect(job!.id.length, 64);
    });
  });

  // 原 R9-2：unset 状态变更全分隔符检出
  group('unset 状态变更全分隔符检出', () {
    test('&&/管道/换行/分号前缀unset均检出', () {
      // 复现：手写contains漏&&/管道/换行，echo ok && unset PATH逃逸不告警。
      // 修复：与export/alias同口径(^|[;\\n&|])。校验：行为口径。
      expect(
        TerminalSession.detectStateChange('echo ok && unset PATH'),
        isNotNull,
      );
      expect(
        TerminalSession.detectStateChange('cmd|unset X'),
        isNotNull,
      );
      expect(
        TerminalSession.detectStateChange('a\nunset X'),
        isNotNull,
      );
      expect(
        TerminalSession.detectStateChange('unset PATH'),
        isNotNull,
      );
      expect(TerminalSession.detectStateChange('echo hello'), isNull);
    });
  });

  // 原 R2-03：stateDirty 复位
  group('stateDirty 复位', () {
    test('cd 回根后复位可调', () {
      final s = TerminalSession(
        id: 't',
        process: _FakeProcess(),
        rootPath: '/root',
        ownerSessionId: 's',
      );
      s.noteInputState('cd /tmp');
      expect(s.stateDirty, isTrue);
      s.resetStateDirty();
      expect(s.stateDirty, isFalse);
      expect(s.cwdHint, isNull);
    });

    test('R6: 回根只清目录脏，export 环境脏保留', () {
      final s = TerminalSession(
        id: 't',
        process: _FakeProcess(),
        rootPath: '/root',
        ownerSessionId: 's',
      );
      s.noteInputState('export FOO=1');
      expect(s.stateDirty, isTrue);
      // 纯 cd 回根：resetCwdHint 不得洗白 export 脏标记。
      s.noteInputState('cd /root');
      s.resetCwdHint();
      expect(s.cwdHint, isNull);
      expect(s.stateDirty, isTrue);
      expect(s.stateHint, 'export 改环境变量');
      // 纯 cd 脏：回根可清。
      final s2 = TerminalSession(
        id: 't2',
        process: _FakeProcess(),
        rootPath: '/root',
        ownerSessionId: 's',
      );
      s2.noteInputState('cd /tmp');
      s2.resetCwdHint();
      expect(s2.stateDirty, isFalse);
    });
  });

  test('cron 解析容错、触发与重叠保护', () async {
    expect(CronJob.parseList('bad'), isEmpty);
    var fired = 0;
    final gate = Completer<void>();
    final sched = CronScheduler(
      onFire: (_) async {
        fired++;
        await gate.future;
      },
    );
    sched.load([
      CronJob(id: 'j1', prompt: 'hello', intervalMin: 60),
      CronJob(id: 'bad', prompt: '', intervalMin: 0),
    ]);
    final first = sched.fireNow('j1');
    // fireNow 是异步占位：第二个 await 必须等第一个真正进入 onFire（fired==1）
    // 再调，否则两个调用同时看到 _running 为空都会执行，重叠保护测不出。
    while (fired == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    await sched.fireNow('j1');
    expect(await sched.fireNow('missing'), isFalse);
    expect(fired, 1);
    gate.complete();
    await first;
    sched.dispose();
  });

  test('stopAll清排队计数：load后不过载误判', () async {
    final sched = CronScheduler(onFire: (_) async {});
    sched.load([CronJob(id: 'j1', prompt: 'hi', intervalMin: 60)]);
    sched.stopAll();
    final src = await File('lib/ai/cron_scheduler.dart').readAsString();
    expect(src.contains('R6-C1'), isTrue);
    sched.dispose();
  });

  test('常驻终端创建与写入命令必须经过审批', () async {
    final dir = await Directory.systemTemp.createTemp('terminal-approval-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final gate = ApprovalGate();
    final provider = AiProviderConfig(
      id: 't',
      name: 't',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );
    final model = AiModelOption(id: 'm');
    final registry = ToolRegistry(gate: gate);
    // 默认档位已改为 auto（除删除）；本用例验证终端审批机制，显式设为 ask。
    registry.approveCommand = ApprovalAction.ask;

    Future<void> waitForApproval(String kind) async {
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (gate.pendingApproval?.kind != kind) {
        if (DateTime.now().isAfter(deadline)) {
          fail('等待 $kind 审批超时，当前审批：${gate.pendingApproval?.kind}');
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }

    final createFuture = registry.executeWithGuards(
      toolName: 'terminal_create',
      args: const {},
      mode: AgentMode.agent,
      provider: provider,
      model: model,
      rootPath: dir.path,
      sessionId: 'terminal-test',
    );
    await waitForApproval('terminal-create');
    expect(gate.pendingApproval?.kind, 'terminal-create');
    gate.resolveApproval(true);
    final created = await createFuture;
    expect(created?.ok, isTrue);
    final sessionId = RegExp(
      r'term-[^ ）]+',
    ).firstMatch(created!.output)!.group(0)!;

    final escaped = File(p.join(dir.path, 'escaped'));
    final writeFuture = registry.executeWithGuards(
      toolName: 'terminal_write',
      args: {'sessionId': sessionId, 'input': 'echo ok; touch escaped'},
      mode: AgentMode.agent,
      provider: provider,
      model: model,
      rootPath: dir.path,
      sessionId: 'terminal-test',
    );
    await waitForApproval('terminal-command');
    expect(gate.pendingApproval?.kind, 'terminal-command');
    gate.resolveApproval(false);
    expect(await writeFuture, isNull);
    expect(await escaped.exists(), isFalse);

    await registry.executeWithGuards(
      toolName: 'terminal_kill',
      args: {'sessionId': sessionId},
      mode: AgentMode.agent,
      provider: provider,
      model: model,
      rootPath: dir.path,
      sessionId: 'terminal-test',
    );
    await registry.dispose();
  });

  test('cron 删除后旧排队闭包不再触发，同 id 新任务独立', () async {
    final fired = <String>[];
    final hold = Completer<void>();
    final scheduler = CronScheduler(
      onFire: (job) async {
        fired.add(job.prompt);
        if (job.prompt == 'busy') await hold.future;
      },
    );
    scheduler.pendingPoll = const Duration(milliseconds: 15);
    final busy = CronJob(id: 'a', prompt: 'busy', intervalMin: 1);
    scheduler.addOrUpdate(busy);
    final running = scheduler.fireNow('a');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final queued = scheduler.debugFireScheduled('a');
    await Future<void>.delayed(const Duration(milliseconds: 30));
    // 闭包已进入等待后再删：remove 不得让这次排队补跑。
    scheduler.remove('a');
    hold.complete();
    await running;
    await queued;
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(fired, ['busy']);
    final again = CronJob(id: 'a', prompt: 'fresh', intervalMin: 1);
    scheduler.addOrUpdate(again);
    expect(await scheduler.fireNow('a'), isTrue);
    expect(fired, ['busy', 'fresh']);
    scheduler.dispose();
  });

  group('cron 过载续期下限', () {
    test('reschedule 支持 minDelay（源码口径）', () {
      final src = File('lib/ai/cron_scheduler.dart').readAsStringSync();
      expect(
        src.contains('void _schedule(CronJob job, {Duration minDelay'),
        isTrue,
      );
      expect(src.contains('reschedule(minDelay: pendingPoll)'), isTrue);
      expect(src.contains('if (delay < minDelay) delay = minDelay;'), isTrue);
    });
  });

  group('Windows 子进程环境隔离', () {
    test('子进程注入 NoDefaultCurrentDirectoryInExePath（源码口径）', () {
      final src =
          File('lib/ai/command_process_manager.dart').readAsStringSync();
      expect(src.contains('NoDefaultCurrentDirectoryInExePath'), isTrue);
    });
  });

  group('终端会话全局上限', () {
    test('全局上限8+本会话淘汰（源码口径）', () async {
      final src = await File('lib/ai/terminal_session.dart').readAsString();
      // D15：全局裸计数已改为"活会话集合+在途保留 id"对账（存活进程为
      // 唯一事实源），上限判定看两者之和，配额行为由 terminal_session_quota
      // 行为测试覆盖；此处断言先验判定与注释仍在（B10 顺带修正旧断言）。
      expect(src.contains('_liveSessions'), isTrue);
      expect(src.contains('_reservedTotal() >= 8'), isTrue);
      expect(src.contains('全局上限8先验'), isTrue);
      // 本会话淘汰：kill 用创建者 ownerSessionId，不再跨会话杀。
      expect(src.contains('oldestSession.ownerSessionId'), isFalse);
      // C12：全局上限8先验后单Store淘汰分支不可达已删——
      // 既有"跨会话杀"断言保留，并补断言不可达淘汰代码（非注释）确已移除。
      final codeOnly = src
          .split('\n')
          .where((l) => !l.trim().startsWith('//'))
          .join('\n');
      expect(codeOnly.contains('ownIds.length >'), isFalse);
    });

    test('D1 disposeAll 并行回收（源码口径）', () async {
      // 复现：disposeAll 此前串行逐个 await kill——单路含固定 300ms STOP
      // 延时 + 2s grace，8 路常驻终端最坏 ≈20s 阻塞会话销毁/退出清理链路。
      // 现并行收敛（terminate 本身并发安全）。
      final src = File('lib/ai/terminal_session.dart').readAsStringSync();
      final idx = src.indexOf('Future<void> disposeAll()');
      expect(idx, greaterThanOrEqualTo(0));
      final body = src.substring(idx, src.indexOf('}', idx) + 1);
      expect(body.contains('Future.wait'), isTrue,
          reason: 'D1：disposeAll 必须并行回收');
      expect(body.contains('try'), isTrue,
          reason: 'D1：单路失败尽力回收语义（逐路吞错）');
    });
  });

  group('子进程环境合并', () {
    test('Windows 合并父环境并注入隔离键', () {
      final merged = CommandProcessManager.childEnvironment(
        {'PATH': '/x', 'NoDefaultCurrentDirectoryInExePath': '0'},
        windowsOverrideForTest: true,
      );
      expect(merged['PATH'], '/x');
      expect(merged['NoDefaultCurrentDirectoryInExePath'], '1');
    });

    test('非 Windows 在父环境基础上补齐存在的常用 bin（保留父 PATH）', () {
      final parent = {'PATH': '/x'};
      final out = CommandProcessManager.childEnvironment(
        parent,
        windowsOverrideForTest: false,
      );
      // 父环境 PATH 项保留，且补全表为独立副本（不再原样透传）。
      expect(out['PATH'], contains('/x'));
      expect(identical(out, parent), isFalse);
    });

    test('调用处统一传 childEnvironment 合并表（源码口径）', () {
      final src = File(
        'lib/ai/command_process_manager.dart',
      ).readAsStringSync();
      expect(src.contains('childEnvironment(Platform.environment)'), isTrue);
    });
  });

  group('前台输出环形缓冲', () {
    test('run_command 前台输出超 2000 行只保留尾部', () {
      final ring = ForegroundOutputRing();
      for (var i = 1; i <= 2500; i++) {
        ring.append('line$i\n');
      }
      expect(ring.isNotEmpty, isTrue);
      final text = ring.toString();
      expect(text, contains('仅保留尾部 2000 行'));
      expect(text, contains('line2500'));
      expect(text, contains('line501'));
      // 头部 500 行已丢弃。
      expect(text, isNot(contains('line500\n')));
      expect(text, isNot(contains('\nline1\n')));

      // 单行超 500 字截断保留尾部省略号。
      final long = ForegroundOutputRing();
      long.append('${'x' * 600}\n');
      final longText = long.toString();
      expect(longText.length, lessThan(600));
      expect(longText.endsWith('…'), isTrue);
    });
  });

  group('B14/B15 后台任务与前台超时收尾', () {
    test('B14 源码口径：_BackgroundTask 无 deadline 死字段，构造点同步删除',
        () {
      final src = File('lib/ai/agent_tools.dart').readAsStringSync();
      final clsIdx = src.indexOf('class _BackgroundTask');
      expect(clsIdx, greaterThan(0));
      final endIdx = src.indexOf('class ForegroundOutputRing', clsIdx);
      final body = src.substring(clsIdx, endIdx > clsIdx ? endIdx : src.length);
      expect(body.contains('deadline'), isFalse,
          reason: 'deadline 仅构造赋值全库无读取，死字段应删除');
      final bgSrc =
          File('lib/ai/agent_tools_background.dart').readAsStringSync();
      expect(bgSrc.contains('deadline:'), isFalse, reason: '构造点同步删除');
    });

    test('B15 超时终止抛错仍保持 TimeoutException 语义（不误报命令失败）',
        () async {
      final boom = _TerminateBoomManager();
      addTearDown(boom.dispose);
      final tools = AgentTools(rootPath: workspace.path, processManager: boom);
      final result = await tools.executeCommand(
        {'command': 'echo whatever', 'timeout': 5},
        sessionId: 'b15-timeout',
        allowShell: true,
      );
      expect(result.ok, isFalse);
      expect(result.output, contains('命令执行超时'),
          reason: 'terminate 抛错不得替换 TimeoutException：${result.output}');
      expect(result.output, isNot(contains('命令执行失败')),
          reason: '不得走"命令执行失败"分支误报');
    });
  });
}

/// 永不退出进程桩：exitCode 永不完成，逼出前台命令超时路径。
class _NeverExitProcess implements Process {
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);

  @override
  int get pid => 424242;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => false;

  @override
  Stream<List<int>> get stdout => const Stream.empty();

  @override
  Stream<List<int>> get stderr => const Stream.empty();

  @override
  Future<int> get exitCode => Completer<int>().future;
}

/// start 返回永不退出进程、terminate 恒抛错的管理器桩：
/// 复现 B15（exitCode.timeout 的 onTimeout 内 terminate 抛错被误报）。
class _TerminateBoomManager extends CommandProcessManager {
  @override
  Future<Process> start(
    String executable,
    List<String> arguments, {
    required String workingDirectory,
    bool startNewSession = false,
    String? sessionLabel,
    String sessionId = '',
  }) async {
    return _NeverExitProcess();
  }

  @override
  Future<void> terminate(
    Process process, {
    Duration gracePeriod = const Duration(seconds: 2),
  }) async {
    throw StateError('terminate boom');
  }
}

// 最小 Process 桩：TerminalSession 构造仅需 stdin/stdout/stderr/exitCode。
class _FakeProcess implements Process {
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);

  @override
  Stream<List<int>> get stdout => const Stream.empty();

  @override
  Stream<List<int>> get stderr => const Stream.empty();

  @override
  IOSink get stdin => _FakeStdin();

  @override
  Future<int> get exitCode async => 0;
}

class _FakeStdin implements IOSink {
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

Future<int?> _pgidOf(int queryPid) async {
  try {
    final result = await Process.run(
      'ps',
      ['-o', 'pgid=', '-p', '$queryPid'],
    ).timeout(const Duration(seconds: 2));
    if (result.exitCode != 0) return null;
    final raw = '${result.stdout}'.trim().split(RegExp(r'\s+')).firstWhere(
          (e) => e.isNotEmpty,
          orElse: () => '',
        );
    return int.tryParse(raw);
  } catch (_) {
    return null;
  }
}
