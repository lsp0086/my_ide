import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// 文件/版本 IO 有界读与补丁解析安全回归：
/// - length 门与读取之间 TOCTOU 窗口内的文件膨胀不再全量进内存（快照/
///   提交预检/补丁规划三处，null 按超大分档）；
/// - unified diff hunk 体内 `+++` 行原文不再被当文件头断块静默截断；
/// - 单行超长截断按码点（runes）切，不产生孤立代理。
void main() {
  // 判断字符串是否含孤立代理对（高位代理未跟低位代理，或孤立低位代理）。
  bool hasLoneSurrogate(String s) {
    final units = s.codeUnits;
    for (var i = 0; i < units.length; i++) {
      final u = units[i];
      if (u >= 0xD800 && u <= 0xDBFF) {
        if (i + 1 >= units.length ||
            units[i + 1] < 0xDC00 ||
            units[i + 1] > 0xDFFF) {
          return true;
        }
        i++;
      } else if (u >= 0xDC00 && u <= 0xDFFF) {
        return true;
      }
    }
    return false;
  }

  group('readFileBounded 有界读原语', () {
    late Directory root;
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      root = await Directory.systemTemp.createTemp('bounded-prim-');
    });
    tearDown(() async {
      try {
        if (await root.exists()) await root.delete(recursive: true);
      } catch (_) {}
    });

    test('读入超过上限返回 null，未超限返回内容', () async {
      final f = File(p.join(root.path, 'big.bin'));
      await f.writeAsString('x' * (2 * 1024 * 1024 + 64));
      expect(
        await CheckpointStore.readFileBounded(f, 2 * 1024 * 1024),
        isNull,
        reason: '超过 2MB 上限返回 null（分档信号）',
      );
      expect(
        await CheckpointStore.readFileBounded(f, 4 * 1024 * 1024),
        isNotNull,
      );
      await expectLater(
        CheckpointStore.readFileBounded(File(p.join(root.path, 'nope')), 1024),
        throwsA(isA<FileSystemException>()),
        reason: 'IO 错误原样上抛（调用方按读失败口径处理）',
      );
    });
  });

  group('快照 capture：length 门后膨胀不进快照', () {
    late Directory root;
    late CheckpointStore store;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      root = await Directory.systemTemp.createTemp('bounded-cap-');
      store = CheckpointStore();
      await store.bindProject(root.path);
    });

    tearDown(() async {
      store.dispose();
      CheckpointStore.debugModifyAfterLengthGateForTest = null;
      try {
        if (await root.exists()) await root.delete(recursive: true);
      } catch (_) {}
    });

    test('length 门与读取之间追加到超限：该文件按超大分档跳过', () async {
      final small = File(p.join(root.path, 'small.txt'));
      final big = File(p.join(root.path, 'big.txt'));
      await small.writeAsString('hello');
      await big.writeAsString('tiny');
      // 注入：length 门通过后（读取前）把 big.txt 追加到超限——旧实现此
      // 窗口内 readAsBytes 全量进内存；现走有界读 null 分档。
      CheckpointStore.debugModifyAfterLengthGateForTest = (rel) async {
        if (rel != 'big.txt') return;
        CheckpointStore.debugModifyAfterLengthGateForTest = null;
        await big.writeAsString('x' * (2 * 1024 * 1024 + 64));
      };
      final info = await store.checkpoint(message: 'chore: 基线', kind: 'manual');
      expect(info, isNotNull);
      expect(info!.files, contains('small.txt'), reason: '正常文件照常入快照');
      expect(
        info.files,
        isNot(contains('big.txt')),
        reason: '门后膨胀文件按超大分档跳过，不进快照（也不 OOM）',
      );
    });
  });

  group('提交预检：length 门后膨胀按超大直通', () {
    late Directory root;
    late CheckpointStore store;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      root = await Directory.systemTemp.createTemp('bounded-commit-');
      store = CheckpointStore();
      await store.bindProject(root.path);
    });

    tearDown(() async {
      store.dispose();
      CheckpointStore.debugModifyAfterLengthGateForTest = null;
      try {
        if (await root.exists()) await root.delete(recursive: true);
      } catch (_) {}
    });

    test('恢复预检窗口内文件涨大：直通保现场，不被旧版本覆写', () async {
      final f = File(p.join(root.path, 'doc.txt'));
      await f.writeAsString('v1');
      final base = await store.checkpoint(message: 'chore: 基线', kind: 'manual');
      expect(base, isNotNull);
      await f.writeAsString('v2');
      final v2 = await store.checkpoint(message: 'chore: 第二版', kind: 'manual');
      expect(v2, isNotNull);

      // restore 流程对 doc.txt 的有界读前探测共 3 次（current 快照、复检
      // 快照、_commitOps 预检）；第 3 次即提交预检的"length 门→读取"窗口，
      // 此刻把文件追加到超限。旧实现 readAsBytes 全量进内存且照常覆写；
      // 现 null→超大分档→直通保现场。
      var probeCalls = 0;
      CheckpointStore.debugModifyAfterLengthGateForTest = (rel) async {
        if (rel != 'doc.txt') return;
        probeCalls++;
        if (probeCalls >= 3) {
          CheckpointStore.debugModifyAfterLengthGateForTest = null;
          await f.writeAsString('x' * (2 * 1024 * 1024 + 64));
        }
      };
      await store.restoreWorkspaceTo(base!.id);
      expect(probeCalls, greaterThanOrEqualTo(3), reason: '预检探测确已注入');
      expect(
        await f.length(),
        greaterThan(2 * 1024 * 1024),
        reason: '门后膨胀文件走超大直通：恢复不覆写用户大文件',
      );
    });
  });

  group('补丁规划：length 门后膨胀有界读拒绝', () {
    late Directory workspace;
    late AgentTools tools;

    setUp(() async {
      workspace = await Directory.systemTemp.createTemp('bounded-patch-');
      tools = AgentTools(rootPath: workspace.path);
      await File(p.join(workspace.path, 'a.txt')).writeAsString('aaa');
    });

    tearDown(() async {
      AgentTools.debugFileLengthProbeForTest = null;
      try {
        if (await workspace.exists()) await workspace.delete(recursive: true);
      } catch (_) {}
    });

    test('edit 规划期窗口内膨胀：规划失败不落盘', () async {
      final f = File(p.join(workspace.path, 'a.txt'));
      // 谎报小长度通过 1MB 门（模拟 length→read 窗口），随后文件已膨胀。
      AgentTools.debugFileLengthProbeForTest = (file) async {
        if (file.path.endsWith('a.txt')) {
          await file.writeAsString('x' * (1024 * 1024 + 64));
        }
        return 3;
      };
      final result = await tools.execute('apply_patch', {
        'patches': [
          {'path': 'a.txt', 'oldText': 'aaa', 'newText': 'AAA'},
        ],
      });
      expect(result.ok, isFalse);
      expect(result.output, contains('读取超限'));
      expect(
        await f.length(),
        greaterThan(1024 * 1024),
        reason: '膨胀内容未被旧片段改写（规划失败即不落盘）',
      );
    });

    test('delete 规划期窗口内膨胀：拒绝删除且原文件保留', () async {
      final f = File(p.join(workspace.path, 'a.txt'));
      AgentTools.debugFileLengthProbeForTest = (file) async {
        if (file.path.endsWith('a.txt')) {
          await file.writeAsString('x' * (1024 * 1024 + 64));
        }
        return 3;
      };
      final result = await tools.execute('apply_patch', {
        'patches': [
          {'path': 'a.txt', 'delete': true},
        ],
      });
      expect(result.ok, isFalse);
      expect(result.output, contains('读取超限'));
      expect(await f.exists(), isTrue, reason: '膨胀文件不得被删除');
    });
  });

  group('unified diff hunk 体内 +/- 行原文', () {
    late Directory workspace;
    late AgentTools tools;

    setUp(() async {
      workspace = await Directory.systemTemp.createTemp('diff-body-');
      tools = AgentTools(rootPath: workspace.path);
      await File(p.join(workspace.path, 'a.txt')).writeAsString('aaa');
      await File(
        p.join(workspace.path, 'b.txt'),
      ).writeAsString('bbb\n-- deleted-body');
    });

    tearDown(() async {
      try {
        if (await workspace.exists()) await workspace.delete(recursive: true);
      } catch (_) {}
    });

    test('体内 +++ 行按新增行原文处理：完整应用不静默截断', () async {
      // `+++ a/hunk-body-plus.txt` 是新增行（内容 `++ a/...`），此前被当
      // 第二文件头 break：hunk 被静默截断（ newText 为空甚至误判 delete）。
      final diff = [
        '--- a/a.txt',
        '+++ b/a.txt',
        '@@ -1,1 +1,3 @@',
        ' aaa',
        '+++ a/hunk-body-plus.txt',
        '+after plus line',
      ].join('\n');
      final result = await tools.execute('apply_patch', {
        'patches': [
          {'path': 'a.txt', 'diff': diff},
        ],
      });
      expect(result.ok, isTrue, reason: result.output);
      expect(
        await File(p.join(workspace.path, 'a.txt')).readAsString(),
        'aaa\n++ a/hunk-body-plus.txt\nafter plus line',
        reason: '新增行原文完整写入，无静默部分提交',
      );
    });

    test('体内 --- 行仍按删除行处理（不回归）', () async {
      // `--- deleted-body` = 删除前缀 `-` + 行原文 `-- deleted-body`。
      final diff = [
        '--- a/b.txt',
        '+++ b/b.txt',
        '@@ -1,2 +1,1 @@',
        ' bbb',
        '--- deleted-body',
      ].join('\n');
      final result = await tools.execute('apply_patch', {
        'patches': [
          {'path': 'b.txt', 'diff': diff},
        ],
      });
      expect(result.ok, isTrue, reason: result.output);
      expect(await File(p.join(workspace.path, 'b.txt')).readAsString(), 'bbb');
    });
  });

  group('单行超长截断按码点', () {
    late Directory workspace;
    late AgentTools tools;

    setUp(() async {
      workspace = await Directory.systemTemp.createTemp('clip-rune-');
      tools = AgentTools(rootPath: workspace.path);
    });

    tearDown(() async {
      try {
        if (await workspace.exists()) await workspace.delete(recursive: true);
      } catch (_) {}
    });

    test('2000+ 码点含 emoji 长行：截断不产生孤立代理', () async {
      // 前 2000 个 UTF-16 码元恰好切在第一个 emoji 的代理对中间——
      // substring 口径必产生孤立高位代理；码点口径截到完整 emoji。
      final content = '${'a' * 1999}${'😀' * 5}\nsecond';
      await File(p.join(workspace.path, 'emoji.txt')).writeAsString(content);
      final r = await tools.execute('read_file', {'path': 'emoji.txt'});
      expect(r.ok, isTrue, reason: r.output);
      final clipped = r.output
          .split('\n')
          .firstWhere((l) => l.contains('本行超长已截断'));
      final body = clipped.split('…').first;
      expect(body.runes.length, 2000, reason: '按码点截到 2000');
      expect(body.runes.last, 0x1F600, reason: '末码点是完整 emoji 而非半代理');
      expect(hasLoneSurrogate(clipped), isFalse, reason: '无孤立代理');
    });

    test('常规短行不截断、总长提示按字符数', () async {
      await File(p.join(workspace.path, 'short.txt')).writeAsString('ok\n');
      final r = await tools.execute('read_file', {'path': 'short.txt'});
      expect(r.ok, isTrue);
      expect(r.output.contains('本行超长已截断'), isFalse);
    });

    test('锚定块切片同口径收口到 _clipSingleLine（源码）', () {
      final src = File(
        'lib/ai/agent_tools_file_io_read.dart',
      ).readAsStringSync();
      // 单行裁剪只保留 1 处定义，并由统一的 _clipReadSlice 逐行调用；
      // 常规分页/全文/窗口/锚定四个输出分支都走切片预算。
      expect(
        RegExp(r'String _clipSingleLine\(').allMatches(src).length,
        1,
      );
      expect(src.contains('final line = _clipSingleLine(lines[i]);'), isTrue);
      expect(
        RegExp(r'_clipReadSlice\(lines,').allMatches(src).length,
        4,
      );
      expect(src.contains('line.runes.take(2000)'), isTrue);
      expect(
        src.contains('l.substring(0, 2000)'),
        isFalse,
        reason: 'UTF-16 码元截断已全部移除',
      );
    });
  });

  group('blob 读取有界与恢复父链 fail-closed', () {
    late Directory root;
    late CheckpointStore store;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      root = await Directory.systemTemp.createTemp('bounded-blob-');
      store = CheckpointStore();
      await store.bindProject(root.path);
    });

    tearDown(() async {
      store.dispose();
      try {
        if (await root.exists()) await root.delete(recursive: true);
      } catch (_) {}
    });

    test('crafted 超大 blob：fileContentAt 返回 null，不把全部字节读进内存', () async {
      const id = 'abcdef123456';
      final hash = 'a' * 40;
      final versions = p.join(root.path, '.my_ide', 'versions');
      await File(p.join(versions, 'trees', '$id.json')).writeAsString(
        jsonEncode({
          'id': id,
          'files': {'big.txt': hash},
        }),
      );
      final blob = File(p.join(versions, 'objects', 'blobs', 'aa', 'a' * 38));
      await blob.create(recursive: true);
      await blob.writeAsBytes(List<int>.filled(2 * 1024 * 1024 + 64, 0x41));
      expect(await store.fileContentAt(id, 'big.txt'), isNull);
      final src = File(
        'lib/version/checkpoint_store_blobs.dart',
      ).readAsStringSync();
      expect(
        src,
        contains('readFileBounded(file, cap)'),
        reason: 'blob 主读路径必须按字节有界读',
      );
      expect(
        src,
        isNot(contains('.take(cap + 1)')),
        reason: 'take 限的是块数不是字节数，会放大到 ~128MB',
      );
    });

    test('恢复侧父链上溯无 32 层提前放行（源码口径）', () {
      final src = File(
        'lib/version/checkpoint_store_restore.dart',
      ).readAsStringSync();
      expect(
        src,
        contains('while (true)'),
        reason: '父链必须一直上溯到根，不能固定 32 层后 return true',
      );
      expect(src, contains('depth++ > 512'), reason: '超深路径 fail-closed');
      expect(
        src,
        contains('if (parent == dir.path) return false'),
        reason: '到达文件系统根仍未见项目根即拒绝',
      );
    });
  });
}
