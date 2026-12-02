// A2-2 回归：版本库 / 补丁 journal 的符号链接与越界守卫。
// 预创建 .my_ide（或 versions）→ 区外目录符号链接后，bindProject 必须
// 拒绝绑定（不再 create(recursive:true) 跟随链接把版本库写穿到区外），
// patch-journal 同理拒绝写 journal（fail-closed 中止补丁）。
// macOS 下符号链接测试可行（dart:io Link.create）；递归删除不跟随链接。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:path/path.dart' as p;

void main() {
  group('A2-2 版本库符号链接守卫', () {
    test('.my_ide 为区外符号链接：bindProject 拒绝绑定且区外目录无新文件', () async {
      final outside = await Directory.systemTemp.createTemp('a22-outside-');
      final root = await Directory.systemTemp.createTemp('a22-root-');
      final store = CheckpointStore();
      try {
        // 预创建符号链接：root/.my_ide → 区外目录。
        await Link(p.join(root.path, '.my_ide')).create(outside.path);
        await store.bindProject(root.path);
        // 拒绝绑定：按既有降级风格透出可见错误（版本功能不可用）。
        expect(store.versionsDirError, isNotNull,
            reason: 'bindProject 必须拒绝符号链接版本库并透出错误');
        expect(store.versionsDirError, contains('符号链接'));
        // 版本库未绑定：checkpoint 不落任何版本节点。
        await File(p.join(root.path, 'a.txt')).writeAsString('v1');
        expect(await store.checkpoint(message: 'm1'), isNull,
            reason: '版本库被拒绑后 checkpoint 不得写入');
        // 区外目录无新文件（修复前 create(recursive:true) 会跟随链接在此
        // 建 versions/objects/trees/diffs/snapshots 全套目录）。
        final leftovers = outside.listSync(recursive: true, followLinks: false);
        expect(leftovers, isEmpty, reason: '区外目录不得有任何新文件：$leftovers');
        // 链接本身未被替换/删除（守卫只拒绝，不越权改动用户目录结构）。
        expect(
          FileSystemEntity.typeSync(
            p.join(root.path, '.my_ide'),
            followLinks: false,
          ),
          FileSystemEntityType.link,
        );
      } finally {
        store.dispose();
        try {
          await root.delete(recursive: true);
        } catch (_) {}
        try {
          await outside.delete(recursive: true);
        } catch (_) {}
      }
    });

    test('versions 为区外符号链接：bindProject 拒绝绑定且区外目录无新文件', () async {
      final outside = await Directory.systemTemp.createTemp('a22-ver-out-');
      final root = await Directory.systemTemp.createTemp('a22-ver-root-');
      final store = CheckpointStore();
      try {
        await Directory(p.join(root.path, '.my_ide')).create();
        await Link(p.join(root.path, '.my_ide', 'versions'))
            .create(outside.path);
        await store.bindProject(root.path);
        expect(store.versionsDirError, isNotNull,
            reason: 'versions 为符号链接同样必须拒绝绑定');
        expect(store.versionsDirError, contains('符号链接'));
        final leftovers = outside.listSync(recursive: true, followLinks: false);
        expect(leftovers, isEmpty, reason: '区外目录不得有任何新文件：$leftovers');
      } finally {
        store.dispose();
        try {
          await root.delete(recursive: true);
        } catch (_) {}
        try {
          await outside.delete(recursive: true);
        } catch (_) {}
      }
    });

    test('正常目录不受守卫误伤：绑定成功且版本可正常落盘', () async {
      final root = await Directory.systemTemp.createTemp('a22-ok-');
      final store = CheckpointStore();
      try {
        await store.bindProject(root.path);
        expect(store.versionsDirError, isNull,
            reason: '真实目录不得被符号链接守卫误拒');
        await File(p.join(root.path, 'a.txt')).writeAsString('v1');
        final cp = await store.checkpoint(message: 'm1');
        expect(cp, isNotNull);
      } finally {
        store.dispose();
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      }
    });
  });

  group('A2-2 patch-journal 符号链接守卫', () {
    test('.my_ide 为区外符号链接：补丁 fail-closed 中止且区外目录无新文件', () async {
      final outside = await Directory.systemTemp.createTemp('a22-pj-out-');
      final root = await Directory.systemTemp.createTemp('a22-pj-root-');
      final tools = AgentTools(rootPath: root.path);
      try {
        await Link(p.join(root.path, '.my_ide')).create(outside.path);
        await File(p.join(root.path, 'z.txt')).writeAsString('z1');
        final result = await tools.execute('apply_patch', {
          'patches': [
            {'path': 'z.txt', 'oldText': 'z1', 'newText': 'Z2'},
          ],
        });
        expect(result.ok, isFalse,
            reason: 'journal 路径为符号链接必须中止补丁：${result.output}');
        expect(await File(p.join(root.path, 'z.txt')).readAsString(), 'z1',
            reason: 'fail-closed：目标文件保持原状');
        final leftovers = outside.listSync(recursive: true, followLinks: false);
        expect(leftovers, isEmpty, reason: '区外目录不得有任何新文件：$leftovers');
      } finally {
        try {
          await root.delete(recursive: true);
        } catch (_) {}
        try {
          await outside.delete(recursive: true);
        } catch (_) {}
      }
    });
  });
}
