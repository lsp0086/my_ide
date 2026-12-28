// 版本库与文件安全修复回归：跨项目 manifest 加载守卫、多窗口 diff 链分叉
// 重链、恢复内容 hash 门禁、二次复核白名单透传、UI 回收站命名生态一致。
// 测试不写轮次标签（迭代规则），按能力命名。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/fs/workspace_fs.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:my_ide/workspace/workspace_controller.dart';
import 'package:path/path.dart' as p;
import 'support/safe_delete.dart';

void main() {
  group('bindProject 跨项目 manifest 加载守卫', () {
    test('上一项目已加载后切到 manifest 双坏的新项目，孤儿 tree 不被 GC', () async {
      final a = await Directory.systemTemp.createTemp('vbind-a-');
      final b = await Directory.systemTemp.createTemp('vbind-b-');
      try {
        // 项目 A：正常 checkpoint，manifest 加载成功（_manifestLoaded=true）。
        await File(p.join(a.path, 'a.txt')).writeAsString('v1');
        final storeA = CheckpointStore();
        await storeA.bindProject(a.path);
        final cp = await storeA.checkpoint(message: 'm1', allowEmpty: true);
        expect(cp, isNotNull);
        // 项目 B：预置一个孤儿 tree 文件（正常应被 GC 清理），但 manifest
        // 主备双坏 → 加载失败走影子重建（无影子 → 空库）。
        final versionsB = Directory(p.join(b.path, '.my_ide', 'versions'));
        await Directory(p.join(versionsB.path, 'trees')).create(recursive: true);
        await Directory(p.join(versionsB.path, 'diffs')).create(recursive: true);
        final strayTree = File(p.join(versionsB.path, 'trees', 'deadbeef.json'));
        await strayTree.writeAsString('{}');
        final manifest = File(p.join(versionsB.path, 'manifest.json'));
        await manifest.writeAsString('{not-json');
        await File(p.join(versionsB.path, 'manifest.json.bak'))
            .writeAsString('also-bad');
        // 同一实例跨项目绑定：若 _manifestLoaded 未重置，B 双坏后仍视为
        // "已加载"，live={} 会把 B 的孤儿 tree/diff/影子全部当垃圾删光。
        await storeA.bindProject(b.path);
        // 等待 bindProject 内的孤儿 GC 落定（GC 在 bind 尾部 await，此处
        // bind 已返回，直接断言）。
        expect(await strayTree.exists(), isTrue,
            reason: 'manifest 双坏未确证加载时，孤儿 GC 必须 fail-closed 不清理');
      } finally {
        await a.delete(recursive: true);
        await b.delete(recursive: true);
      }
    });
  });

  group('多窗口并发 checkpoint diff 链分叉', () {
    test('交叉 checkpoint 后合并检测分叉并重链，重建文本正确', () async {
      final root = await Directory.systemTemp.createTemp('vfork-');
      try {
        final file = File(p.join(root.path, 'a.txt'));
        await file.writeAsString('v1');
        final sA = CheckpointStore();
        await sA.bindProject(root.path);
        final m1 = await sA.checkpoint(message: 'm1', allowEmpty: true);
        expect(m1, isNotNull);

        // B 窗口（新实例，加载同一 manifest）：改 v2 并 checkpoint。
        final sB = CheckpointStore();
        await sB.bindProject(root.path);
        await file.writeAsString('v2');
        final m2 = await sB.checkpoint(message: 'm2');
        expect(m2, isNotNull);

        // A 窗口不知 m2 存在：改 v3 并 checkpoint——memOnly(m3, prev=m1)
        // 与磁盘新节点 m2 合并后线性链分叉，必须触发重链。
        await file.writeAsString('v3');
        final m3 = await sA.checkpoint(message: 'm3');
        expect(m3, isNotNull);

        // 重链后按链重建 m3 应得 v3（错链会产出错乱文本）。
        final sC = CheckpointStore();
        await sC.bindProject(root.path);
        await sC.restoreWorkspaceTo(m3!.id);
        expect(await file.readAsString(), 'v3',
            reason: '重建文本必须等于 m3 的真实内容');
      } finally {
        await root.delete(recursive: true);
      }
    });
  });

  group('恢复内容 hash 门禁', () {
    test('blob 内容被篡改（tree hash 不变）时恢复中止，不写错误内容', () async {
      final root = await Directory.systemTemp.createTemp('vhash-');
      try {
        // 二进制文件走内容寻址 blob（文本文件走 diff 链无独立 blob）。
        final bin = File(p.join(root.path, 'data.bin'));
        await bin.writeAsBytes(List<int>.generate(2048, (i) => i % 251));
        final store = CheckpointStore();
        await store.bindProject(root.path);
        final cp = await store.checkpoint(message: 'm1');
        expect(cp, isNotNull);
        final objectsBlobs = Directory(
          p.join(root.path, '.my_ide', 'versions', 'objects', 'blobs'),
        );
        // blob 按两级目录存储（blobs/<sha1前2位>/<余下>），递归查找。
        final blobFiles = <File>[];
        for (final e in objectsBlobs.listSync(recursive: true)) {
          if (e is File) blobFiles.add(e);
        }
        expect(blobFiles, isNotEmpty, reason: '前置：至少一个 blob 存在');
        await blobFiles.first.writeAsBytes(
          List<int>.generate(2048, (i) => (i * 7) % 253),
          flush: true,
        );
        await bin.writeAsBytes(List<int>.generate(16, (i) => i));
        try {
          await store.restoreWorkspaceTo(cp!.id);
          // 静默失败时内容也必须保持原样。
        } catch (_) {
          // 显式抛错同样符合门禁语义。
        }
        expect(
          await bin.readAsBytes(),
          List<int>.generate(16, (i) => i),
          reason: '错内容绝不落盘',
        );
      } finally {
        await root.delete(recursive: true);
      }
    });
  });

  group('高危二次复核白名单透传', () {
    test('带 rootPath 时白名单命令不再触发二次复核', () {
      final dir = Directory.systemTemp.createTempSync('vsecond-');
      try {
        // 无 rootPath 时 judge 白名单直放分支不可达（旧行为恒 true）；
        // 透传后白名单命令不触发，高危命令仍触发。
        expect(
          CommandPolicy.needsSecondReview('ls -la', rootPath: dir.path),
          isFalse,
          reason: '白名单命令不应触发二次复核',
        );
        expect(
          CommandPolicy.needsSecondReview('git status', rootPath: dir.path),
          isFalse,
        );
        expect(
          CommandPolicy.needsSecondReview('git push origin main'),
          isTrue,
          reason: '高危命令仍触发二次复核',
        );
        expect(
          CommandPolicy.needsSecondReview('rm -rf /tmp/x', rootPath: dir.path),
          isTrue,
        );
      } finally {
        safeDeleteDirSync(dir);
      }
    });
  });

  group('UI 回收站命名与解析生态一致', () {
    test('deletePaths 产物与生态格式一致，敏感条目被剥离判定命中', () async {
      final root = await Directory.systemTemp.createTemp('vtrash-');
      final controller = WorkspaceController();
      addTearDown(controller.dispose);
      try {
        await controller.openFolder(root.path);
        // 敏感文件（.env）UI 删除本就被 isSensitiveRelative 拦截，
        // 用普通文件验证命名格式与解析生态一致。
        final notes = File(p.join(root.path, 'notes.txt'));
        await notes.writeAsString('n');
        final deleted = await controller.deletePaths([notes.path]);
        expect(deleted, isNotEmpty, reason: '前置：删除应成功');
        final trashDir = Directory(p.join(root.path, '.my_ide', 'trash'));
        final entries = await trashDir.list().toList();
        expect(entries, isNotEmpty);
        final entryName = p.basename(entries.first.path);
        // 命名必须为 <stamp>_<pid-rand>_<原名>（pid-rand 合段、段内连字符）
        // ——4 段式 stamp_pid_rand_原名 会被解析器按旧格式错位剥离
        // （rand 段混入原名），敏感剥离失效且恢复名错位。
        final parts = entryName.split('_');
        expect(parts.length, 3, reason: '必须是三段式：$entryName');
        expect(parts[1].contains('-'), isTrue,
            reason: '第二段必须是 pid-rand 合段：$entryName');
        expect(entryName.endsWith('notes.txt'), isTrue, reason: '原名段完整保留');
        // 敏感剥离判定：按生态格式合成 .env 条目名（模拟 UI 删敏感文件
        // 后经回收站恢复路径的解析）必须命中。
        final synthetic = '${parts[0]}_${parts[1]}_.env';
        expect(WorkspaceFs.isSensitiveTrashEntry(synthetic), isTrue,
            reason: '回收站中已删密钥必须被敏感剥离判定命中');
      } finally {
        await root.delete(recursive: true);
      }
    });
  });
}
