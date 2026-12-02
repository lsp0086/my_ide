import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:path/path.dart' as p;

/// 写通道加固回归（任务清单 B 组）：
/// B1 length→read TOCTOU 有界读（write 探测期/提交期、edit 预检后、
///    patch 提交期重读四处，与 CheckpointStore.readFileBounded 同口径）；
/// B2 trashRestore/move 提交期目标存在性复检（POSIX rename 防静默覆盖）。
/// 校验标准：每个修复点有行为用例或源码断言锁定，全部通过才允许标记完成。
void main() {
  late Directory workspace;
  late AgentTools tools;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('write-harden-');
    tools = AgentTools(rootPath: workspace.path);
  });

  tearDown(() async {
    if (await workspace.exists()) {
      await workspace.delete(recursive: true);
    }
  });

  group('B1 写通道有界读（TOCTOU 防全量进内存）', () {
    test('探测期有界读：内容一致时正常写入（行为不回归）', () async {
      // 走新的 _readBoundedText 路径（≤1MB 档），等长等内容应放行落盘。
      final target = File(p.join(workspace.path, 'a.txt'));
      await target.writeAsString('v1');
      final w = await tools.execute('write_file', {
        'path': 'a.txt',
        'content': 'v2',
        'expectedContent': 'v1',
      });
      expect(w.ok, isTrue, reason: w.output);
      expect(await target.readAsString(), 'v2');
    });

    test('提交期有界读：等长换内容被中止（debug 钩子注入竞态）', () async {
      // 复现：提交期重读（A3）此前 readAsString 无上界；等长换内容场景
      // 走重读比对路径。钩子在 length 比对之后、重读之前替换文件内容，
      // 模拟 length→read 窗口内的外部写入。
      final target = File(p.join(workspace.path, 'b.txt'));
      await target.writeAsString('v1');
      final prevHook = AgentTools.debugBeforeWriteCommitForTest;
      AgentTools.debugBeforeWriteCommitForTest = (rel) async {
        if (rel == 'b.txt') {
          await target.writeAsString('vX'); // 等长换内容
        }
      };
      addTearDown(() => AgentTools.debugBeforeWriteCommitForTest = prevHook);
      final w = await tools.execute('write_file', {
        'path': 'b.txt',
        'content': 'v2',
        'expectedContent': 'v1',
      });
      expect(w.ok, isFalse, reason: '提交期被外部改动必须中止');
      expect(w.output, contains('提交期发生变化'));
      expect(await target.readAsString(), 'vX', reason: '不得覆盖外部新内容');
    });

    test('edit 预检后有界读：正常编辑不回归 + 超 1MB 仍拒绝', () async {
      final target = File(p.join(workspace.path, 'c.txt'));
      await target.writeAsString('hello world\n');
      final e1 = await tools.execute('edit_file', {
        'path': 'c.txt',
        'oldText': 'hello',
        'newText': 'hi',
      });
      expect(e1.ok, isTrue, reason: e1.output);
      expect(await target.readAsString(), 'hi world\n');

      final big = List.generate(1500, (i) => 'line-$i-${'x' * 800}').join('\n');
      expect(big.length, greaterThan(1024 * 1024));
      final bigFile = File(p.join(workspace.path, 'big.txt'));
      await bigFile.writeAsString(big);
      final e2 = await tools.execute('edit_file', {
        'path': 'big.txt',
        'oldText': 'line-0',
        'newText': 'boom',
      });
      expect(e2.ok, isFalse, reason: '超 1MB 编辑拒绝（fail-closed 不回归）');
      expect(e2.output, contains('1MB'));
    });

    test('源码断言：write/patch 域不再有无界 readAsString（回归锁）', () async {
      final writeSrc = File(
        'lib/ai/agent_tools_file_io_write.dart',
      ).readAsStringSync();
      final patchSrc = File(
        'lib/ai/agent_tools_file_io_patch.dart',
      ).readAsStringSync();
      expect(writeSrc.contains('readAsString('), isFalse,
          reason: 'B1：写探测/提交期重读必须走 _readBoundedText');
      expect(patchSrc.contains('readAsString('), isFalse,
          reason: 'B1：补丁提交期重读必须走 _readBoundedText');
    });
  });

  group('B2 trashRestore/move 提交期存在性复检', () {
    test('move：目标已存在拒绝且源保留（覆盖承诺不回归）', () async {
      await File(p.join(workspace.path, 'src.txt')).writeAsString('s');
      await File(p.join(workspace.path, 'dst.txt')).writeAsString('d');
      final r = await tools.execute('move_file', {
        'from': 'src.txt',
        'to': 'dst.txt',
      });
      expect(r.ok, isFalse, reason: r.output);
      expect(r.output, contains('目标已存在'));
      expect(await File(p.join(workspace.path, 'src.txt')).readAsString(), 's');
      expect(await File(p.join(workspace.path, 'dst.txt')).readAsString(), 'd');
    });

    test('源码断言：trashRestore 与 move 均含提交期存在性复检（回归锁）', () async {
      final src = File('lib/ai/agent_tools_file_ops.dart').readAsStringSync();
      expect(
        '目标已存在（提交期复检）'.allMatches(src).length,
        greaterThanOrEqualTo(2),
        reason: 'B2：trashRestore 与 move 的 rename 前必须各有一次存在性复检',
      );
    });
  });
}
