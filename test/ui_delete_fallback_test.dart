import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/workspace/workspace_controller.dart';
import 'package:path/path.dart' as p;

/// B7/B13 回归：UI 删除 EXDEV 回退与 AgentTools._moveToTrash 口径对齐
/// （链接重建 + 文件拷贝一致性校验），目录导入拷贝带总量预算。
String readLibSource(String relPath) {
  var out = File('lib/$relPath').readAsStringSync();
  final stem = relPath.split('/').last.replaceAll('.dart', '');
  final parts = File('lib/$relPath')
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
  group('B7 UI 删除 EXDEV 回退对齐 _moveToTrash 口径', () {
    test('源码口径：目录回退重建链接本体、文件回退长度校验后才删源', () {
      final src = readLibSource('workspace/workspace_controller.dart');
      final delIdx = src.indexOf('Future<List<String>> deletePaths(');
      expect(delIdx, greaterThanOrEqualTo(0));
      final endIdx = src.indexOf('bool get _hasWorkspaceSafe', delIdx);
      final body = src.substring(delIdx, endIdx > delIdx ? endIdx : src.length);
      expect(body.contains('child is Link'), isTrue);
      expect(body.contains('Link(target).create(linkTarget)'), isTrue,
          reason: '目录回退必须按目标重建链接（对齐 _moveToTrash，不再 continue 丢弃）');
      expect(body.contains('srcLen == dstLen'), isTrue,
          reason: '文件回退拷贝后必须长度一致性校验（半拷贝不删源）');
    });

    test('行为：回收站不可用时文件回退拷贝失败不删源、不误报已删除', () async {
      final root = await Directory.systemTemp.createTemp('ui-del-fb-');
      final controller = WorkspaceController();
      try {
        final err = await controller.openFolder(root.path);
        expect(err, isNull);
        // 回收站路径预置为悬空符号链接：rename 与 copy 双双失败，
        // 确定性走进文件回退分支。
        final myIde = Directory(p.join(root.path, '.my_ide'));
        await Link(p.join(myIde.path, 'trash'))
            .create(p.join(root.path, 'no-such-trash-target'));
        final target = File(p.join(root.path, 'keepme.txt'))
          ..writeAsStringSync('precious');
        final deleted = await controller.deletePaths([target.path]);
        expect(deleted, isEmpty,
            reason: '拷贝失败不得误报已删除（此前仍计入 deletedRel 并关 tab）');
        expect(await target.exists(), isTrue, reason: '拷贝失败不删源');
      } finally {
        await controller.closeWorkspace();
        controller.dispose();
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      }
    });
  });

  group('B13 目录导入拷贝预算', () {
    test('超条目预算中止导入且无半拷贝残留', () async {
      final root = await Directory.systemTemp.createTemp('ui-copy-budget-');
      final controller = WorkspaceController();
      debugCopyDirMaxEntriesForTest = 3;
      try {
        final err = await controller.openFolder(root.path);
        expect(err, isNull);
        final src = Directory(p.join(root.path, 'big-src'))..createSync();
        for (var i = 0; i < 5; i++) {
          File(p.join(src.path, 'f$i.txt')).writeAsStringSync('data-$i');
        }
        final imported = await controller.importDroppedPaths([src.path]);
        expect(imported, isEmpty, reason: '超预算（>3 条目）必须中止导入');
        expect(await Directory(p.join(root.path, 'big-src-1')).exists(), isFalse,
            reason: '预算在拷贝前完成，无半拷贝残留');
        expect(await src.exists(), isTrue, reason: '源目录不受影响');
      } finally {
        debugCopyDirMaxEntriesForTest = null;
        await controller.closeWorkspace();
        controller.dispose();
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      }
    });

    test('预算内导入正常完成（预算不为空目录误伤）', () async {
      final root = await Directory.systemTemp.createTemp('ui-copy-ok-');
      final controller = WorkspaceController();
      debugCopyDirMaxEntriesForTest = 3;
      try {
        final err = await controller.openFolder(root.path);
        expect(err, isNull);
        final src = Directory(p.join(root.path, 'small-src'))..createSync();
        for (var i = 0; i < 2; i++) {
          File(p.join(src.path, 'g$i.txt')).writeAsStringSync('data-$i');
        }
        final imported = await controller.importDroppedPaths([src.path]);
        expect(imported, hasLength(1), reason: '2 条目 < 3 预算正常导入');
        expect(
          await File(p.join(root.path, 'small-src-1', 'g0.txt')).exists(),
          isTrue,
        );
      } finally {
        debugCopyDirMaxEntriesForTest = null;
        await controller.closeWorkspace();
        controller.dispose();
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      }
    });

    test('源码口径：512MB 总量阈值与默认 5 万条目预算在位', () {
      final src = readLibSource('workspace/workspace_controller.dart');
      expect(src.contains('512 * 1024 * 1024'), isTrue,
          reason: '对齐 _moveToTrash 的 512MB 预算');
      expect(src.contains('50000'), isTrue, reason: '默认 5 万条目预算');
      expect(src.contains('已中止导入拷贝'), isTrue, reason: '超限显式中止提示');
    });
  });
}
