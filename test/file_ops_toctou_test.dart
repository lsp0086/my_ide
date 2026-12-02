import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:path/path.dart' as p;

/// B 节收尾回归：move/copy 建目录后二次 stat（B13）、
/// canonicalFileKey 解析失败显式 unresolved 前缀（B14）、
/// 语义检索 64KB/32MB 预算（B8，行为口径）。
void main() {
  late Directory workspace;
  late AgentTools tools;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('bops-');
    tools = AgentTools(rootPath: workspace.path);
  });

  tearDown(() async {
    if (await workspace.exists()) {
      await workspace.delete(recursive: true);
    }
  });

  test('B13：stat 快照不匹配时 move 拒绝（建目录后复检同口径）', () async {
    await File(p.join(workspace.path, 'src.txt')).writeAsString('v1');
    // 预览时刻的快照：拿当前 stat；随后外部替换内容（mtime/size 变化）。
    final stat = await FileStat.stat(p.join(workspace.path, 'src.txt'));
    final snapshot = FilePreview.statSnapshotOf(stat);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await File(p.join(workspace.path, 'src.txt')).writeAsString('v2-much-longer');
    final result = await tools.execute('move_file', {
      'from': 'src.txt',
      'to': 'dst.txt',
      'expectedSourceStat': snapshot,
    });
    expect(result.ok, isFalse, reason: '审批窗口内源被改必须拒绝移动');
    expect(result.output, contains('已变化'));
    expect(await File(p.join(workspace.path, 'src.txt')).exists(), isTrue);
  });

  test('B14：canonicalFileKey 解析失败带 unresolved: 前缀且不与已解析键撞', () {
    final real = p.join(workspace.path, 'a.txt');
    final resolvedKey = AgentTools.canonicalFileKey(real);
    expect(resolvedKey, isNotEmpty);
    expect(resolvedKey, isNot(startsWith('unresolved:')));
    // 同一真实路径两种词法别名应得同一键（解析成功路径）。
    final alias = p.join(workspace.path, '.', 'a.txt');
    expect(AgentTools.canonicalFileKey(alias), resolvedKey);
  });

  test('B8：语义检索跳过 64KB 以上大文档（行为）', () async {
    final big = File(p.join(workspace.path, 'big-doc.txt'));
    final small = File(p.join(workspace.path, 'small-doc.txt'));
    final buf = StringBuffer();
    for (var i = 0; i < 20000; i++) {
      buf.writeln('quantum flux capacitor tuning $i');
    }
    await big.writeAsString(buf.toString()); // ≈700KB > 64KB
    await small.writeAsString('quantum flux capacitor tuning manual\n');
    final result = await tools.execute('semantic_search', {
      'query': 'quantum flux capacitor',
    });
    expect(result.ok, isTrue);
    expect(result.output, contains('small-doc.txt'));
    expect(result.output, isNot(contains('big-doc.txt')),
        reason: '超 64KB 文档不参排');
  });

  group('B3 delete_file 审批窗口 stat 快照', () {
    test('窗口内被改动 → 拒绝删除（快照比对生效）', () async {
      final target = File(p.join(workspace.path, 'del.txt'));
      await target.writeAsString('v1');
      final stat = await FileStat.stat(target.path);
      final snapshot = FilePreview.statSnapshotOf(stat);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await target.writeAsString('v2-much-longer-content');
      final r = await tools.execute('delete_file', {
        'path': 'del.txt',
        'expectedTargetStat': snapshot,
      });
      expect(r.ok, isFalse, reason: '审批窗口内被改必须拒绝，避免误删新内容');
      expect(r.output, contains('已变化'));
      expect(await target.exists(), isTrue);
    });

    test('窗口内未被改动 → 正常删除；目标消失 → 幂等保留', () async {
      final target = File(p.join(workspace.path, 'del2.txt'));
      await target.writeAsString('stable');
      final stat = await FileStat.stat(target.path);
      final snapshot = FilePreview.statSnapshotOf(stat);
      final r = await tools.execute('delete_file', {
        'path': 'del2.txt',
        'expectedTargetStat': snapshot,
      });
      expect(r.ok, isTrue, reason: r.output);
      expect(await target.exists(), isFalse);
      // 幂等分支：快照仍在但目标已消失（断流重发场景）→ 幂等成功。
      final again = await tools.execute('delete_file', {
        'path': 'del2.txt',
        'expectedTargetStat': snapshot,
      });
      expect(again.ok, isTrue);
      expect(again.output, contains('幂等'));
    });
  });

  group('B16 删除预览 stat 摘要', () {
    test('>1MB 文件预览放行且不读全文，执行可删除', () async {
      final big = File(p.join(workspace.path, 'big.bin'));
      await big.writeAsString('x' * (1024 * 1024 + 128));
      final pv = await tools.preview('delete_file', {'path': 'big.bin'});
      expect(pv.ok, isTrue, reason: '预览改 stat 摘要后 >1MB 不再恒拒：${pv.output}');
      expect(pv.preview, isNotNull);
      expect(pv.preview!.statSnapshot, startsWith('stat:'));
      expect(pv.preview!.oldContent, startsWith('stat:'),
          reason: 'oldContent 为 stat 摘要而非全文');
      final r = await tools.execute('delete_file', {'path': 'big.bin'});
      expect(r.ok, isTrue, reason: r.output);
      expect(await big.exists(), isFalse);
    });

    test('小文件预览同为 stat 摘要（窗口内改动经 hash 复检可检出）', () async {
      final f = File(p.join(workspace.path, 'small.txt'));
      await f.writeAsString('v1');
      final pv = await tools.preview('delete_file', {'path': 'small.txt'});
      expect(pv.ok, isTrue);
      expect(pv.preview!.oldContent, startsWith('stat:'));
      // 窗口内改内容 → mtime/size 变化 → 复检 hash 失配语义由 stat 摘要承担。
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await f.writeAsString('v2-longer');
      final pv2 = await tools.preview('delete_file', {'path': 'small.txt'});
      expect(pv2.preview!.oldContent, isNot(pv.preview!.oldContent));
    });
  });

  group('B14 写链 canonical 键', () {
    test('尚不存在文件（create 场景）与已存在文件同键，不落 unresolved:', () {
      final abs = p.join(workspace.path, 'sub', 'new.txt');
      final beforeKey = AgentTools.canonicalFileKey(abs);
      expect(beforeKey, isNotEmpty);
      expect(
        beforeKey,
        isNot(startsWith('unresolved:')),
        reason: '父目录可解析时不存在文件应得稳定键（父目录 realpath + 剩余段）',
      );
      Directory(p.dirname(abs)).createSync(recursive: true);
      File(abs).writeAsStringSync('v1');
      final afterKey = AgentTools.canonicalFileKey(abs);
      expect(
        afterKey,
        beforeKey,
        reason: 'create 落盘前后同一路径必须同键，否则并发 create+edit 绕过同文件写串行',
      );
    });
  });

  test('B6 回收站跨盘回退：删源前重列差集补拷 + mtime/size 变化重拷（源码口径）', () {
    // EXDEV 跨盘 rename 失败无法在测试进程内确定性触发，按仓库既有
    // 口径断言：拷贝循环与删源之间必须有差集复检段（拷贝窗口内新增
    // 条目补拷；已有条目按 mtime/size 变化重拷，否则窗口内被改写的
    // 文件在回收站留旧版随后源被删即丢新内容）。
    final src = File('lib/ai/agent_tools_file_ops.dart').readAsStringSync();
    final deleteIdx = src.indexOf('await Directory(abs).delete(recursive: true);');
    expect(deleteIdx, greaterThan(0), reason: '回退路径删源语句存在');
    final markerIdx = src.indexOf('B6：拷贝窗口竞态');
    expect(markerIdx, greaterThan(0), reason: '删源前须有差集复检段');
    expect(markerIdx, lessThan(deleteIdx), reason: '复检段必须紧邻删源之前');
    // 复检段内含变化重拷判定与长度校验（fail-closed 口径）。
    final relist = src.substring(markerIdx, deleteIdx);
    expect(relist.contains('trashSecondRoundRecopyNeeded('), isTrue,
        reason: '已有条目按 mtime/size 变化重拷（回收站不留窗口内旧版）');
    expect(relist.contains('回收站备份不完整'), isTrue,
        reason: '补拷长度校验失败即中止删源');
    // 窗口起点先于拷贝取样：否则拷贝后、复检前被改的文件漏检。
    final windowIdx = src.indexOf('final copyWindowStart = DateTime.now();');
    final firstRoundIdx = src.indexOf('B9：链接本体用 Link.create 重建');
    expect(windowIdx, greaterThan(0));
    expect(firstRoundIdx, greaterThan(windowIdx),
        reason: 'copyWindowStart 在拷贝循环之前取样');
  });

  group('B6 补拷判定（纯函数）', () {
    final windowStart = DateTime(2026, 1, 1, 12);

    test('缺失/大小漂移/窗口内改动重拷，未变不重拷', () {
      expect(
        trashSecondRoundRecopyNeeded(
          dstExists: false,
          srcSize: 5,
          srcModified: windowStart,
          copyWindowStart: windowStart,
          dstSize: null,
        ),
        isTrue,
        reason: '回收站缺失条目照旧补拷',
      );
      expect(
        trashSecondRoundRecopyNeeded(
          dstExists: true,
          srcSize: 5,
          srcModified: windowStart,
          copyWindowStart: windowStart,
          dstSize: 9,
        ),
        isTrue,
        reason: '大小漂移即重拷（窗口内被改写常见形态）',
      );
      expect(
        trashSecondRoundRecopyNeeded(
          dstExists: true,
          srcSize: 5,
          srcModified: windowStart.add(const Duration(seconds: 1)),
          copyWindowStart: windowStart,
          dstSize: 5,
        ),
        isTrue,
        reason: '同长度的窗口内改动按 mtime 晚于窗口起点重拷（等长改动不留旧版）',
      );
      expect(
        trashSecondRoundRecopyNeeded(
          dstExists: true,
          srcSize: 5,
          srcModified: windowStart.subtract(const Duration(seconds: 1)),
          copyWindowStart: windowStart,
          dstSize: 5,
        ),
        isFalse,
        reason: '窗口前内容且大小一致：首轮已拷到，不重复拷贝',
      );
    });
  });

  test('B8：链接环（终点存在解析失败）canonical 键按 unresolved: 隔离', () {
    if (Platform.isWindows) return;
    // 链接环使 resolveSymbolicLinksSync 必然抛错（ELOOP）；悬空链在
    // Dart 实现下可解析到不存在目标不抛错，不构成解析失败场景。
    final a = Link(p.join(workspace.path, 'loop-a'));
    final b = Link(p.join(workspace.path, 'loop-b'));
    a.createSync(b.path);
    b.createSync(a.path);
    final key = AgentTools.canonicalFileKey(a.path);
    expect(key, startsWith('unresolved:'),
        reason: '终点存在但解析失败必须走未解析命名空间（不再父目录拼接标 resolved）');
  });

  test('B9：.my_idebackup 等相邻目录不再被快照跳过误伤（语义检索行为）', () async {
    final dir = Directory(p.join(workspace.path, '.my_idebackup'))
      ..createSync(recursive: true);
    await File(p.join(dir.path, 'notes.txt'))
        .writeAsString('quantumbackupmarker content');
    final r = await tools.execute('semantic_search', {
      'query': 'quantumbackupmarker',
    });
    expect(r.ok, isTrue);
    expect(r.output, contains('my_idebackup'),
        reason: 'startsWith(".my_ide") 误伤已修：备份目录文件参检');
  });
}
