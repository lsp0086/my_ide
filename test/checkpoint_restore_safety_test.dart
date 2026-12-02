import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('R1-B1 快照截断不误记删除', () {
    late Directory root;
    late CheckpointStore store;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      root = await Directory.systemTemp.createTemp('ck-trunc-');
      store = CheckpointStore();
      await store.bindProject(root.path);
    });

    tearDown(() async {
      store.dispose();
      CheckpointStore.debugCaptureMaxEntriesOverrideForTest = null;
      try {
        if (await root.exists()) await root.delete(recursive: true);
      } catch (_) {}
    });

    test('截断节点 restore 不物理删除未扫到的文件', () async {
      // 预置：文件 a（会被扫到）与 b（截断后扫不到，listSync 字典序 a 在前）。
      File(p.join(root.path, 'a.txt')).writeAsStringSync('alpha');
      File(p.join(root.path, 'b.txt')).writeAsStringSync('bravo');
      final base = await store.checkpoint(message: 'chore: 基线', kind: 'manual');
      expect(base, isNotNull);

      // 修改 a 并把条目上限压到 1：capture 只扫到 a，b 未观察。
      CheckpointStore.debugCaptureMaxEntriesOverrideForTest = 1;
      File(p.join(root.path, 'a.txt')).writeAsStringSync('alpha2');
      final truncated = await store.checkpoint(message: 'chore: 截断', kind: 'manual');
      expect(truncated, isNotNull);
      CheckpointStore.debugCaptureMaxEntriesOverrideForTest = null;

      // 截断节点恢复：b 不得被物理删除（旧实现按期望缺失记 deleted）。
      await store.restoreWorkspaceTo(truncated!.id);
      expect(File(p.join(root.path, 'b.txt')).existsSync(), isTrue,
          reason: '截断快照的未观察文件不得被 restore 删除');
      expect(File(p.join(root.path, 'a.txt')).readAsStringSync(), 'alpha2');
    });

    test('截断节点后的下一个完整节点补记真实删除', () async {
      File(p.join(root.path, 'a.txt')).writeAsStringSync('alpha');
      File(p.join(root.path, 'b.txt')).writeAsStringSync('bravo');
      final base = await store.checkpoint(message: 'chore: 基线', kind: 'manual');
      expect(base, isNotNull);

      CheckpointStore.debugCaptureMaxEntriesOverrideForTest = 1;
      final truncated = await store.checkpoint(message: 'chore: 截断', kind: 'manual');
      expect(truncated, isNotNull);
      CheckpointStore.debugCaptureMaxEntriesOverrideForTest = null;

      // 用户删除 b；下一个无截断 checkpoint 应补记 deleted。
      File(p.join(root.path, 'b.txt')).deleteSync();
      File(p.join(root.path, 'a.txt')).writeAsStringSync('alpha3');
      final next = await store.checkpoint(message: 'chore: 补记', kind: 'manual');
      expect(next, isNotNull);
      expect(next!.files.contains('b.txt'), isTrue,
          reason: '截断期漏记的删除由下一个完整节点补记');
    });
  });

  group('R1-B2 提交窗漂移复检', () {
    late Directory root;
    late CheckpointStore store;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      root = await Directory.systemTemp.createTemp('ck-drift-');
      store = CheckpointStore();
      await store.bindProject(root.path);
    });

    tearDown(() async {
      store.dispose();
      CheckpointStore.debugModifyBeforeCommitRename = null;
      try {
        if (await root.exists()) await root.delete(recursive: true);
      } catch (_) {}
    });

    test('rename 前窗口外部写入：恢复中止且现场保留', () async {
      final f = File(p.join(root.path, 'doc.txt'));
      await f.writeAsString('v1');
      final base = await store.checkpoint(message: 'chore: 基线', kind: 'manual');
      expect(base, isNotNull);
      await f.writeAsString('v2');
      final v2 = await store.checkpoint(message: 'chore: 第二版', kind: 'manual');
      expect(v2, isNotNull);

      // 回退到基线（目标内容 v1）；注入 rename 前外部写入。
      await f.writeAsString('v2');
      CheckpointStore.debugModifyBeforeCommitRename = (rel) async {
        if (rel == 'doc.txt') {
          await f.writeAsString('外部并发写');
        }
      };
      await expectLater(
        store.restoreWorkspaceTo(base!.id),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('外部修改'),
          ),
        ),
      );
      // 现场断言：外部写入的内容不得被目标树静默覆盖为 v1。
      expect(await f.readAsString(), '外部并发写');
    });

    test('无注入时恢复照常成功（复检不误伤）', () async {
      final f = File(p.join(root.path, 'doc.txt'));
      await f.writeAsString('v1');
      final base = await store.checkpoint(message: 'chore: 基线', kind: 'manual');
      expect(base, isNotNull);
      await f.writeAsString('v2');
      final v2 = await store.checkpoint(message: 'chore: 第二版', kind: 'manual');
      expect(v2, isNotNull);
      await store.restoreWorkspaceTo(base!.id);
      expect(await f.readAsString(), 'v1');
    });
  });

  group('R1-B3 恢复保留完整权限位', () {
    late Directory root;
    late CheckpointStore store;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      root = await Directory.systemTemp.createTemp('ck-mode-');
      store = CheckpointStore();
      await store.bindProject(root.path);
    });

    tearDown(() async {
      store.dispose();
      try {
        if (await root.exists()) await root.delete(recursive: true);
      } catch (_) {}
    });

    test('0600 私钥文件版本间回退后 mode 仍 0600', () async {
      if (Platform.isWindows) {
        return; // POSIX mode 仅非 Windows
      }
      final secret = File(p.join(root.path, 'id_test_key'));
      await secret.writeAsString('PRIVATE KEY');
      await Process.run('chmod', ['600', secret.path]);
      final base = await store.checkpoint(message: 'chore: 基线', kind: 'manual');
      expect(base, isNotNull);

      // 记录版变更（保持 0600 不变，仅内容轮换——回退语义保留"当前盘上
      // 权限"）。
      await secret.writeAsString('ROTATED KEY');
      final v2 = await store.checkpoint(message: 'chore: 轮换', kind: 'manual');
      expect(v2, isNotNull);

      // 回退到基线：内容回原文，权限位保持盘上 0600 不被 umask tmp 放宽。
      await store.restoreWorkspaceTo(base!.id);
      final mode = (await secret.stat()).mode & 0xFFF;
      expect(mode.toRadixString(8), '600',
          reason: '恢复不得放宽 0600 权限（此前 tmp 按 umask 落 0644 只补 +x）');
      expect(await secret.readAsString(), 'PRIVATE KEY');
    });
  });

  group('R1-B4 git status quotepath', () {
    test('capture 源码含 -c core.quotepath=false（含 anchor 复用路径）', () {
      final src =
          File('lib/version/checkpoint_store_models.dart').readAsStringSync();
      expect(src.contains('core.quotepath=false'), isTrue,
          reason: 'GitSnapshot.capture 的 status 调用必须带 quotepath=false');
      final anchor = File('lib/version/git_anchor.dart').readAsStringSync();
      expect(anchor.contains('core.quotepath=false'), isTrue);
    });
  });

  group('R1-B6 子目录 tmp GC', () {
    late Directory root;
    late CheckpointStore store;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      root = await Directory.systemTemp.createTemp('ck-gc-');
      store = CheckpointStore();
      await store.bindProject(root.path);
    });

    tearDown(() async {
      store.dispose();
      try {
        if (await root.exists()) await root.delete(recursive: true);
      } catch (_) {}
    });

    test('trees/diffs 子目录超期 tmp 被回收（rebind 触发 GC）', () async {
      final versions = Directory(p.join(root.path, '.my_ide', 'versions'));
      final staleTree =
          File(p.join(versions.path, 'trees', 'deadbeef.json.abc.tmp'))
            ..createSync(recursive: true)
            ..writeAsStringSync('x');
      await staleTree.setLastModified(
        DateTime.now().subtract(const Duration(hours: 2)),
      );
      final staleDiff =
          File(p.join(versions.path, 'diffs', 'cafebabe.json.def.tmp'))
            ..createSync(recursive: true)
            ..writeAsStringSync('y');
      await staleDiff.setLastModified(
        DateTime.now().subtract(const Duration(hours: 2)),
      );
      final fresh = File(p.join(versions.path, 'trees', 'live.json.fresh.tmp'))
        ..createSync(recursive: true)
        ..writeAsStringSync('z');

      // 重新 bindProject 触发 _gcOrphanArtifacts → _gcStaleTempFiles。
      await store.bindProject(root.path);

      expect(staleTree.existsSync(), isFalse, reason: '子目录 tmp 必须被 GC');
      expect(staleDiff.existsSync(), isFalse, reason: 'diffs 子目录 tmp 同样');
      expect(fresh.existsSync(), isTrue, reason: '新 tmp 不回收');
    });
  });
}
