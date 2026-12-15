import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// 回归测试：版本库在途排队/借位重入/有界读/删除告警守卫。
/// A1 clearAll 借位重入重绑、A13 单文件/单块回退 30s 排队、
/// A14 旧 snapshots 兼容分支有界读、A15 删除失败告警（A6 为源码口径锁定）。

/// 读取 lib 源码：主文件与同名 `_` 前缀的 part 文件（整库断言口径）。
String _lib(String rel) {
  var out = File('lib/$rel').readAsStringSync();
  final stem = rel.split('/').last.replaceAll('.dart', '');
  final parts = File('lib/$rel')
      .parent
      .listSync()
      .whereType<File>()
      .where((f) {
        final name = f.uri.pathSegments.last;
        return name.startsWith('${stem}_') && name.endsWith('.dart');
      })
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  for (final f in parts) {
    out += f.readAsStringSync();
  }
  return out;
}

void main() {
  late Directory root;
  late CheckpointStore store;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('ckpt-guards-');
    store = CheckpointStore();
    await store.bindProject(root.path);
  });

  tearDown(() async {
    try {
      await Directory(p.join(root.path, '.my_ide')).delete(recursive: true);
    } catch (_) {}
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  group('A1 clearAll 借位重入重绑', () {
    test('clearAll 不抛错，checkpoints 清空，后续 checkpoint 正常且不含旧 id', () async {
      final f = File(p.join(root.path, 'a.txt'));
      await f.writeAsString('v1');
      final first = await store.checkpoint(message: 'first');
      expect(first, isNotNull);
      expect(store.checkpoints, isNotEmpty);
      final oldId = first!.id;

      // 修复前：借位重入 bindProject 被拒，clearAll 抛“版本操作进行中”。
      await store.clearAll();
      expect(store.checkpoints, isEmpty);

      // 清库后可继续记录版本，且新 manifest 不含旧 id。
      await f.writeAsString('v2');
      final second = await store.checkpoint(message: 'second');
      expect(second, isNotNull);
      expect(second!.id, isNot(oldId));
      final manifest = File(
        p.join(root.path, '.my_ide', 'versions', 'manifest.json'),
      );
      if (await manifest.exists()) {
        expect(await manifest.readAsString(), isNot(contains(oldId)));
      }
    });
  });

  group('A13 单文件/单块回退在途排队', () {
    test('revertSingleFile 在 _busy 在途时等待而非立即 false', () async {
      final f = File(p.join(root.path, 'a.txt'));
      await f.writeAsString('v1');
      await store.checkpoint(message: 'first');
      await f.writeAsString('v2');
      final second = await store.checkpoint(message: 'second');
      expect(second, isNotNull);

      // 占用 _busy：写新内容后借 debugBeforeCheckpointMaterialize 挂起一个
      // 在途 checkpoint（外部真实场景为 restore/revert 在途）。注意钩子在
      // 空变化早退之后才触发，必须先制造真实 diff。
      await f.writeAsString('v3');
      final gate = Completer<void>();
      CheckpointStore.debugBeforeCheckpointMaterialize = () => gate.future;
      try {
        final busyCp = store.checkpoint(message: 'busy');
        await Future<void>.delayed(const Duration(milliseconds: 150));

        final reverting = store.revertSingleFile(
          versionId: second!.id,
          relativePath: 'a.txt',
        );
        // 修复前：_busy 即立即 return false（120ms 内已落定）。
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(reverting, completion(isTrue));
        gate.complete();
        await busyCp;
        expect(await reverting, isTrue);
      } finally {
        CheckpointStore.debugBeforeCheckpointMaterialize = null;
      }
    });

    test('源码口径：revert 入口含 30s 排队与绑定复查', () {
      final src = _lib('version/checkpoint_store_revert.dart');
      expect(src.contains('A13：在途对齐 checkpoint 的 30s 排队口径'), isTrue);
      expect(
        src.contains(
          'if (_rootPath != root || _versionsDir?.path != versions.path)',
        ),
        isTrue,
      );
    });
  });

  group('B1 借位期间公共 checkpoint 不并发', () {
    test('revert 安全检查点借位窗口内，外部 checkpoint 排队等待不并发 capture', () async {
      final f = File(p.join(root.path, 'a.txt'));
      await f.writeAsString('v1');
      final v1 = await store.checkpoint(message: 'chore: v1', kind: 'manual');
      await f.writeAsString('v2');
      final v2 = await store.checkpoint(message: 'chore: v2', kind: 'manual');
      expect(v1, isNotNull);
      expect(v2, isNotNull);
      // 制造未记录漂移：revertSingleFile 的借位安全检查点必触发 capture。
      await f.writeAsString('drift');

      // 慢 capture 注入：首次进入（安全检查点）挂起，等测试放行；并发
      // 重入（修复前 borrowedEntry 直通的外部 checkpoint）会计入 max。
      var concurrent = 0;
      var maxConcurrent = 0;
      var safetyEntered = Completer<void>();
      var release = Completer<void>();
      CheckpointStore.debugBeforeCheckpointMaterialize = () async {
        concurrent++;
        if (concurrent > maxConcurrent) maxConcurrent = concurrent;
        try {
          if (!safetyEntered.isCompleted) {
            safetyEntered.complete();
            await release.future;
          }
        } finally {
          concurrent--;
        }
      };
      try {
        final outer = store.revertSingleFile(
          versionId: v2!.id,
          relativePath: 'a.txt',
        );
        await safetyEntered.future; // 借位窗口已打开（_busy + _busyBorrow>0）
        // 修复前：borrowedEntry 直通，外部 checkpoint 与内层 capture 并发
        // 落盘（链分叉）；修复后按 _busy 排队，等待外层操作整体结束。
        final external = store.checkpoint(message: 'chore: 外部并发', kind: 'manual');
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(maxConcurrent, 1, reason: 'B1：借位期间公共 checkpoint 不得并发 capture');
        release.complete();
        expect(await outer, isTrue);
        await external;
        expect(maxConcurrent, 1, reason: 'B1：排队的外部 checkpoint 在外层结束后串行执行');
      } finally {
        CheckpointStore.debugBeforeCheckpointMaterialize = null;
      }
    });

    test('源码口径：公共 checkpoint 无 borrowedEntry 借位放行，借位走私有入口', () {
      final src = _lib('version/checkpoint_store_capture.dart');
      expect(src.contains('borrowedEntry'), isFalse,
          reason: 'B1：借位放行分支已从公共入口移除');
      expect(src.contains('_checkpointBorrowed'), isTrue,
          reason: '借位入口收窄为私有 _checkpointBorrowed');
      expect(src.contains('if (_busy) {'), isTrue,
          reason: '公共入口借位期间一律按 _busy 排队');
      final restore = _lib('version/checkpoint_store_restore.dart');
      expect(restore.contains('_checkpointBorrowed('), isTrue,
          reason: '安全检查点改走私有借位入口');
    });
  });

  group('A2-5 安全检查点失败 fail-closed', () {
    test('安全检查点抛异常（trees 目录不可写）时 revert 中止且工作区未被改动', () async {
      if (Platform.isWindows) {
        return; // chmod 000 语义仅 POSIX
      }
      final a = File(p.join(root.path, 'a.txt'));
      await a.writeAsString('v1');
      final m1 = await store.checkpoint(message: 'm1');
      expect(m1, isNotNull);
      // 留未记录漂移：安全检查点必须真实落盘（无漂移时短路 null 不触发写）。
      await File(p.join(root.path, 'drift.txt')).writeAsString('drift');
      // trees 目录不可写 → 安全检查点 _writeTree 抛错（修复前被吞，
      // revert 照常执行并改动工作区 = fail-open）。
      final treesDir = Directory(
        p.join(root.path, '.my_ide', 'versions', 'trees'),
      );
      await Process.run('chmod', ['000', treesDir.path]);
      try {
        await expectLater(
          store.revertSingleFile(versionId: m1!.id, relativePath: 'a.txt'),
          throwsA(
            predicate(
              (e) => e is StateError && e.message.contains('安全备份失败'),
              'StateError(安全备份失败)',
            ),
          ),
        );
        expect(await a.exists(), isTrue);
      } finally {
        await Process.run('chmod', ['755', treesDir.path]);
      }
      expect(await a.readAsString(), 'v1',
          reason: 'fail-closed：安全备份建不起来必须中止回退，工作区保持原状');
      expect(await File(p.join(root.path, 'drift.txt')).readAsString(), 'drift',
          reason: '未备份的漂移内容不得被回退覆盖/删除');
    });
  });

  group('A6/A14/A15 源码口径锁定', () {
    test('A6 预检中止清空父链门禁缓存', () {
      final src = _lib('version/checkpoint_store_commit.dart');
      expect(src.contains('A6：预检抛错发生在主 try 之外'), isTrue);
      final precheck = src.substring(src.indexOf('A6：预检抛错'));
      expect(precheck.contains('_safeRestoreParentCache = null'), isTrue);
    });

    test('A2-3 预检循环（baseline 漂移/目标不可读）中止同样清空父链缓存', () {
      final src = _lib('version/checkpoint_store_commit.dart');
      // 预检循环已纳入独立 try/catch：其异常路径在主 try 之前也收轮清
      // 缓存（原清理只包住第一个门禁循环，baseline 漂移/目标不可读的
      // StateError 直接 rethrow 时缓存留开启态永不收轮）。
      final precheck = src.substring(src.indexOf('A2-3：预检循环'));
      final cleanupIdx =
          precheck.indexOf('CheckpointStore._safeRestoreParentCache = null');
      expect(cleanupIdx, greaterThan(0), reason: '预检段必须含父链缓存清理');
      // 清理位于主 try（staging/提交段）之前：主 try 首条语句是 B2 数据
      // 缺失收集，预检清理必须出现在它前面。
      final mainTryIdx = precheck.indexOf('// B2：数据缺失收集');
      expect(mainTryIdx, greaterThan(cleanupIdx),
          reason: '预检清理必须先于主 try 段（覆盖预检中止路径）');
    });

    test('A14 旧 snapshots 兼容分支走 readFileBounded', () {
      final src = _lib('version/checkpoint_store_blobs.dart');
      final compat = src.substring(src.indexOf('兼容旧 snapshots/<id>/'));
      expect(compat.contains('readFileBounded'), isTrue);
      expect(compat.contains('if (bytes == null) continue;'), isTrue);
    });

    test('A15 删除失败记 warn 告警', () {
      final src = _lib('version/checkpoint_store_revert.dart');
      final del = src.substring(
        src.indexOf('Future<void> _deleteVersionArtifacts'),
      );
      expect(del.contains('版本产物删除失败'), isTrue);
    });
  });

  group('AI 自动快照总开关', () {
    late Directory autoRoot;

    setUp(() async {
      autoRoot = await Directory.systemTemp.createTemp('ckpt-auto-');
    });

    tearDown(() async {
      try {
        await autoRoot.delete(recursive: true);
      } catch (_) {}
    });

    test('键缺失（旧版本）默认开：ai-edit-step 照常落节点', () async {
      SharedPreferences.setMockInitialValues({});
      final s = CheckpointStore();
      addTearDown(s.dispose);
      await s.bindProject(autoRoot.path);
      await File(p.join(autoRoot.path, 'a.txt')).writeAsString('v1');
      expect(await CheckpointStore.autoCheckpointEnabled(), isTrue);
      final cp = await s.checkpoint(
        message: 'AI 单步 write_file a.txt',
        kind: 'ai-edit-step',
      );
      expect(cp, isNotNull, reason: '默认开：自动节点照常创建');
      expect(s.checkpoints.length, 1);
    });

    test('关闭后写盘正常但自动节点不增长，手动 kind 不受影响', () async {
      SharedPreferences.setMockInitialValues({
        CheckpointStore.autoCheckpointPrefsKey: false,
      });
      final s = CheckpointStore();
      addTearDown(s.dispose);
      await s.bindProject(autoRoot.path);
      final f = File(p.join(autoRoot.path, 'a.txt'));
      await f.writeAsString('v1');
      expect(await CheckpointStore.autoCheckpointEnabled(), isFalse);

      final before = s.checkpoints.length;
      // 写盘本身照常（开关只门禁版本节点，不拦写入）。
      await f.writeAsString('v2');
      final step = await s.checkpoint(
        message: 'AI 单步 write_file a.txt',
        kind: 'ai-edit-step',
      );
      final turn = await s.checkpoint(
        message: 'AI 一轮改动 a.txt',
        kind: 'ai-edit',
      );
      expect(step, isNull, reason: '关闭后单步节点直接跳过');
      expect(turn, isNull, reason: '关闭后轮末兜底节点同样跳过');
      expect(s.checkpoints.length, before, reason: '自动节点数不增长');

      // 显式 kind（用户手动建版 / 用户编辑）不在门禁列，照常落。
      final manual = await s.checkpoint(
        message: 'chore: 手动建版',
        kind: 'manual',
      );
      expect(manual, isNotNull);
      // 再改一次盘：user-edit 节点要有真实差异才落（无变更即空节点跳过）。
      await f.writeAsString('v3');
      final userEdit = await s.checkpoint(
        message: '用户编辑 a.txt',
        kind: 'user-edit',
      );
      expect(userEdit, isNotNull);
      expect(s.checkpoints.length, before + 2);
    });
  });
}
