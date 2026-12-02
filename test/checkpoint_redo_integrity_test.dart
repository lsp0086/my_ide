// 版本库完整性修复回归：redo 快照读异常不误删、checkpoint 重读 sha1 复核、
// memOnly 并回核验产物在盘、单文件回退重写事务 journal、redo 回滚权限位、
// myide-bak 崩溃残留回迁、回退同步删除漂移复检。
// 测试不写轮次标签（迭代规则），按能力命名。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('redo 快照读异常保留现场', () {
    test('apply 失败回滚时读 IO 异常的现存文件不被误删', () async {
      if (Platform.isWindows) {
        return; // chmod 000 语义仅 POSIX
      }
      final root = await Directory.systemTemp.createTemp('ck-snap-io-');
      final store = CheckpointStore();
      try {
        await store.bindProject(root.path);
        final txt = File(p.join(root.path, 's.txt'));
        await txt.writeAsString('s1');
        final m1 = await store.checkpoint(message: 'm1');
        expect(m1, isNotNull);
        await txt.writeAsString('s2');
        final m2 = await store.checkpoint(message: 'm2');
        expect(m2, isNotNull);
        // 回到 v1：工作区 s.txt='s1'，redo 保险入栈（patch 会把 s1 改回 s2）。
        await store.restoreWorkspaceTo(m1!.id);
        // 复检→快照窗口注入：s.txt 变为不可读（IO 异常，而非不存在）。
        var chmodDone = false;
        CheckpointStore.debugBeforeRedoSnapshotFile = (rel) async {
          if (rel == 's.txt' && !chmodDone) {
            chmodDone = true;
            await Process.run('chmod', ['000', txt.path]);
          }
        };
        // 快照读失败必须按"内容未知"保留现场；apply 因读失败抛错触发回滚，
        // 回滚不得把该现存文件删除（null=不存在的旧语义会误删）。
        await expectLater(store.redoLastRestore(), throwsA(anything));
        expect(await txt.exists(), isTrue,
            reason: '读 IO 异常的现存文件回滚时不得被误删');
        await Process.run('chmod', ['644', txt.path]);
        expect(await txt.readAsString(), 's1',
            reason: '保留现场且不被回滚覆盖为别的内容');
      } finally {
        CheckpointStore.debugBeforeRedoSnapshotFile = null;
        store.dispose();
        try {
          await Process.run('chmod', ['-R', 'u+rwX', root.path]);
          await root.delete(recursive: true);
        } catch (_) {}
      }
    });
  });

  group('redo 失败回滚保留权限位', () {
    test('+x 脚本回退后 mode 保留', () async {
      if (Platform.isWindows) {
        return; // POSIX mode 仅非 Windows
      }
      final root = await Directory.systemTemp.createTemp('ck-redo-mode-');
      final store = CheckpointStore();
      try {
        await store.bindProject(root.path);
        final sh = File(p.join(root.path, 'run.sh'));
        await sh.writeAsString('echo s1\n');
        await Process.run('chmod', ['755', sh.path]);
        final m1 = await store.checkpoint(message: 'm1');
        expect(m1, isNotNull);
        await sh.writeAsString('echo s2\n');
        // 二进制变更提供 redo patch 的 added 条目，删其 blob 即令 apply 失败。
        final bin = File(p.join(root.path, 'd.bin'));
        final binV2 = List<int>.generate(64, (i) => 255 - i);
        await bin.writeAsBytes(binV2);
        final m2 = await store.checkpoint(message: 'm2');
        expect(m2, isNotNull);
        // 回到 v1：run.sh='s1'（mode 0755 保持），d.bin 被删除。
        await store.restoreWorkspaceTo(m1!.id);
        // 0x1ED = 0o755（Dart 无八进制字面量）。
        expect((await sh.stat()).mode & 0xFFF, 0x1ED,
            reason: '前置：restore 本身保留 0755');
        // 删掉 d.bin 在 m2 的 blob → redo apply 报缺失，触发回滚。
        final treeM2 = jsonDecode(await File(p.join(
          root.path,
          '.my_ide',
          'versions',
          'trees',
          '${m2!.id}.json',
        )).readAsString()) as Map<String, dynamic>;
        final binHash =
            (treeM2['files'] as Map<String, dynamic>)['d.bin'] as String;
        await File(p.join(
          root.path,
          '.my_ide',
          'versions',
          'objects',
          'blobs',
          binHash.substring(0, 2),
          binHash.substring(2),
        )).delete();
        await expectLater(store.redoLastRestore(), throwsA(anything));
        // 回滚按快照写回 run.sh，必须按快照 mode 复原（tmp 默认 0644）。
        expect((await sh.stat()).mode & 0xFFF, 0x1ED,
            reason: '含 +x 的脚本经 redo 回滚重建后执行位不得丢失');
        expect(await sh.readAsString(), 'echo s1\n');
      } finally {
        store.dispose();
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      }
    });
  });

  group('checkpoint 重读 sha1 复核', () {
    test('capture→materialize 窗口篡改不落失配 diff、不污染 blob', () async {
      final root = await Directory.systemTemp.createTemp('ck-cap-recheck-');
      final store = CheckpointStore();
      try {
        await store.bindProject(root.path);
        final bin = File(p.join(root.path, 'd.bin'));
        // 全字节表保证二进制判定（解码必失败）。
        final bytes1 = List<int>.generate(256, (i) => i);
        final bytes2 = List<int>.generate(256, (i) => (i * 7 + 3) % 256);
        await bin.writeAsBytes(bytes1);
        var injected = false;
        CheckpointStore.debugBeforeCheckpointMaterialize = () async {
          if (!injected) {
            injected = true;
            await bin.writeAsBytes(bytes2);
          }
        };
        final cp = await store.checkpoint(message: 'm1');
        CheckpointStore.debugBeforeCheckpointMaterialize = null;
        expect(cp, isNotNull);
        final versions = p.join(root.path, '.my_ide', 'versions');
        final diff = jsonDecode(await File(
          p.join(versions, 'diffs', '${cp!.id}.json'),
        ).readAsString()) as Map<String, dynamic>;
        final changed = (diff['changes'] as List)
            .whereType<Map>()
            .where((e) => e['path'] == 'd.bin')
            .toList();
        expect(changed, isEmpty,
            reason: '重读内容与 tree hash 失配的 change 不得落盘');
        // 内容寻址不被污染：tree 记录 hash 对应 blob 仍是捕获期字节。
        final tree = jsonDecode(await File(
          p.join(versions, 'trees', '${cp.id}.json'),
        ).readAsString()) as Map<String, dynamic>;
        final hash =
            (tree['files'] as Map<String, dynamic>)['d.bin'] as String;
        final blob = File(p.join(
          versions,
          'objects',
          'blobs',
          hash.substring(0, 2),
          hash.substring(2),
        ));
        expect(await blob.readAsBytes(), bytes1);
      } finally {
        CheckpointStore.debugBeforeCheckpointMaterialize = null;
        store.dispose();
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      }
    });
  });

  group('memOnly 并回核验产物在盘', () {
    test('产物缺失的 memOnly 节点被剔除，不复活悬指', () async {
      final root = await Directory.systemTemp.createTemp('ck-memonly-');
      final store = CheckpointStore();
      try {
        await store.bindProject(root.path);
        final txt = File(p.join(root.path, 'a.txt'));
        await txt.writeAsString('v1');
        final m1 = await store.checkpoint(message: 'm1');
        expect(m1, isNotNull);
        final versions = p.join(root.path, '.my_ide', 'versions');
        // 模拟他窗 dropVersions 已落新 manifest（不含 m1）且产物已删；
        // 本窗内存仍持有 m1（tree 在 cache，链操作可用）。
        await File(p.join(versions, 'manifest.json'))
            .writeAsString('{"format":"cas-v2","checkpoints":[]}');
        await File(p.join(versions, 'trees', '${m1!.id}.json')).delete();
        // 本窗 checkpoint 触发 manifest 合并：m1 不得被旧内存复活。
        await txt.writeAsString('v2');
        final m2 = await store.checkpoint(message: 'm2');
        expect(m2, isNotNull);
        final merged = jsonDecode(await File(
          p.join(versions, 'manifest.json'),
        ).readAsString()) as Map<String, dynamic>;
        final ids = (merged['checkpoints'] as List)
            .map((e) => (e as Map)['id'])
            .toList();
        expect(ids, isNot(contains(m1.id)),
            reason: 'trees/<id>.json 已删的 memOnly 节点必须按已删剔除');
        expect(ids, contains(m2!.id));
      } finally {
        store.dispose();
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      }
    });

    test('产物在盘的 memOnly 节点仍正常并回（不误剔）', () async {
      final root = await Directory.systemTemp.createTemp('ck-memonly-ok-');
      final store = CheckpointStore();
      try {
        await store.bindProject(root.path);
        final txt = File(p.join(root.path, 'a.txt'));
        await txt.writeAsString('v1');
        final m1 = await store.checkpoint(message: 'm1');
        expect(m1, isNotNull);
        final versions = p.join(root.path, '.my_ide', 'versions');
        // 他窗已落新 manifest（不含 m1）但产物未删：并回是合法复活。
        await File(p.join(versions, 'manifest.json'))
            .writeAsString('{"format":"cas-v2","checkpoints":[]}');
        await txt.writeAsString('v2');
        final m2 = await store.checkpoint(message: 'm2');
        expect(m2, isNotNull);
        final merged = jsonDecode(await File(
          p.join(versions, 'manifest.json'),
        ).readAsString()) as Map<String, dynamic>;
        final ids = (merged['checkpoints'] as List)
            .map((e) => (e as Map)['id'])
            .toList();
        expect(ids, contains(m1!.id),
            reason: '产物在盘的节点必须照常并回，不得误剔');
        expect(ids, contains(m2!.id));
      } finally {
        store.dispose();
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      }
    });
  });

  group('单文件回退重写事务 journal', () {
    test('tree/diff 撕裂现场经 journal 重放以盘上 tree 重算 diff', () async {
      final root = await Directory.systemTemp.createTemp('ck-rewrite-');
      try {
        final txt = File(p.join(root.path, 'a.txt'));
        final other = File(p.join(root.path, 'b.txt'));
        await txt.writeAsString('v1');
        final sA = CheckpointStore();
        await sA.bindProject(root.path);
        final m1 = await sA.checkpoint(message: 'm1');
        expect(m1, isNotNull);
        await txt.writeAsString('v2');
        // b.txt 属 m2 added：单文件回退把它从 m2 改动里移除，restore 后缺失。
        await other.writeAsString('n2');
        final m2 = await sA.checkpoint(message: 'm2');
        expect(m2, isNotNull);
        final versions = p.join(root.path, '.my_ide', 'versions');
        final oldDiff =
            await File(p.join(versions, 'diffs', '${m2!.id}.json'))
                .readAsString();
        // 单文件回退 b.txt：m2 重写为 tree(b 移除)+diff(仅 a.txt)。
        expect(
          await sA.revertSingleFile(
            versionId: m2.id,
            relativePath: 'b.txt',
          ),
          isTrue,
        );
        // 模拟崩溃撕裂：tree 已新、diff 回旧内容、journal 在盘。
        await File(p.join(versions, 'diffs', '${m2.id}.json'))
            .writeAsString(oldDiff);
        await File(p.join(versions, 'commit.json')).writeAsString(jsonEncode({
          'id': m2.id,
          'prevId': m1!.id,
          'kind': 'rewrite',
          'at': DateTime.now().toIso8601String(),
        }));
        // 重启重放：必须以盘上 tree 重算该节点 diff 收尾。
        final sB = CheckpointStore();
        await sB.bindProject(root.path);
        final changes = await sB.changesOf(m2.id);
        expect(changes.map((e) => e.path), isNot(contains('b.txt')),
            reason: '重放后 diff 必须与盘上 tree 一致（旧 diff 的 b.txt 清除）');
        final diff = jsonDecode(await File(
          p.join(versions, 'diffs', '${m2.id}.json'),
        ).readAsString()) as Map<String, dynamic>;
        expect(diff['prevId'], m1.id);
        // 重建链不再受旧 diff 污染：按重放后链重建 m2 文本正确。
        await sB.restoreWorkspaceTo(m2.id);
        expect(await txt.readAsString(), 'v2');
        expect(await other.exists(), isFalse);
        sB.dispose();
      } finally {
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      }
    });

    test('revertSingleHunk 重写同样登记 rewrite journal（源码口径）', () {
      final src = File(
        'lib/version/checkpoint_store_revert.dart',
      ).readAsStringSync();
      expect(src.split("kind: 'rewrite'").length - 1, 2,
          reason: 'revertSingleFile 与 revertSingleHunk 都必须写 rewrite journal');
    });
  });

  group('myide-bak 崩溃残留', () {
    test('残留 bak 不进快照', () async {
      final root = await Directory.systemTemp.createTemp('ck-bak-snap-');
      final store = CheckpointStore();
      try {
        await store.bindProject(root.path);
        await File(p.join(root.path, 'a.txt')).writeAsString('x');
        await File(p.join(root.path, 'a.txt.myide-bak')).writeAsString('stale');
        final cp = await store.checkpoint(message: 'm1');
        expect(cp, isNotNull);
        expect(cp!.files, contains('a.txt'));
        expect(cp.files, isNot(contains('a.txt.myide-bak')),
            reason: '三步覆盖中间态侧车不得当工作区文件快照');
      } finally {
        store.dispose();
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      }
    });

    test('nonce 侧车 target 缺失时 bindProject 回迁，两全时丢弃', () async {
      final root = await Directory.systemTemp.createTemp('ck-bak-recover-');
      try {
        // 场景一：崩在 target→bak 后 tmp→target 前，target 缺失。
        // 侧车带 nonce 结构（回迁只认 `\.<micros>-<rand>` 段）。
        final victim = File(p.join(root.path, 'sub', 'a.txt'));
        await victim.parent.create(recursive: true);
        await victim.writeAsString('old-content');
        final nonceBak = File(
          p.join(root.path, 'sub', 'a.txt.1712345678901234-k3j2h9.myide-bak'),
        );
        await victim.rename(nonceBak.path);
        final store = CheckpointStore();
        await store.bindProject(root.path);
        expect(await victim.exists(), isTrue,
            reason: 'bindProject 必须回迁缺失 target 的 nonce 残留 bak');
        expect(await victim.readAsString(), 'old-content');
        expect(await nonceBak.exists(), isFalse);
        store.dispose();

        // 场景二：崩在 tmp→target 后删 bak 前，两全，bak 丢弃。
        final keep = File(p.join(root.path, 'b.txt'));
        await keep.writeAsString('fresh');
        await File(p.join(root.path, 'b.txt.1712345678901234-k3j2h9.myide-bak'))
            .writeAsString('stale');
        final store2 = CheckpointStore();
        await store2.bindProject(root.path);
        expect(await keep.readAsString(), 'fresh',
            reason: '两全时 target 保持新版内容');
        expect(
            await File(p.join(root.path, 'b.txt.1712345678901234-k3j2h9.myide-bak'))
                .exists(),
            isFalse, reason: '两全时 nonce 残留 bak 必须丢弃');
        store2.dispose();
      } finally {
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      }
    });

    test('固定名（无 nonce）残留不自动处理，bind 后原样保留', () async {
      // 固定名无法区分用户自建同名文件，自动回迁/丢弃此前会误删用户文件；
      // 现只留痕提示，文件保持原状交人工确认。
      final root = await Directory.systemTemp.createTemp('ck-bak-fixed-');
      try {
        final target = File(p.join(root.path, 'sub', 'a.txt'));
        await target.parent.create(recursive: true);
        await target.writeAsString('old-content');
        final fixedBak = File(p.join(root.path, 'sub', 'a.txt.myide-bak'));
        await fixedBak.writeAsString('user-own-bak');
        final bothBak = File(p.join(root.path, 'b.txt.myide-bak'));
        final bothTarget = File(p.join(root.path, 'b.txt'));
        await bothTarget.writeAsString('fresh');
        await bothBak.writeAsString('user-own-bak-2');
        final store = CheckpointStore();
        await store.bindProject(root.path);
        expect(await fixedBak.exists(), isTrue,
            reason: '固定名残留 target 缺失也不得自动回迁');
        expect(await fixedBak.readAsString(), 'user-own-bak');
        expect(await target.exists(), isTrue);
        expect(await bothBak.exists(), isTrue,
            reason: '固定名残留两全时也不得自动丢弃');
        expect(await bothTarget.readAsString(), 'fresh');
        store.dispose();
      } finally {
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      }
    });

    test('写/补丁通道带 nonce 的 .myide-bak 残留按 nonce 剥离回迁，不进快照', () async {
      final root = await Directory.systemTemp.createTemp('ck-bak-nonce-');
      try {
        // 写通道/补丁通道侧车名：`<target>.<micros>-<rand36>.myide-bak`。
        final nonce =
            '${DateTime.now().microsecondsSinceEpoch}-1a2b3c';
        // 场景一：原名含点号（a.b.txt）+ nonce——nonce 严格结构剥离，
        // 不把原名截短成 a.b。
        final dottedBak =
            File(p.join(root.path, 'a.b.txt.$nonce.myide-bak'));
        await dottedBak.writeAsString('dotted-old');
        final store = CheckpointStore();
        await store.bindProject(root.path);
        final dottedTarget = File(p.join(root.path, 'a.b.txt'));
        expect(await dottedTarget.exists(), isTrue,
            reason: '带 nonce 的残留 bak 必须剥 nonce 回迁到完整原名');
        expect(await dottedTarget.readAsString(), 'dotted-old');
        expect(await dottedBak.exists(), isFalse);
        store.dispose();

        // 场景二：快照排除——nonce 侧车不得当工作区文件收录。
        final residue =
            File(p.join(root.path, 'c.txt.$nonce.myide-bak'));
        await residue.writeAsString('stale');
        final store2 = CheckpointStore();
        await store2.bindProject(root.path);
        final cp = await store2.checkpoint(message: 'm1');
        expect(cp, isNotNull);
        expect(cp!.files, contains('c.txt'));
        expect(cp.files, isNot(contains('c.txt.$nonce.myide-bak')),
            reason: '统一后缀后带 nonce 的侧车同样不得进快照');
        // 回迁兜底也认它：target 缺失时恢复。
        expect(await File(p.join(root.path, 'c.txt')).exists(), isTrue,
            reason: 'bindProject 应把缺失 target 的 nonce 侧车回迁为 c.txt');
        store2.dispose();
      } finally {
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      }
    });
  });

  group('B13 redo 空 patch 不进栈', () {
    test('空数组/脏条全剔的条目跳过，labels/digests 与栈同齐', () async {
      final root = await Directory.systemTemp.createTemp('ck-redo-empty-');
      try {
        final versions = p.join(root.path, '.my_ide', 'versions');
        await Directory(versions).create(recursive: true);
        await File(p.join(versions, 'redo.json')).writeAsString(jsonEncode({
          'labels': ['空', '合法'],
          'patches': [
            <Map<String, dynamic>>[],
            [
              {'path': 'a.txt', 'type': 'modified', 'diff': ''},
            ],
          ],
          'baseDigests': ['d0', 'd1'],
        }));
        final store = CheckpointStore();
        await store.bindProject(root.path);
        try {
          expect(store.canRedo, isTrue);
          expect(store.redoLabels, ['合法'],
              reason: 'B13：空 patch 不进栈，labels 与 patches 同齐');
        } finally {
          store.dispose();
        }
      } finally {
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      }
    });
  });

  group('B9 增量重链只链受影响后继段', () {
    test('单文件回退：未受影响 diff 不重写（mtime 不变），后继重链到新前驱', () async {
      final root = await Directory.systemTemp.createTemp('ck-relink-incr-');
      final store = CheckpointStore();
      try {
        await store.bindProject(root.path);
        final a = File(p.join(root.path, 'a.txt'));
        final b = File(p.join(root.path, 'b.txt'));
        await a.writeAsString('v1');
        final m1 = await store.checkpoint(message: 'chore: m1', kind: 'manual');
        // m2 相对 m1 仅新增 b：去掉 b 后 m2 tree 与 m1 相同 → 节点删除。
        await b.writeAsString('b1');
        final m2 = await store.checkpoint(message: 'chore: m2', kind: 'manual');
        await a.writeAsString('v3');
        await b.writeAsString('b1');
        final m3 = await store.checkpoint(message: 'chore: m3', kind: 'manual');
        expect(m1, isNotNull);
        expect(m2, isNotNull);
        expect(m3, isNotNull);
        final versions = p.join(root.path, '.my_ide', 'versions');
        // 回退前把 diff 文件 mtime 压到旧时刻：重写必经 tmp+rename 刷新。
        final ancient = DateTime.fromMillisecondsSinceEpoch(1000000000000);
        for (final id in [m1!.id, m2!.id, m3!.id]) {
          await File(p.join(versions, 'diffs', '$id.json'))
              .setLastModified(ancient);
        }
        // 回退 m2 的 b.txt：b 在 m2 是 added → 去掉后与 m1 tree 相同 →
        // m2 节点删除；受影响后继 = m3（重链），m1 的 diff 不动。
        expect(
          await store.revertSingleFile(versionId: m2.id, relativePath: 'b.txt'),
          isTrue,
        );
        final m1Mtime = await File(
          p.join(versions, 'diffs', '${m1.id}.json'),
        ).stat();
        expect(m1Mtime.modified, ancient,
            reason: 'B9：未受影响节点的 diff 不得重写（mtime 保持旧值）');
        final m3Diff = jsonDecode(
          await File(p.join(versions, 'diffs', '${m3.id}.json'))
              .readAsString(),
        ) as Map<String, dynamic>;
        expect(m3Diff['prevId'], m1.id,
            reason: 'B9：m2 删除后 m3 的 diff 必须重链到新前驱 m1');
        final paths = (m3Diff['changes'] as List)
            .map((e) => (e as Map)['path'])
            .toSet();
        expect(paths, containsAll(['a.txt', 'b.txt']),
            reason: 'm3 diff 相对新前驱重算：a v1→v3、b added');
        // 链仍可重建（重写抹掉 m2 diff 的 b 文本由内容孤本 blob 兜底）。
        expect(await store.fileContentAt(m3.id, 'b.txt'), 'b1');
        expect(await store.fileContentAt(m3.id, 'a.txt'), 'v3');
      } finally {
        store.dispose();
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      }
    });

    test('单文件回退（重写分支）：后继 diff 相对改写后 tree 重算', () async {
      final root = await Directory.systemTemp.createTemp('ck-relink-rw-');
      final store = CheckpointStore();
      try {
        await store.bindProject(root.path);
        final a = File(p.join(root.path, 'a.txt'));
        final b = File(p.join(root.path, 'b.txt'));
        await a.writeAsString('v1');
        final m1 = await store.checkpoint(message: 'chore: m1', kind: 'manual');
        await a.writeAsString('v2');
        await b.writeAsString('b1');
        final m2 = await store.checkpoint(message: 'chore: m2', kind: 'manual');
        await a.writeAsString('v3');
        await b.writeAsString('b1');
        final m3 = await store.checkpoint(message: 'chore: m3', kind: 'manual');
        expect(m1, isNotNull);
        expect(m2, isNotNull);
        expect(m3, isNotNull);
        // 回退 m2 的 b.txt（a 仍在 m2 改过 → m2 节点重写不删除）；
        // 后继 m3 的 diff 必须相对改写后的 m2 tree 重算（b 变 added）。
        expect(
          await store.revertSingleFile(
            versionId: m2!.id,
            relativePath: 'b.txt',
          ),
          isTrue,
        );
        expect(store.checkpoints.any((e) => e.id == m2.id), isTrue,
            reason: '前置：m2 仍有 a 改动，节点保留');
        final changes = await store.changesOf(m3!.id);
        final bChange = changes.where((c) => c.path == 'b.txt').toList();
        expect(bChange, hasLength(1));
        expect(bChange.single.type, 'added',
            reason: 'B9：m3 的 b 改为相对重写后 m2（无 b）的 added');
        expect(
          await store.fileContentAt(m3.id, 'b.txt'),
          'b1',
          reason: '重链后链重建不撕裡',
        );
      } finally {
        store.dispose();
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      }
    });
  });

  group('A2-4 Redo 与 >2MB 直通互斥', () {
    test('含 >2MB 直通条目的 restore 后 redo 不误报漂移且可执行', () async {
      final root = await Directory.systemTemp.createTemp('ck-redo-big-');
      final store = CheckpointStore();
      try {
        await store.bindProject(root.path);
        final a = File(p.join(root.path, 'a.txt'));
        final b = File(p.join(root.path, 'b.txt'));
        await a.writeAsString('v1');
        await b.writeAsString('b1');
        final m1 = await store.checkpoint(message: 'm1');
        expect(m1, isNotNull);
        // a.txt 涨超 2MB：capture 跳过，checkpoint 直通沿用 m1 旧 hash 入树。
        final big = List<int>.generate(3 * 1024 * 1024, (i) => 65 + (i % 26));
        await a.writeAsBytes(big);
        await b.writeAsString('b2');
        final m2 = await store.checkpoint(message: 'm2');
        expect(m2, isNotNull);
        final versions = p.join(root.path, '.my_ide', 'versions');
        final treeM1 = jsonDecode(await File(
          p.join(versions, 'trees', '${m1!.id}.json'),
        ).readAsString()) as Map<String, dynamic>;
        final treeM2 = jsonDecode(await File(
          p.join(versions, 'trees', '${m2!.id}.json'),
        ).readAsString()) as Map<String, dynamic>;
        expect((treeM2['files'] as Map)['a.txt'],
            (treeM1['files'] as Map)['a.txt'],
            reason: '前置：直通条目沿用旧 hash 入 m2 树（构成键集不一致场景）');
        // 回到 m1：a.txt 超 2MB 被直通保护跳过（不覆写不删除），b 恢复 b1。
        final refused = await store.restoreWorkspaceTo(m1.id);
        expect(refused, isEmpty);
        expect(await a.exists(), isTrue);
        expect(await a.length(), greaterThan(2 * 1024 * 1024));
        expect(await b.readAsString(), 'b1');
        // 修复前：baseDigest 含直通条目旧 hash，而 redo 复检 capture 跳过
        // >2MB → 键集必不一致 → "恢复后工作区已被修改"误判，Redo 永久锁死。
        final label = await store.redoLastRestore();
        expect(label, isNotNull, reason: '含 >2MB 直通条目的 redo 必须可执行');
        expect(await b.readAsString(), 'b2', reason: 'redo 回放把 b 回放到 b2');
        expect(await a.length(), greaterThan(2 * 1024 * 1024),
            reason: '直通保护：redo 不动大文件');
        expect(store.canRedo, isFalse, reason: 'redo 成功后弹栈');
      } finally {
        store.dispose();
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      }
    });
  });

  group('A2-6 单文件回退先动盘后写史', () {
    test('动盘阶段 C7 漂移中止→历史（diff/tree）未变，修复漂移后重试成功', () async {
      final root = await Directory.systemTemp.createTemp('ck-a26-');
      final store = CheckpointStore();
      try {
        await store.bindProject(root.path);
        final a = File(p.join(root.path, 'a.txt'));
        final b = File(p.join(root.path, 'b.txt'));
        await a.writeAsString('v1');
        await b.writeAsString('b1');
        final m1 = await store.checkpoint(message: 'm1');
        await a.writeAsString('v2');
        await b.writeAsString('b2');
        final m2 = await store.checkpoint(message: 'm2');
        expect(m1, isNotNull);
        expect(m2, isNotNull);
        final versions = p.join(root.path, '.my_ide', 'versions');
        final diffPath = p.join(versions, 'diffs', '${m2!.id}.json');
        final treePath = p.join(versions, 'trees', '${m2.id}.json');
        final oldDiff = await File(diffPath).readAsString();
        final oldTree = await File(treePath).readAsString();
        // 注入：动盘（预演同步）写分支 C7 复检前篡改 a.txt → 漂移中止。
        var injected = false;
        CheckpointStore.debugBeforeRevertSyncWrite = (rel) async {
          if (rel == 'a.txt' && !injected) {
            injected = true;
            await a.writeAsString('tampered');
          }
        };
        try {
          await expectLater(
            store.revertSingleFile(versionId: m2.id, relativePath: 'a.txt'),
            throwsA(isA<StateError>()),
          );
        } finally {
          CheckpointStore.debugBeforeRevertSyncWrite = null;
        }
        // 历史未动：diff/tree 与回退前逐字节一致（修复前历史已重写，
        // diff 不再含 a.txt → changesOf 判"无该路径改动"→ 不可重试）。
        expect(await File(diffPath).readAsString(), oldDiff,
            reason: '动盘中止不得重写 diff');
        expect(await File(treePath).readAsString(), oldTree,
            reason: '动盘中止不得重写 tree');
        expect(store.checkpoints.any((e) => e.id == m2.id), isTrue,
            reason: '动盘中止不得摘除节点');
        // 修复漂移（恢复 a.txt 为已记录内容）后重试成功。
        await a.writeAsString('v2');
        expect(
          await store.revertSingleFile(versionId: m2.id, relativePath: 'a.txt'),
          isTrue,
        );
        expect(await a.readAsString(), 'v1', reason: '重试完成回退：a 恢复 v1');
        expect(await b.readAsString(), 'b2', reason: '未回退文件不受影响');
        final changes = await store.changesOf(m2.id);
        expect(changes.any((c) => c.path == 'a.txt'), isFalse,
            reason: '重试后 a.txt 已从 m2 改动中移除');
      } finally {
        store.dispose();
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      }
    });
  });

  group('回退同步删除漂移复检', () {
    test('备份后到删除前窗口漂移时中止删除，文件保留', () async {
      final root = await Directory.systemTemp.createTemp('ck-sync-drift-');
      final store = CheckpointStore();
      try {
        await store.bindProject(root.path);
        final a = File(p.join(root.path, 'a.txt'));
        final b = File(p.join(root.path, 'b.txt'));
        await a.writeAsString('v1');
        final m1 = await store.checkpoint(message: 'm1');
        expect(m1, isNotNull);
        await a.writeAsString('v2');
        await b.writeAsString('new');
        final m2 = await store.checkpoint(message: 'm2');
        expect(m2, isNotNull);
        // 留未记录漂移 → 回退先落安全备份（safetyId 非空，删除复检启用）。
        await File(p.join(root.path, 'c.txt')).writeAsString('drift');
        // 注入：删除复检前篡改 b.txt（备份→删除窗口无法定时命中）。
        CheckpointStore.debugBeforeRevertSyncDelete = (rel) async {
          if (rel == 'b.txt') {
            await b.writeAsString('tampered');
          }
        };
        await expectLater(
          store.revertSingleFile(versionId: m2!.id, relativePath: 'b.txt'),
          throwsA(isA<StateError>()),
        );
        expect(await b.exists(), isTrue,
            reason: '漂移场景必须中止删除，未记录改动不得无痕丢弃');
        expect(await b.readAsString(), 'tampered');
      } finally {
        CheckpointStore.debugBeforeRevertSyncDelete = null;
        store.dispose();
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      }
    });

    test('无漂移时正常删除（复检不误伤）', () async {
      final root = await Directory.systemTemp.createTemp('ck-sync-ok-');
      final store = CheckpointStore();
      try {
        await store.bindProject(root.path);
        final a = File(p.join(root.path, 'a.txt'));
        final b = File(p.join(root.path, 'b.txt'));
        await a.writeAsString('v1');
        final m1 = await store.checkpoint(message: 'm1');
        expect(m1, isNotNull);
        await a.writeAsString('v2');
        await b.writeAsString('new');
        final m2 = await store.checkpoint(message: 'm2');
        expect(m2, isNotNull);
        expect(
          await store.revertSingleFile(
            versionId: m2!.id,
            relativePath: 'b.txt',
          ),
          isTrue,
        );
        expect(await b.exists(), isFalse,
            reason: '无漂移时回退语义照常删除该文件');
        expect(await a.readAsString(), 'v2');
      } finally {
        store.dispose();
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      }
    });
  });
}
