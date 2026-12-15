import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:path/path.dart' as p;

/// 读取 lib 源码：主文件与同名 `_` 前缀的 part 文件（库拆分后按整库断言）。
Future<String> readLibSource(String relPath) async {
  final base = File('lib/$relPath');
  var out = await base.readAsString();
  final stem = relPath.split('/').last.replaceAll('.dart', '');
  final parts = base.parent.listSync().whereType<File>().where((f) {
    final name = f.uri.pathSegments.last;
    return name.startsWith('${stem}_') && name.endsWith('.dart');
  }).toList()..sort((a, b) => a.path.compareTo(b.path));
  for (final f in parts) {
    out += await f.readAsString();
  }
  return out;
}

/// B3：revertDropVersions 的 safety 捕获与 _applyTreeToWorkspace 自身取
/// 快照之间的窗口（含合并树计算，大仓可达秒级）落盘的未记录写入会进入
/// 内部基线被静默覆盖——必须贴紧 safety 捕获并以 currentSnapshot 传入，
/// 后续写入由 _commitOps baseline 失配中止。
/// B4：失败回滚读回/写回失败的 sidecar 必须保留并 warn（原件字节是最后
/// 人工恢复凭据），不得无声跳过又无条件删除。
/// B5：waitForNoRestore 的世代探针须与 enterGen 同源（实例），静态
/// currentRestoreGen 与实例 enterGen 混比会让 fast-path 恒失效；busy
/// 并列全局在途（双窗同 rootPath 互拦）。
/// B6/B7：bindProject 全程占 _busy（owned 口径）、clearAll 删除纳入
/// manifest 跨进程锁。
/// B8：anchor 复用 status 快照有年龄上限，超龄重跑。
/// B9：journal 写失败登记降级标记，GC 同口径豁免。
/// B10：Landlock 写授权并入 F7 附加根变体。
/// B11：chmod -R 走 runProcessBounded 有界执行。
/// B14：originalMode 并入复检同拍，rename 前不新开 stat 窗口。
void main() {
  test('B3 revert 贴紧 safety 捕获并传 currentSnapshot（源码口径）', () async {
    // ignore: avoid_slow_async_io
    final src = await readLibSource('version/checkpoint_store_revert.dart');
    final snapshotIdx = src.indexOf(
      'final Map<String, String>? currentSnapshot =',
    );
    expect(snapshotIdx, greaterThan(0), reason: 'revert 内捕获现场快照');
    final applyIdx = src.indexOf('await _applyTreeToWorkspace(', snapshotIdx);
    expect(applyIdx, greaterThan(snapshotIdx));
    final passIdx = src.indexOf('currentSnapshot: currentSnapshot,', applyIdx);
    expect(
      passIdx,
      greaterThan(applyIdx),
      reason: '快照以 currentSnapshot 传入 apply（不复用其内部新取基线）',
    );
  });

  test('B4 回滚读回/写回失败保留 sidecar 并 warn（源码口径）', () async {
    // ignore: avoid_slow_async_io
    final src = await readLibSource('version/checkpoint_store_commit.dart');
    expect(
      src.contains('restoredSides'),
      isTrue,
      reason: '仅登记确认恢复成功的 sidecar 供清理',
    );
    expect(
      src.contains('回滚读回原件失败，保留 sidecar 备查'),
      isTrue,
      reason: '读回失败保留 sidecar 且 warn 留痕',
    );
    expect(
      src.contains('回滚写回失败，保留 sidecar 备查'),
      isTrue,
      reason: '写回失败保留 sidecar 且 warn 留痕',
    );
  });

  test('B5 waitForNoRestore 同源探针 + 全局在途（源码口径+行为）', () async {
    // ignore: avoid_slow_async_io
    final src = await readLibSource('version/checkpoint_store.dart');
    expect(
      src.contains('int Function()? restoreGen,'),
      isTrue,
      reason: 'waitForNoRestore 接受同源世代探针',
    );
    expect(
      src.contains('static int get restoreInFlightGlobal'),
      isTrue,
      reason: '静态在途计数对外可读',
    );
    expect(
      src.contains('bool busyNow() => restoreBusy() || _restoreInFlight > 0;'),
      isTrue,
      reason: 'busy 并列全局在途（双窗互拦）',
    );

    // 行为：实例世代快照 + 同源探针 → fast-path 直接返回（不再白等 200ms）。
    final dir = await Directory.systemTemp.createTemp('b5-gen-');
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    final store = CheckpointStore();
    addTearDown(store.dispose);
    await store.bindProject(dir.path);
    final f = File(p.join(dir.path, 'q.txt'));
    await f.writeAsString('v1');
    final v1 = await store.checkpoint(message: 'chore: v1', kind: 'manual');
    await f.writeAsString('v2');
    await store.checkpoint(message: 'chore: v2', kind: 'manual');
    expect(v1, isNotNull);
    await store.restoreWorkspaceTo(v1!.id);
    final sw = Stopwatch()..start();
    await CheckpointStore.waitForNoRestore(
      enterGen: store.restoreGen,
      restoreGen: () => store.restoreGen,
      restoreBusy: () => store.busy,
    );
    expect(
      sw.elapsedMilliseconds,
      lessThan(150),
      reason: '同源探针下 fast-path 不得白等 200ms（旧混比口径恒等）',
    );
  });

  test('B6 bindProject owned 口径占 _busy（源码口径）', () async {
    // ignore: avoid_slow_async_io
    final src = await readLibSource('version/checkpoint_store_persist.dart');
    expect(
      src.contains('final ownedBind = !_busy;'),
      isTrue,
      reason: 'bind 记录 _busy 归属（借位重入不夺权）',
    );
    expect(
      src.contains('if (ownedBind) _busy = true;'),
      isTrue,
      reason: 'bind 入口置 _busy，await 窗口挡住并发 checkpoint/drop',
    );
    expect(
      src.contains('if (ownedBind) _busy = false;'),
      isTrue,
      reason: 'finally 仅释放自己占的 _busy',
    );
  });

  test('B7 clearAll 删除纳入 manifest 跨进程锁（源码口径）', () async {
    // ignore: avoid_slow_async_io
    final src = await readLibSource('version/checkpoint_store_undo.dart');
    expect(
      src.contains('CheckpointStore._acquireManifestLock(versionsForLock)'),
      isTrue,
      reason: '清库删除前取 manifest 跨进程锁',
    );
    expect(
      src.contains('clearLock?.unlockSync();'),
      isTrue,
      reason: 'finally 释放锁（删库抛错也释放）',
    );
  });

  test('B8 anchor 快照超龄重跑 status + capturedAt（源码口径）', () async {
    // ignore: avoid_slow_async_io
    final anchor = await readLibSource('version/git_anchor.dart');
    expect(
      anchor.contains('statusStalenessLimit'),
      isTrue,
      reason: 'anchor 侧对共享 status 快照设年龄上限',
    );
    final models = await readLibSource('version/checkpoint_store_models.dart');
    expect(
      models.contains('final DateTime? capturedAt;'),
      isTrue,
      reason: 'GitSnapshot 记录捕获时刻供年龄比对',
    );
  });

  test('B9 journal 写失败降级标记与 GC 豁免（源码口径）', () async {
    // ignore: avoid_slow_async_io
    final atomic = await readLibSource('version/checkpoint_store_atomic.dart');
    expect(
      atomic.contains('commit.degraded.json'),
      isTrue,
      reason: 'journal 写失败登记降级标记文件',
    );
    final persist = await readLibSource(
      'version/checkpoint_store_persist.dart',
    );
    expect(
      persist.contains("File(p.join(versions.path, 'commit.degraded.json'))"),
      isTrue,
      reason: 'GC 侧同口径豁免降级标记登记的在飞 id',
    );
  });

  test('B10 Landlock 写授权并入附加根（源码口径）', () async {
    // ignore: avoid_slow_async_io
    final src = await readLibSource('fs/landlock_sandbox.dart');
    expect(
      src.contains('WorkspaceFs.additionalRootsOf(workspaceRoot)'),
      isTrue,
      reason: 'workspaceWrite 档写授权并入 F7 附加根',
    );
    final fs = await readLibSource('fs/workspace_fs.dart');
    expect(
      fs.contains('static List<String> additionalRootsOf(String mainRoot)'),
      isTrue,
      reason: 'WorkspaceFs 暴露附加根只读副本',
    );
  });

  test('B11 chmod 走 runProcessBounded（源码口径）', () async {
    // ignore: avoid_slow_async_io
    final src = await readLibSource('version/checkpoint_store_persist.dart');
    expect(
      RegExp(r"Process\.run\('chmod'").hasMatch(src),
      isFalse,
      reason: '不得再裸 Process.run chmod（超时孤儿进程）',
    );
    expect(
      src.contains('GitSnapshot.runProcessBounded('),
      isTrue,
      reason: 'chmod -R 改有界执行',
    );
  });

  test('B14 originalMode 并入复检同拍传入（源码口径）', () async {
    // ignore: avoid_slow_async_io
    final src = await readLibSource('version/checkpoint_store_commit.dart');
    expect(
      src.contains('modeAtRecheck = (await target.stat()).mode & 0xFFF;'),
      isTrue,
      reason: 'mode 在漂移复检同拍读取',
    );
    expect(
      src.contains('modeAtRecheck: modeAtRecheck'),
      isTrue,
      reason: '复检同拍的 mode 随 rename 传入 _replaceOver',
    );
    final restore = await readLibSource(
      'version/checkpoint_store_restore.dart',
    );
    expect(
      restore.contains(RegExp(r'int\?\s+modeAtRecheck\s*,?')),
      isTrue,
      reason: '_replaceOver 接受预读 mode（缺省回落 stat）；不绑定格式化排版',
    );
  });
}
