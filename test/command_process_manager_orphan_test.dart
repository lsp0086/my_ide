import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/command_process_manager.dart';
import 'package:my_ide/ai/orphan_guard.dart';
import 'package:path/path.dart' as p;
import 'support/safe_delete.dart';

/// 生产链路验证：`CommandProcessManager.start(startNewSession: true)` 真的
/// 起独立会话、真的进登记表、退出时真的落盘清掉。
///
/// 这条用例盯的是 macOS 回归点：系统没有 setsid(1)，旧实现抛异常后静默
/// 回退普通启动，pgid 与 IDE 同组，孤儿既登记不了也组杀不了。
void main() {
  late Directory temp;
  late File pidfile;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('my_ide_cpm_orphan_');
    pidfile = File(p.join(temp.path, 'live_procs.json'));
    OrphanGuard.initForTest(pidfile, ownerPid: pid);
  });

  tearDown(() {
    try {
      safeDeleteDirSync(temp);
    } catch (_) {}
  });

  void posixTest(String name, Future<void> Function() body) {
    test(
      name,
      body,
      skip: Platform.isWindows
          ? '进程组/setsid 与 /bin/sh 行为仅覆盖 POSIX 平台'
          : false,
    );
  }

  posixTest('start(startNewSession) 起独立会话并登记到 pidfile', () async {
    final manager = CommandProcessManager(awaitInitialDescendantScan: false);
    addTearDown(manager.dispose);
    final proc = await manager.start(
      '/bin/sh',
      ['-c', 'sleep 30'],
      workingDirectory: temp.path,
      startNewSession: true,
      sessionId: 'S1',
    );

    // setsid 生效需要一点时间（python3 包装器先跑一行），登记是异步补登的。
    var registered = false;
    for (var i = 0; i < 40; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
      if (OrphanGuard.liveCount > 0) {
        registered = true;
        break;
      }
    }
    expect(registered, isTrue, reason: 'setsid 失败则无法登记，孤儿无从回收');
    final rows = OrphanGuard.readPersisted();
    expect(rows, hasLength(1));
    expect(rows.single['pid'], proc.pid);
    expect(rows.single['pgid'], proc.pid, reason: 'pgid 必须等于 pid 才是独立会话');

    // 自成会话：pgid 与测试进程不同组（否则组杀会打到 IDE 自己）。
    final pgid = Process.runSync('/bin/ps', ['-o', 'pgid=', '-p', '${proc.pid}'])
        .stdout
        .toString()
        .trim();
    expect(int.parse(pgid), proc.pid);
    expect(proc.pid, isNot(pid));

    await manager.terminate(proc);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(OrphanGuard.liveCount, 0);
    expect(pidfile.existsSync(), isFalse);
  });

  posixTest('普通启动（非独立会话）不进登记表，避免组杀误伤 IDE', () async {
    final manager = CommandProcessManager(awaitInitialDescendantScan: false);
    addTearDown(manager.dispose);
    final proc = await manager.start(
      '/bin/sh',
      ['-c', 'sleep 30'],
      workingDirectory: temp.path,
    );
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(OrphanGuard.liveCount, 0);
    await manager.terminate(proc);
  });

  posixTest('manager.dispose 后登记项清空', () async {
    final manager = CommandProcessManager(awaitInitialDescendantScan: false);
    await manager.start(
      '/bin/sh',
      ['-c', 'sleep 30'],
      workingDirectory: temp.path,
      startNewSession: true,
    );
    for (var i = 0; i < 40; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
      if (OrphanGuard.liveCount > 0) break;
    }
    expect(OrphanGuard.liveCount, greaterThan(0));
    await manager.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(OrphanGuard.liveCount, 0);
    expect(pidfile.existsSync(), isFalse);
  });
}
