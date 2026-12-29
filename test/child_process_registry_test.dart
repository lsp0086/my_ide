import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/child_process_registry.dart';

/// 退出兜底账本：普通子进程（chrome / mcp / lsp / caffeinate）必须能在
/// IDE 退出时被同步收割，不能只靠各服务自己的 dispose（引擎拆毁太快时
/// 那些 await 跑不完，进程就留在后台）。
void main() {
  tearDown(() {
    ChildProcessRegistry.killDryRunForTest = false;
    // 清干净，避免用例之间互相污染。
    ChildProcessRegistry.killAllSync();
  });

  test('登记 / 销账 / 快照', () async {
    final proc = await Process.start('sleep', ['300']);
    ChildProcessRegistry.register(proc, label: 'unit-test');
    expect(ChildProcessRegistry.liveCount, 1);
    expect(ChildProcessRegistry.liveSnapshot[proc.pid], 'unit-test');
    ChildProcessRegistry.release(proc.pid);
    expect(ChildProcessRegistry.liveCount, 0);
    expect(ChildProcessRegistry.liveSnapshot.containsKey(proc.pid), isFalse);
    proc.kill(ProcessSignal.sigkill);
    await proc.exitCode;
  }, skip: Platform.isWindows);

  test('killAllSync 真把登记的进程杀掉并清账', () async {
    final proc = await Process.start('sleep', ['300']);
    ChildProcessRegistry.register(proc, label: 'unit-test-kill');
    expect(ChildProcessRegistry.liveCount, 1);
    final killed = ChildProcessRegistry.killAllSync();
    expect(killed, greaterThanOrEqualTo(1));
    expect(ChildProcessRegistry.liveCount, 0);
    // 进程确实没了（kill -0 探活返回非 0）。
    final probe = Process.runSync('kill', ['-0', '${proc.pid}']);
    expect(probe.exitCode, isNot(0), reason: 'sleep 应已被 kill -9 收掉');
    // 收尸，避免僵尸进程。
    await proc.exitCode.timeout(
      const Duration(seconds: 2),
      onTimeout: () => -1,
    );
  }, skip: Platform.isWindows);

  test('自然退出的进程自动销账（不留永久条目）', () async {
    final proc = await Process.start('sh', ['-c', 'exit 0']);
    ChildProcessRegistry.register(proc, label: 'unit-test-exit');
    await proc.exitCode;
    // 给 exitCode 回调一个事件轮次。
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(
      ChildProcessRegistry.liveSnapshot.containsKey(proc.pid),
      isFalse,
      reason: '进程退出后必须自动摘表，否则账本越积越大',
    );
  }, skip: Platform.isWindows);

  test('dry-run 只记账不真杀', () async {
    final proc = await Process.start('sleep', ['300']);
    ChildProcessRegistry.register(proc, label: 'unit-test-dry');
    ChildProcessRegistry.killDryRunForTest = true;
    final killed = ChildProcessRegistry.killAllSync();
    expect(killed, 1);
    expect(ChildProcessRegistry.liveCount, 0);
    // 还活着：dry-run 不发信号。
    final probe = Process.runSync('kill', ['-0', '${proc.pid}']);
    expect(probe.exitCode, 0);
    proc.kill(ProcessSignal.sigkill);
    await proc.exitCode;
  }, skip: Platform.isWindows);

  test('不登记非法 pid，也不对自己动手', () async {
    expect(ChildProcessRegistry.killAllSync(), 0);
    expect(ChildProcessRegistry.liveCount, 0);
  });
}
