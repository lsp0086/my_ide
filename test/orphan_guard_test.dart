import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/orphan_guard.dart';
import 'package:path/path.dart' as p;
import 'support/safe_delete.dart';

/// 孤儿进程兜底：登记/注销落盘、退出同步收割、启动清理陈旧条目。
void main() {
  late Directory temp;
  late File pidfile;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('my_ide_orphan_');
    pidfile = File(p.join(temp.path, 'live_procs.json'));
    OrphanGuard.initForTest(pidfile, ownerPid: pid);
  });

  tearDown(() {
    OrphanGuard.persistEnabled = true;
    try {
      safeDeleteDirSync(temp);
    } catch (_) {}
  });

  /// 起一个真正独立会话的子进程（macOS 无 setsid(1)，用 python3 setsid+exec
  /// ——与生产 `_startNewSessionPosix` 的回退分支同一手法），模拟 agent 命令。
  Future<Process> spawnDetached(String script) {
    return Process.start('/usr/bin/python3', [
      '-c',
      'import os, sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])',
      '/bin/sh',
      '-c',
      script,
    ], mode: ProcessStartMode.normal);
  }

  /// register 对"setsid 尚未生效"的新进程会异步补登，测试里给它一点时间。
  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 500));

  void posixTest(String name, Future<void> Function() body) {
    test(
      name,
      body,
      skip: Platform.isWindows
          ? 'setsid/进程组、/bin/sh 与 SIGKILL 语义仅覆盖 POSIX 平台'
          : false,
    );
  }

  posixTest('登记 setsid 子进程后落盘，注销后删文件', () async {
    final proc = await spawnDetached('sleep 30');
    addTearDown(() {
      try {
        proc.kill(ProcessSignal.sigkill);
      } catch (_) {}
    });
    OrphanGuard.register(proc.pid, command: 'sleep 30');
    await settle();
    expect(OrphanGuard.liveCount, 1);
    expect(pidfile.existsSync(), isTrue);
    final rows = OrphanGuard.readPersisted();
    expect(rows, hasLength(1));
    expect(rows.single['pid'], proc.pid);
    expect(rows.single['pgid'], proc.pid);
    expect(rows.single['owner'], pid);

    OrphanGuard.release(proc.pid);
    expect(OrphanGuard.liveCount, 0);
    expect(pidfile.existsSync(), isFalse);
  });

  posixTest('killAllSync 杀掉登记进程组并清盘', () async {
    final proc = await spawnDetached('sleep 30');
    OrphanGuard.register(proc.pid, command: 'sleep 30');
    await settle();
    final killed = OrphanGuard.killAllSync();
    expect(killed, greaterThanOrEqualTo(1));
    await proc.exitCode.timeout(
      const Duration(seconds: 5),
      onTimeout: () => -1,
    );
    expect(proc.exitCode, isNot(equals(0)));
    expect(pidfile.existsSync(), isFalse);
    expect(OrphanGuard.liveCount, 0);
  });

  posixTest('启动清理：owner 已死的条目被杀，owner 存活的保留', () async {
    final dead = await spawnDetached('sleep 30');
    final alive = await spawnDetached('sleep 30');
    addTearDown(() {
      for (final proc in [dead, alive]) {
        try {
          proc.kill(ProcessSignal.sigkill);
        } catch (_) {}
      }
    });
    // 手写 pidfile：dead 的 owner 用一个大概率不存在的 pid，alive 用当前进程。
    pidfile.writeAsStringSync(
      jsonEncode([
        {
          'pid': dead.pid,
          'pgid': dead.pid,
          'cmd': 'sleep 30',
          'owner': 999999,
          'ts': DateTime.now().toIso8601String(),
        },
        {
          'pid': alive.pid,
          'pgid': alive.pid,
          'cmd': 'sleep 30',
          'owner': pid,
          'ts': DateTime.now().toIso8601String(),
        },
      ]),
    );
    OrphanGuard.initForTest(pidfile, ownerPid: pid);
    final killed = OrphanGuard.cleanupStaleSync();
    expect(killed, 1);
    await dead.exitCode.timeout(
      const Duration(seconds: 5),
      onTimeout: () => -1,
    );
    expect(dead.exitCode, isNot(equals(0)));
    // owner 存活的那条被保留（同一实例的活进程不得误杀）。
    final rows = OrphanGuard.readPersisted();
    expect(rows.map((r) => r['pid']), contains(alive.pid));
    expect(rows.map((r) => r['pid']), isNot(contains(dead.pid)));
  });

  test('损坏的 pidfile 不阻塞后续写入', () {
    pidfile.writeAsStringSync('{not json');
    expect(OrphanGuard.cleanupStaleSync(), 0);
    expect(pidfile.existsSync(), isFalse);
  });

  posixTest('非独立会话（pgid != pid）不登记，防误杀 IDE 自己', () async {
    // 普通启动：与当前测试进程同组（pgid == 测试进程 pid）。
    final proc = await Process.start('/bin/sh', ['-c', 'sleep 30']);
    addTearDown(() {
      try {
        proc.kill(ProcessSignal.sigkill);
      } catch (_) {}
    });
    OrphanGuard.register(proc.pid, command: 'sleep 30');
    await settle();
    expect(OrphanGuard.liveCount, 0);
    expect(pidfile.existsSync(), isFalse);
  });
}
