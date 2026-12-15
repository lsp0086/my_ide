// A6：watch 模式不判符号链接回归——_scanAndFire 的 readAsString 跟随链接、
// tmp+rename 覆盖链接本身：预埋链接可把区外文件内容读进 prompt（触发上下文
// 外泄），回写也会替换/穿透链接。修复后扫描入口对 FileSystemEntity.isLinkSync
// 的路径直接跳过（不读不回写）。本文件锁定：链接文件不触发、链接本身不被
// 替换、链接目标（区外）内容不进 prompt；普通文件触发口径不变。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/watch_mode.dart';
import 'package:path/path.dart' as p;

void main() {
  group('A6 watch 符号链接跳过', () {
    late Directory root;
    late Directory outside;
    final triggers = <WatchAiTrigger>[];

    setUp(() async {
      root = await Directory.systemTemp.createTemp('watch-link-');
      outside = await Directory.systemTemp.createTemp('watch-link-out-');
      triggers.clear();
    });

    tearDown(() async {
      try {
        await root.delete(recursive: true);
      } catch (_) {}
      try {
        await outside.delete(recursive: true);
      } catch (_) {}
    });

    WatchModeService makeService() => WatchModeService(
          rootPath: root.path,
          onTrigger: triggers.add,
          debounce: const Duration(milliseconds: 10),
        );

    test('链接文件不触发、链接不被替换、区外目标内容不进 prompt', () async {
      if (Platform.isWindows) return; // POSIX 符号链接夹具。
      // 区外目标文件含触发注释与可识别内容。
      final target = File(p.join(outside.path, 'secret.dart'));
      const marker = 'OUTSIDE-SECRET-MARKER';
      await target.writeAsString('// AI! 区外预埋指令\nconst k = "$marker";\n');
      final before = await target.readAsString();
      // 工作区内预埋指向区外目标的符号链接。
      final link = Link(p.join(root.path, 'linked.dart'));
      await link.create(target.path);

      final svc = makeService();
      svc.handleEventForTest(link.path);
      await svc.processPendingForTest();

      expect(triggers, isEmpty,
          reason: 'A6 修复前跟随链接读入触发注释并把区外内容写入 prompt');
      // 链接本身未被 tmp+rename 替换（tmp+rename 会把链接替换成普通文件）。
      expect(FileSystemEntity.isLinkSync(link.path), isTrue,
          reason: '回写不得覆盖链接本身');
      // 链接目标内容未被改动（注释仍在，内容未被"清理"外泄版本覆盖）。
      expect(await target.readAsString(), before,
          reason: '区外目标不得被 watch 回写');
      // 源码内容未以任何形式进入触发回调。
      for (final t in triggers) {
        expect(t.task, isNot(contains(marker)));
        expect(t.context, isNot(contains(marker)));
      }
      // 无残留 tmp 文件。
      final leftovers = root
          .listSync()
          .whereType<File>()
          .where((f) => f.path.contains('.aiwatch.tmp'));
      expect(leftovers, isEmpty, reason: '不得产生 tmp 回写残留');
      svc.dispose();
    });

    test('普通文件触发口径不变（防误伤对照）', () async {
      final svc = makeService();
      final f = File(p.join(root.path, 'plain.dart'));
      await f.writeAsString('void main() {}\n// AI! 正常触发\n');
      svc.handleEventForTest(f.path);
      await svc.processPendingForTest();
      expect(triggers.length, 1, reason: '普通文件应照常触发（不因 A6 误伤）');
      expect(await f.readAsString(), 'void main() {}\n',
          reason: '触发注释照常移除');
      svc.dispose();
    });
  });
}