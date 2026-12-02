import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/workspace/semantic_index.dart';
import 'package:my_ide/workspace/workspace_controller.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('R1-B7 侧车草稿原子写', () {
    late Directory root;
    late WorkspaceController c;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      root = await Directory.systemTemp.createTemp('ws-draft-');
      c = WorkspaceController();
      await c.openFolder(root.path);
    });

    tearDown(() async {
      await c.closeWorkspace();
      c.dispose();
      try {
        if (await root.exists()) await root.delete(recursive: true);
      } catch (_) {}
    });

    test('并发双写同一路径：草稿完整可读且无 tmp 残留', () async {
      // 旧实现固定 `.$pid.tmp` 名：两写者互盖同一侧车（后写 rename 走在
      // 前写 flush 之前即留半写稿）。nonce 唯一名后互不干扰。
      const path = '/tmp/x/concurrent.dart';
      await Future.wait([
        c.persistDraftSidecar(path, 'A' * 4096),
        c.persistDraftSidecar(path, 'B' * 4096),
      ]);
      final text = await c.readDraftSidecar(path);
      expect(text, isNotNull);
      expect(text!.length, 4096, reason: '侧车内容必须完整（非半写截断）');
      expect(text, anyOf('A' * 4096, 'B' * 4096),
          reason: '内容必须是某一写者的完整副本');
      final drafts = Directory(p.join(root.path, '.my_ide', 'drafts'));
      if (await drafts.exists()) {
        final leftovers = await drafts
            .list()
            .where((e) => p.basename(e.path).endsWith('.tmp'))
            .toList();
        expect(leftovers, isEmpty, reason: 'rename 消费后无 tmp 残留');
      }
    });

    test('源码口径：persist/_move 侧车 tmp 名带随机 nonce', () {
      final src = File('lib/workspace/workspace_controller_drafts.dart')
          .readAsStringSync();
      final files = File('lib/workspace/workspace_controller_files.dart')
          .readAsStringSync();
      expect(src.contains('nextInt(1 << 32)'), isTrue,
          reason: 'persistDraftSidecar tmp 必须带 nonce（固定 $pid 名并发互盖）');
      expect(src.contains(r'.$pid-$nonce.tmp'), isTrue);
      expect(files.contains('R1-B7：与 persistDraftSidecar 同口径 tmp+rename'),
          isTrue, reason: '_moveDraftSidecar 不得再直写 writeAsString');
      expect(
        files.contains('await newFile.writeAsString'),
        isFalse,
        reason: '_moveDraftSidecar 直写路径已移除',
      );
    });
  });

  group('R1-B8 repo map 有界读', () {
    test('源码口径：buildRepoMap 符号提取不再 readAsString 全量读入', () {
      final src =
          File('lib/workspace/semantic_index.dart').readAsStringSync();
      final walkIdx = src.indexOf('Future<void> walk(');
      expect(walkIdx, greaterThan(0));
      final walkBody = src.substring(walkIdx);
      expect(walkBody.contains('await e.readAsString()'), isFalse,
          reason: 'stat→read 间隙膨胀文件会全量进主 isolate');
      expect(walkBody.contains('raf.read('), isTrue,
          reason: '改用 RandomAccessFile 有界读（上限 256KB）');
    });

    test('运行时：小文件正常进符号表，超限文件被跳过', () async {
      final root = await Directory.systemTemp.createTemp('ws-repomap-');
      addTearDown(() async {
        try {
          if (await root.exists()) await root.delete(recursive: true);
        } catch (_) {}
      });
      File(p.join(root.path, 'small.dart'))
          .writeAsStringSync('class Small { void hi() {} }\n');
      // >256KB 的 dart 文件：stat 预检即跳过。
      File(p.join(root.path, 'big.dart')).writeAsStringSync(
        'class Big {\n${'  void m() {}\n' * 30000}}\n',
      );
      final map = await buildRepoMap(root.path);
      expect(map.symbols, contains('Small'));
      expect(map.symbols, isNot(contains('Big')),
          reason: '超 256KB 文件不进符号提取');
      expect(map.tree, contains('big.dart'), reason: '目录树仍枚举（只停符号）');
    });
  });

  group('R1-B9 rename 不顶掉目标位新文件', () {
    late Directory root;
    late WorkspaceController c;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      root = await Directory.systemTemp.createTemp('ws-rename-');
      c = WorkspaceController();
      await c.openFolder(root.path);
    });

    tearDown(() async {
      await c.closeWorkspace();
      c.dispose();
      try {
        if (await root.exists()) await root.delete(recursive: true);
      } catch (_) {}
    });

    test('目标已存在时 rename 失败返回 null 且目标内容不变', () async {
      final src = File(p.join(root.path, 'a.txt'))..writeAsStringSync('A');
      final dst = File(p.join(root.path, 'b.txt'))..writeAsStringSync('B');
      final result = await c.renamePath(src.path, 'b.txt');
      expect(result, isNull, reason: '目标被占用必须失败，不得静默顶掉');
      expect(dst.existsSync(), isTrue);
      expect(dst.readAsStringSync(), 'B', reason: '目标位文件不得被覆盖');
      expect(src.existsSync(), isTrue, reason: '源文件保留（未发生 rename）');
    });

    test('目标不存在时 rename 照常成功', () async {
      final src = File(p.join(root.path, 'c.txt'))..writeAsStringSync('C');
      final result = await c.renamePath(src.path, 'd.txt');
      expect(result, isNotNull);
      expect(File(p.join(root.path, 'd.txt')).readAsStringSync(), 'C');
      expect(src.existsSync(), isFalse);
    });

    test('源码口径：文件 rename 走 exclusive 占位两步提交', () {
      final src =
          File('lib/workspace/workspace_controller_files.dart')
              .readAsStringSync();
      expect(src.contains('createSync(exclusive: true)'), isTrue,
          reason: 'O_EXCL 占位关闭预检→rename 替换窗口');
      expect(src.contains('placeholder.deleteSync()'), isTrue,
          reason: 'rename 失败回滚清理占位');
    });
  });
}
