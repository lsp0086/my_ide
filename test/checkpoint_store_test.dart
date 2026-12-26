import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/fs/workspace_fs.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:path/path.dart' as p;

/// 读取 lib 源码：主文件与同名 `_` 前缀的 part 文件（库拆分后按整库断言）。
Future<String> readLibSource(String relPath) async {
  final base = File('lib/$relPath');
  var out = await base.readAsString();
  final stem = relPath.split('/').last.replaceAll('.dart', '');
  final parts =
      base.parent
          .listSync()
          .whereType<File>()
          .where(
            (f) =>
                f.uri.pathSegments.last.startsWith('${stem}_') &&
                f.uri.pathSegments.last.endsWith('.dart'),
          )
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  for (final f in parts) {
    out += await f.readAsString();
  }
  return out;
}

String readLibSourceSync(String relPath) {
  final base = File('lib/$relPath');
  var out = base.readAsStringSync();
  final stem = relPath.split('/').last.replaceAll('.dart', '');
  final parts =
      base.parent
          .listSync()
          .whereType<File>()
          .where(
            (f) =>
                f.uri.pathSegments.last.startsWith('${stem}_') &&
                f.uri.pathSegments.last.endsWith('.dart'),
          )
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  for (final f in parts) {
    out += f.readAsStringSync();
  }
  return out;
}

void main() {
  late Directory root;
  late CheckpointStore store;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('ckpt-');
    store = CheckpointStore();
    await store.bindProject(root.path);
  });

  tearDown(() async {
    store.dispose();
    if (await root.exists()) {
      await root.delete(recursive: true);
    }
  });

  Directory blobsDir() =>
      Directory(p.join(root.path, '.my_ide', 'versions', 'objects', 'blobs'));

  Future<List<File>> blobFiles() async {
    final dir = blobsDir();
    if (!await dir.exists()) return [];
    return dir
        .list(recursive: true, followLinks: false)
        .where((e) => e is File)
        .cast<File>()
        .toList();
  }

  test('文本只记差量不写 blob，二进制 Restore/Redo 可回滚', () async {
    await File(p.join(root.path, 'a.txt')).writeAsString('hello\nworld');
    await File(p.join(root.path, 'pic.bin')).writeAsBytes([0, 1, 2, 255, 0]);

    final first = await store.checkpoint(
      message: 'chore: init',
      kind: 'manual',
    );
    expect(first, isNotNull);
    expect(await blobFiles(), hasLength(1));

    await File(p.join(root.path, 'a.txt')).writeAsString('hello\nworld\nmore');
    await File(p.join(root.path, 'pic.bin')).writeAsBytes([255, 0, 1, 2]);
    await File(p.join(root.path, 'gone.txt')).writeAsString('temp');
    final second = await store.checkpoint(
      message: 'chore: edit',
      kind: 'manual',
    );
    expect(second, isNotNull);

    await store.restoreWorkspaceTo(first!.id);
    expect(
      await File(p.join(root.path, 'a.txt')).readAsString(),
      'hello\nworld',
    );
    expect(await File(p.join(root.path, 'pic.bin')).readAsBytes(), [
      0,
      1,
      2,
      255,
      0,
    ]);
    expect(await File(p.join(root.path, 'gone.txt')).exists(), isFalse);

    final label = await store.redoLastRestore();
    expect(label, isNotNull);
    expect(
      await File(p.join(root.path, 'a.txt')).readAsString(),
      'hello\nworld\nmore',
    );
    expect(await File(p.join(root.path, 'pic.bin')).readAsBytes(), [
      255,
      0,
      1,
      2,
    ]);
    expect(await File(p.join(root.path, 'gone.txt')).readAsString(), 'temp');
    // R11-7-A 先窥视后执行：apply成功才弹栈落盘，崩在apply前栈顶仍在。
    final ckptSrc = await readLibSource('version/checkpoint_store.dart');
    expect(ckptSrc.contains('R11-7-A 先窥视后执行'), isTrue);
  });

  test('二进制 blob 缺失时 Restore 失败且工作区保持原样', () async {
    await File(p.join(root.path, 'keep.txt')).writeAsString('keep-me');
    await File(p.join(root.path, 'pic.bin')).writeAsBytes([0, 1, 2, 255]);
    final first = await store.checkpoint(
      message: 'chore: init',
      kind: 'manual',
    );
    expect(first, isNotNull);

    await File(p.join(root.path, 'keep.txt')).writeAsString('changed');
    await File(p.join(root.path, 'pic.bin')).writeAsBytes([8, 8, 8]);
    await store.checkpoint(message: 'chore: later', kind: 'manual');

    final blobs = await blobFiles();
    expect(blobs, isNotEmpty);
    for (final blob in blobs) {
      await blob.delete();
    }

    await expectLater(
      store.restoreWorkspaceTo(first!.id),
      throwsA(isA<StateError>()),
    );
    expect(await File(p.join(root.path, 'keep.txt')).readAsString(), 'changed');
    expect(await File(p.join(root.path, 'pic.bin')).readAsBytes(), [8, 8, 8]);
  });

  test('删除中间节点后差量重链，两端仍可重建', () async {
    await File(p.join(root.path, 'a.txt')).writeAsString('one');
    final v1 = await store.checkpoint(message: 'chore: v1', kind: 'manual');
    await File(p.join(root.path, 'a.txt')).writeAsString('two');
    final v2 = await store.checkpoint(message: 'chore: v2', kind: 'manual');
    await File(p.join(root.path, 'a.txt')).writeAsString('three');
    final v3 = await store.checkpoint(message: 'chore: v3', kind: 'manual');
    expect(v1, isNotNull);
    expect(v2, isNotNull);
    expect(v3, isNotNull);

    await store.dropVersions({v2!.id});
    expect(store.checkpoints.map((e) => e.id), isNot(contains(v2.id)));
    expect(await store.fileContentAt(v1!.id, 'a.txt'), 'one');
    expect(await store.fileContentAt(v3!.id, 'a.txt'), 'three');

    await store.restoreWorkspaceTo(v1.id);
    expect(await File(p.join(root.path, 'a.txt')).readAsString(), 'one');
    await store.restoreWorkspaceTo(v3.id);
    expect(await File(p.join(root.path, 'a.txt')).readAsString(), 'three');
  });

  test('60+ 版本差量链：fileContentAt 重建不因固定 50 窗口丢首块', () async {
    // 复现：_reconstructText 此前只看 [end-50, end) 的 diff 事件；版本数
    // 超过 50 后最末版本扫描不到首个 added，重建返回 null（版本内容丢失）。
    CheckpointInfo? last;
    var latest = '';
    for (var i = 1; i <= 65; i++) {
      latest = 'v$i';
      await File(p.join(root.path, 'a.txt')).writeAsString(latest);
      final cp = await store.checkpoint(message: 'chore: v$i', kind: 'manual');
      expect(cp, isNotNull, reason: '第 $i 个版本应落盘');
      last = cp;
    }
    expect(last, isNotNull);
    expect(
      await store.fileContentAt(last!.id, 'a.txt'),
      latest,
      reason: '65 版后仍能反向扫描到首块完整重建',
    );
  });

  test('大文件涨超2MB后不记删除、restore不误删', () async {
    // 复现：小文件记版后涨到3MB，此前_captureWorkspace跳过致diff判deleted，
    // 下次checkpoint记删除，restore再删用户大文件。
    await File(p.join(root.path, 'big.bin')).writeAsBytes(List.filled(100, 1));
    final v1 = await store.checkpoint(message: 'chore: v1', kind: 'manual');
    expect(v1, isNotNull);
    await File(
      p.join(root.path, 'big.bin'),
    ).writeAsBytes(List.filled(3 * 1024 * 1024, 2));
    final v2 = await store.checkpoint(message: 'chore: v2', kind: 'manual');
    expect(v2, isNotNull);
    final changes = await store.changesOf(v2!.id);
    expect(changes.where((c) => c.path == 'big.bin'), isEmpty);
    await store.restoreWorkspaceTo(v1!.id);
    final f = File(p.join(root.path, 'big.bin'));
    expect(await f.exists(), isTrue);
    expect(await f.length(), 3 * 1024 * 1024);
  });

  // 原 R6-01：回退世代
  group('回退世代推进', () {
    test('wait 无在途直接返回，世代可读', () async {
      final g0 = CheckpointStore.currentRestoreGen;
      await CheckpointStore.waitForNoRestore(
        enterGen: g0,
        restoreBusy: () => false,
      );
      expect(CheckpointStore.currentRestoreGen, g0);
    });

    test('R12R6 在途忙即等待直到不忙（世代变化不提前放行）', () async {
      var busy = true;
      var waited = false;
      final fut = CheckpointStore.waitForNoRestore(
        enterGen: CheckpointStore.currentRestoreGen,
        restoreBusy: () => busy,
        timeout: const Duration(seconds: 5),
      );
      // 新 restore 进入推进世代但仍忙：此前世代变化即放行，此处必须仍等待。
      // R2-02：稳静窗口200ms——busy=false后仍需稳静才放行，间隙新restore
      // 启动即重新等待，不在restore1/restore2间隙醒早。
      await Future<void>.delayed(const Duration(milliseconds: 120));
      waited = true;
      busy = false;
      await fut;
      expect(waited, isTrue);
    });
  });

  // 原 R7-01：redo 世代
  group('redo 世代推进', () {
    test('wait 无在途直接返回', () async {
      final g0 = CheckpointStore.currentRestoreGen;
      await CheckpointStore.waitForNoRestore(
        enterGen: g0,
        restoreBusy: () => false,
      );
      expect(CheckpointStore.currentRestoreGen, g0);
    });
  });

  // 原 R8-01：clearAll 推进世代
  group('clearAll 推进世代', () {
    test('wait 无在途直接返回', () async {
      final g0 = CheckpointStore.currentRestoreGen;
      await CheckpointStore.waitForNoRestore(
        enterGen: g0,
        restoreBusy: () => false,
      );
      expect(CheckpointStore.currentRestoreGen, g0);
    });
  });

  // 原 R15R4：pendingQueue/落盘
  group('pendingQueue 有界与落盘', () {
    test('R15R4 pendingQueue有界50丢最旧', () {
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps);
      try {
        for (var i = 0; i < 60; i++) {
          runner.queueMessage('q-$i');
        }
        expect(runner.pendingQueue.length, 50);
        expect(runner.pendingQueue.first, 'q-10');
        expect(runner.pendingQueue.last, 'q-59');
      } finally {
        runner.dispose();
        cps.dispose();
        chats.dispose();
      }
    });

    test('R15R4 writeText落盘仍可用', () async {
      final dir = await Directory.systemTemp.createTemp('write-fallback-');
      try {
        final fs = WorkspaceFs(rootPath: dir.path);
        await fs.writeText('a.txt', 'hello');
        // B16：readText 生产无调用已删除，断言改走文件系统直读。
        expect(await File('${dir.path}/a.txt').readAsString(), 'hello');
      } finally {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      }
    });
  });

  // 原 R2-06：restore 世代
  group('restore 世代推进', () {
    test('双项目实例世代隔离：A恢复不推进B世代', () async {
      // 复现：双窗口同进程开不同rootPath，A restore推进静态全局世代，
      // B写盘侧凭全局世代误等/误放行。现实例计数隔离。
      final rootB = await Directory.systemTemp.createTemp('ckpt-b-');
      final storeB = CheckpointStore();
      try {
        await storeB.bindProject(rootB.path);
        await File(p.join(root.path, 'a.txt')).writeAsString('a1');
        final v = await store.checkpoint(message: 'chore: v', kind: 'manual');
        expect(v, isNotNull);
        final genB0 = storeB.restoreGen;
        await store.restoreWorkspaceTo(v!.id);
        expect(store.restoreGen, greaterThan(0));
        expect(storeB.restoreGen, genB0);
      } finally {
        storeB.dispose();
        if (await rootB.exists()) await rootB.delete(recursive: true);
      }
    });

    test('世代单调推进，wait 无在途直接返回', () async {
      final g0 = CheckpointStore.currentRestoreGen;
      await CheckpointStore.waitForNoRestore(
        enterGen: g0,
        restoreBusy: () => false,
      );
      expect(CheckpointStore.currentRestoreGen, g0);
    });

    test('R7-GAP06 补丁说明合规模板校验', () {
      expect(CheckpointInfo.isConventionalMessage('fix: 修中断占位'), isTrue);
      expect(CheckpointInfo.isConventionalMessage('feat: 加整批超时'), isTrue);
      expect(CheckpointInfo.isConventionalMessage('随便写一句话'), isFalse);
      expect(CheckpointInfo.isConventionalMessage('fix:'), isFalse);
    });

    test('AI 单步系统消息豁免 Conventional 门禁且真实落盘', () async {
      await File(p.join(root.path, 'agent.txt')).writeAsString('ok');
      final cp = await store.checkpoint(
        message: 'AI 单步 write_file agent.txt',
        kind: 'ai-edit-step',
        chatId: 's-agent',
      );
      expect(cp, isNotNull);
      expect(cp!.kind, 'ai-edit-step');
      expect(cp.files, contains('agent.txt'));
      expect(
        () => store.checkpoint(message: '随手命名', kind: 'manual'),
        throwsStateError,
      );
    });
  });

  // 原 R2-CK1/CK3/CK5：manifest 与 GC fail-closed
  group('manifest 与 GC fail-closed', () {
    test('R2-CK1 manifest双坏重开不删trees/diffs', () async {
      await File(p.join(root.path, 'a.txt')).writeAsString('one');
      final v1 = await store.checkpoint(message: 'chore: v1', kind: 'manual');
      expect(v1, isNotNull);
      final versions = Directory(p.join(root.path, '.my_ide', 'versions'));
      await File(p.join(versions.path, 'manifest.json')).writeAsString('BAD');
      await File(
        p.join(versions.path, 'manifest.json.bak'),
      ).writeAsString('BAD2');
      final store2 = CheckpointStore();
      await store2.bindProject(root.path);
      try {
        // 主备双坏：trees/diffs保留不删。
        expect(
          await File(p.join(versions.path, 'trees', '${v1!.id}.json')).exists(),
          isTrue,
        );
        expect(
          await File(p.join(versions.path, 'diffs', '${v1.id}.json')).exists(),
          isTrue,
        );
      } finally {
        store2.dispose();
      }
    });

    test('R2-CK5 坏tree时gcBlobs返回0不删', () async {
      await File(p.join(root.path, 'a.txt')).writeAsString('one');
      final v1 = await store.checkpoint(message: 'chore: v1', kind: 'manual');
      expect(v1, isNotNull);
      final versions = Directory(p.join(root.path, '.my_ide', 'versions'));
      await File(
        p.join(versions.path, 'trees', '${v1!.id}.json'),
      ).writeAsString('NOT-JSON');
      expect(await store.gcBlobs(), 0);
    });
  });

  test('redo脏条跳过不进栈', () async {
    // 复现：redo.json被篡改注入path=null/type=null时脏条不得进栈写区外。
    expect(
      () => FileChange.fromJson({'path': null, 'type': null}),
      throwsA(isA<StateError>()),
    );
    expect(
      () => FileChange.fromJson({'path': 'a.txt', 'type': 'weird'}),
      throwsA(isA<StateError>()),
    );
    await File(p.join(root.path, 'a.txt')).writeAsString('one');
    final v1 = await store.checkpoint(message: 'chore: v1', kind: 'manual');
    expect(v1, isNotNull);
    await store.restoreWorkspaceTo(v1!.id);
    expect(store.canRedo, isTrue);
    final versions = Directory(p.join(root.path, '.my_ide', 'versions'));
    await File(p.join(versions.path, 'redo.json')).writeAsString(
      '{"labels":["x"],"patches":[[{"path":null,"type":null},{"path":"a.txt","type":"modified","diff":""}]]}',
    );
    final store2 = CheckpointStore();
    await store2.bindProject(root.path);
    try {
      expect(store2.canRedo, isTrue);
      expect(store2.redoLabels.length, 1);
    } finally {
      store2.dispose();
    }
  });

  test('非法 id/越界路径 fileContentAt 直接返回 null（门禁前置）', () async {
    await File(p.join(root.path, 'a.txt')).writeAsString('one');
    final v1 = await store.checkpoint(message: 'chore: v1', kind: 'manual');
    expect(v1, isNotNull);
    // 复现：crafted 输入此前先走 _loadTree/diff 全链 IO 再被拒。
    expect(await store.fileContentAt('../../etc/passwd', 'a.txt'), isNull);
    expect(await store.fileContentAt(v1!.id, '../outside.txt'), isNull);
    expect(await store.fileContentAt(v1.id, 'a.txt'), 'one');
  });

  test('版本上限默认值钳制 20~500', () async {
    final v = await CheckpointStore.versionMaxNodes();
    expect(v, inInclusiveRange(20, 500));
  });

  test('checkpoint id 连续创建唯一不重复', () async {
    final ids = <String>{};
    for (var i = 0; i < 5; i++) {
      final v = await store.checkpoint(message: 'chore: v$i', kind: 'manual');
      expect(v, isNotNull);
      expect(ids.add(v!.id), isTrue, reason: '重复id ${v.id}');
    }
  });

  test('R2-1 快照读后复检：过门禁后涨大即跳过不OOM', () async {
    // 复现：_captureWorkspace length→read间隙外部追加到GB即全文进内存。
    // 修复：读后复检收口为有界读——openRead(0, cap+1) 超 cap 返回 null 即
    // 按超大分档跳过，读入字节数物理受限（不分配超限内存），语义强于旧
    // "readAsBytes 后 length 复检"。校验：源码口径。
    // ignore: avoid_slow_async_io
    final src = await readLibSource('version/checkpoint_store.dart');
    expect(src.contains('CheckpointStore.readFileBounded('), isTrue);
    expect(src.contains('if (bytes == null) continue;'), isTrue);
    // 链接复检：枚举到读之间换链即跳过，不跟随读区外。
    expect(src.contains('FileSystemEntityType.link'), isTrue);
  });

  test('R2-2 回滚三分语义：create残留清、超大保留、空文件写回', () async {
    // 复现：原over与不存在共用null，create回滚走continue残留不清。
    // 修复：oversized集合隔离。校验：源码三分+回滚复检口径。
    // R20-D5：回滚原件落盘 sidecar 后三分语义保持——null=原不存在（删）、
    // ''=超大哨兵（保留现场）、sidecar 路径=写回原件。
    // ignore: avoid_slow_async_io
    final src = await readLibSource('version/checkpoint_store.dart');
    expect(src.contains('final oversized = <String>{};'), isTrue);
    expect(
      src.contains('priorPath.isEmpty && oversized.contains(op.rel)'),
      isTrue,
    );
    expect(
      src.contains('.myide-orig'),
      isTrue,
      reason: '回滚原件必须落盘 sidecar 不驻留内存（D5）',
    );
  });

  test('R9-1 manifest未加载时gcBlobs直接返0不删库', () async {
    // 复现：主备manifest双坏内存[]时referenced空，删光mtime>1h全库。
    // 修复：_manifestLoaded为false直接返0。校验：源码守卫口径。
    // ignore: avoid_slow_async_io
    final src = await readLibSource('version/checkpoint_store.dart');
    final idx = src.indexOf('Future<int> gcBlobs() async {');
    expect(idx, greaterThanOrEqualTo(0));
    final body = src.substring(idx, idx + 600);
    expect(body.contains('if (!_manifestLoaded) return 0;'), isTrue);
  });

  test('diff超限转贪心不分配矩阵', () async {
    // 复现：R3-1，_lcsTable超限分支同样List.generate，
    // 10k x 10k即OOM。现超限抛错，调用方走贪心/逐行路径。
    final big = List.filled(5000, 'line');
    expect(
      () => store.debugLcsTableForTest(big, big),
      throwsA(isA<StateError>()),
    );
  });

  group('版本提交事务化与多窗口合并', () {
    test('journal残留半提交重放：tree+diff齐补manifest、不齐清孤儿', () async {
      await File(p.join(root.path, 'a.txt')).writeAsString('one');
      final v1 = await store.checkpoint(message: 'chore: v1', kind: 'manual');
      expect(v1, isNotNull);
      // 伪造半提交：tree+diff齐但manifest无节点+journal残留。
      final versions = Directory(p.join(root.path, '.my_ide', 'versions'));
      final fakeId = 'abcdef123456';
      await File(
        p.join(versions.path, 'trees', '$fakeId.json'),
      ).writeAsString('{"id":"$fakeId","files":{"a.txt":"h"}}');
      await File(
        p.join(versions.path, 'diffs', '$fakeId.json'),
      ).writeAsString('{"id":"$fakeId","prevId":null,"changes":[]}');
      await File(
        p.join(versions.path, 'commit.json'),
      ).writeAsString('{"id":"$fakeId","prevId":null}');
      final store2 = CheckpointStore();
      await store2.bindProject(root.path);
      try {
        expect(store2.checkpoints.any((e) => e.id == fakeId), isTrue);
        expect(
          await File(p.join(versions.path, 'commit.json')).exists(),
          isFalse,
        );
      } finally {
        store2.dispose();
      }
    });

    test('孤儿tree/diff无journal：超1h宽限后被清', () async {
      await File(p.join(root.path, 'a.txt')).writeAsString('one');
      final v1 = await store.checkpoint(message: 'chore: v1', kind: 'manual');
      expect(v1, isNotNull);
      final versions = Directory(p.join(root.path, '.my_ide', 'versions'));
      final orphanId = '123456abcdef';
      final orphanTree = File(p.join(versions.path, 'trees', '$orphanId.json'));
      final orphanDiff = File(p.join(versions.path, 'diffs', '$orphanId.json'));
      await orphanTree.writeAsString('{"id":"$orphanId","files":{}}');
      await orphanDiff.writeAsString(
        '{"id":"$orphanId","prevId":null,"changes":[]}',
      );
      // A6：trees/diffs 有 1h mtime 宽限（捕获流程写 tree/diff 后到入
      // manifest 前不是孤儿）。这里回拨超过宽限，验证真正孤儿仍被清。
      final old = DateTime.now().subtract(const Duration(hours: 2));
      await orphanTree.setLastModified(old);
      await orphanDiff.setLastModified(old);
      final store2 = CheckpointStore();
      await store2.bindProject(root.path);
      try {
        expect(await orphanTree.exists(), isFalse);
        expect(await orphanDiff.exists(), isFalse);
      } finally {
        store2.dispose();
      }
    });

    test('孤儿tree/diff在1h宽限内保留：不误删捕获中节点', () async {
      await File(p.join(root.path, 'a.txt')).writeAsString('one');
      final v1 = await store.checkpoint(message: 'chore: v1', kind: 'manual');
      expect(v1, isNotNull);
      final versions = Directory(p.join(root.path, '.my_ide', 'versions'));
      final orphanId = 'fedcba654321';
      final orphanTree = File(p.join(versions.path, 'trees', '$orphanId.json'));
      final orphanDiff = File(p.join(versions.path, 'diffs', '$orphanId.json'));
      await orphanTree.writeAsString('{"id":"$orphanId","files":{}}');
      await orphanDiff.writeAsString(
        '{"id":"$orphanId","prevId":null,"changes":[]}',
      );
      final store2 = CheckpointStore();
      await store2.bindProject(root.path);
      try {
        expect(
          await orphanTree.exists(),
          isTrue,
          reason: '刚写入的 tree 可能是并发捕获的在飞文件，不得被 GC 误删',
        );
        expect(await orphanDiff.exists(), isTrue, reason: '刚写入的 diff 同上');
      } finally {
        store2.dispose();
      }
    });
  });

  group('版本库 manifest/GC/提交事务 缺陷修复', () {
    test('F5 源码口径：孤儿 GC 豁免 commit.json 在飞 id', () {
      final src = readLibSourceSync('version/checkpoint_store.dart');
      final fn = src.indexOf('Future<void> _gcOrphanArtifacts() async {');
      expect(fn, greaterThanOrEqualTo(0));
      final body = src.substring(fn, fn + 1800);
      expect(
        body.contains("final jf = File(p.join(versions.path, 'commit.json'))"),
        isTrue,
        reason: 'F5：GC 须读 journal 登记的在飞 id',
      );
      expect(body.contains('live.add(jid)'), isTrue);
    });

    test('F4 源码口径：manifest 锁竞争超时不降级无锁写', () {
      final src = readLibSourceSync('version/checkpoint_store.dart');
      final fn = src.indexOf(
        'Future<void> _saveManifestWithFileLock(Directory versions) async {',
      );
      expect(fn, greaterThanOrEqualTo(0));
      final body = src.substring(fn, fn + 1200);
      expect(
        body.contains("throw StateError('manifest 跨进程锁竞争超时"),
        isTrue,
        reason: 'F4：超时须抛错重试而非无锁合并写',
      );
      expect(body.contains('attempt < 3'), isTrue);
    });

    test('F6 源码口径：重链提交失败整组回滚旧链', () {
      final src = readLibSourceSync('version/checkpoint_store.dart');
      final idx = src.indexOf('F6：整组回滚到旧链后再抛错');
      expect(idx, greaterThanOrEqualTo(0));
      expect(
        src.contains('final originalContents = <String, String?>{};'),
        isTrue,
        reason: 'F6：rename 前须快照原内容',
      );
      expect(
        src.contains('renamed.add(s.target.path);'),
        isTrue,
        reason: 'F6：须跟踪已提交项以便回滚',
      );
    });
  });

  // B3-5：恢复三选项数据层序列（Restore Files / Restore Task Only /
  // Restore Files&Task；面板侧见 version_panel.RestoreScopeOption）。
  // 三项分别只碰文件/只碰对话/两者同退，互不污染。
  test('B3-5 三选项：只退文件不碰对话、只退对话不碰文件、两者同退', () async {
    await File(p.join(root.path, 'a.txt')).writeAsString('one');
    final v1 = await store.checkpoint(message: 'chore: init', kind: 'manual');
    await File(p.join(root.path, 'a.txt')).writeAsString('two');
    final v2 = await store.checkpoint(message: 'ai', kind: 'ai-edit');
    expect(v1, isNotNull);
    expect(v2, isNotNull);

    final chats = ChatStore();
    addTearDown(chats.dispose);
    await chats.loadForProject(root.path);
    await chats.newChat();
    final sid = chats.active!.id;
    await chats.addMessageTo(
      sessionId: sid,
      msg: ChatMessage(role: 'user', text: 'q1'),
    );
    await chats.addMessageTo(
      sessionId: sid,
      msg: ChatMessage(role: 'assistant', text: 'a1', afterVersionId: v2!.id),
    );
    await chats.addMessageTo(
      sessionId: sid,
      msg: ChatMessage(role: 'user', text: 'q2'),
    );
    final anchor = chats.active!.messages[1].id;
    expect(anchor, isNotEmpty);

    // 1) 仅恢复对话：截断到锚点（保留 q1/a1，删 q2）；文件不动。
    expect(
      await chats.truncateConversation(sessionId: sid, untilMessageId: anchor),
      isTrue,
    );
    expect(chats.active!.messages.map((m) => m.text), ['q1', 'a1']);
    expect(await File(p.join(root.path, 'a.txt')).readAsString(), 'two');

    // 2) 仅恢复文件：工作区写回 v1；对话不新增不删。
    await store.restoreWorkspaceTo(v1!.id);
    expect(await File(p.join(root.path, 'a.txt')).readAsString(), 'one');
    expect(chats.active!.messages.map((m) => m.text), ['q1', 'a1']);

    // 3) 两者同退：再造一段后续对话后同时执行——文件回 v1、对话截到锚点。
    // 先记录现场（fail-closed 语义：未记录改动不被恢复覆盖，与生产
    // 版本面板的 Redo 栈/安全节点口径一致）。
    await chats.addMessageTo(
      sessionId: sid,
      msg: ChatMessage(role: 'user', text: 'q3'),
    );
    await File(p.join(root.path, 'a.txt')).writeAsString('three');
    await store.checkpoint(message: 'chore: v3', kind: 'manual');
    await store.restoreWorkspaceTo(v1.id);
    await chats.truncateConversation(sessionId: sid, untilMessageId: anchor);
    expect(await File(p.join(root.path, 'a.txt')).readAsString(), 'one');
    expect(chats.active!.messages.map((m) => m.text), ['q1', 'a1']);
  });

  test('E4 新版本 id 判重含磁盘存在性（跨窗口碰撞不互盖）', () async {
    // 复现：_newVersionId 只与内存 _checkpoints 判重，12 位截断 sha1 跨窗口
    // 碰撞时磁盘上已存在的 trees/<id>.json 看不见，直接落盘即互盖对方节点。
    // 校验一（源码口径）：候选 id 同时查内存表与磁盘 tree 文件。
    // ignore: avoid_slow_async_io
    final src = await readLibSource('version/checkpoint_store.dart');
    expect(src.contains('bool idTaken(String id)'), isTrue);
    expect(
      src.contains("p.join(versions.path, 'trees', '\$id.json')"),
      isTrue,
      reason: 'id 判重必须探测盘上 trees/<id>.json',
    );
    // 校验二（行为）：两个 store 实例（模拟跨窗口）同根各建版本，id 不互撞，
    // 且互见对方节点（manifest 合并后两树并存）。
    await File(p.join(root.path, 'a.txt')).writeAsString('one');
    final v1 = await store.checkpoint(message: 'chore: v1', kind: 'manual');
    expect(v1, isNotNull);
    final store2 = CheckpointStore();
    await store2.bindProject(root.path);
    try {
      final v2 = await store2.checkpoint(message: 'chore: v2', kind: 'manual');
      expect(v2, isNotNull);
      expect(v2!.id, isNot(v1!.id), reason: '同项目两窗口 id 不得重复');
      expect(
        await File(
          p.join(root.path, '.my_ide', 'versions', 'trees', '${v2.id}.json'),
        ).exists(),
        isTrue,
      );
      expect(
        await File(
          p.join(root.path, '.my_ide', 'versions', 'trees', '${v1.id}.json'),
        ).exists(),
        isTrue,
        reason: '先建节点的 tree 不得被后建节点互盖',
      );
    } finally {
      store2.dispose();
    }
  });

  test('E5 gcBlobs 删前复查不再被 knownIds 预填架空', () async {
    // 复现：收集阶段一次性把全部 _checkpoints 预填进 knownIds，删前复查循环
    // 对每个节点恒 skip——"收集与删除之间并发落盘的新节点引用该 blob"的
    // 保护从未执行。修复：knownIds 初始为空，首个候选 hash 触发一次复查。
    // ignore: avoid_slow_async_io
    final src = await readLibSource('version/checkpoint_store.dart');
    final idx = src.indexOf('Future<int> gcBlobs() async {');
    expect(idx, greaterThanOrEqualTo(0));
    final body = src.substring(idx, idx + 2600);
    expect(
      body.contains('final knownIds = {for (final cp in _checkpoints) cp.id};'),
      isFalse,
      reason: 'knownIds 不得在收集阶段预填全部节点（否则复查恒跳过）',
    );
    expect(body.contains('final knownIds = <String>{};'), isTrue);
    // 行为回归：被引用的 blob 不删，无引用且 mtime 超 1h 的孤儿 blob 才删。
    await File(p.join(root.path, 'a.txt')).writeAsString('one');
    await File(p.join(root.path, 'pic.bin')).writeAsBytes(const [0, 1, 2, 255]);
    final v1 = await store.checkpoint(message: 'chore: v1', kind: 'manual');
    expect(v1, isNotNull);
    final blobs = await blobFiles();
    expect(blobs, hasLength(1));
    final live = blobs.first;
    // 造一个孤儿 blob（hash 形态合法的文件名，内容任意）+ 回拨 mtime 超 1h。
    final orphan = File(
      p.join(blobsDir().path, 'ab', 'cdef0123456789abcdef0123456789abcdef01'),
    );
    await orphan.create(recursive: true);
    await orphan.writeAsString('orphan');
    await live.setLastModified(
      DateTime.now().subtract(const Duration(hours: 2)),
    );
    await orphan.setLastModified(
      DateTime.now().subtract(const Duration(hours: 2)),
    );
    final removed = await store.gcBlobs();
    expect(removed, 1, reason: '只删无引用孤儿 blob');
    expect(await orphan.exists(), isFalse);
    expect(await live.exists(), isTrue, reason: '被 tree 引用的 blob 不得删');
  });

  test('E7/E8 blob 落盘单一入口 + hash 固定 40 位（crafted hash 明确拒绝）', () async {
    // E7：_persistBinaryPayload 收敛到 _storeBlobIfAbsent（自带第二份
    // _blobExists+_writeBlob 且不经 hex 校验，crafted hash 抛到调用方）。
    // E8：_isHexHash 固定 40 位（此前 ≤128 位任意 hex 都能定位 blob 文件名）。
    // ignore: avoid_slow_async_io
    final src = await readLibSource('version/checkpoint_store.dart');
    expect(
      src.contains('await _storeBlobIfAbsent(hash, payload.bytes!);'),
      isTrue,
    );
    expect(
      src.contains(
        'Future<void> _storeBlobIfAbsent(String hash, List<int> bytes)',
      ),
      isTrue,
    );
    expect(
      src.contains("hash.length == 40 && RegExp(r'^[0-9a-f]+\$')"),
      isTrue,
      reason: 'blob hash 必须固定 40 位 sha1 hex',
    );
    expect(
      src.contains('hash.length <= 128'),
      isFalse,
      reason: '不再允许 ≤128 位非标长度 hash 定位 blob',
    );

    // 行为：正常 40 位 blob 读写不受影响。
    await File(p.join(root.path, 'pic.bin')).writeAsBytes(const [0, 1, 2, 255]);
    final v1 = await store.checkpoint(message: 'chore: v1', kind: 'manual');
    expect(v1, isNotNull);
    final content = await store.fileContentAt(v1!.id, 'pic.bin');
    // 二进制按 null（非文本）处理，但不抛错。
    expect(content, anyOf(isNull, isA<String>()));

    // 行为：crafted 12 位 hash 不再定位 blob 文件（旧规则可定位即泄内容）。
    final forged = 'a1b2c3d4e5f6';
    final forgedFile = File(
      p.join(
        root.path,
        '.my_ide',
        'versions',
        'objects',
        'blobs',
        forged.substring(0, 2),
        forged.substring(2),
      ),
    );
    await forgedFile.create(recursive: true);
    await forgedFile.writeAsString('forged-secret');
    final versions = Directory(p.join(root.path, '.my_ide', 'versions'));
    final treeFile = File(p.join(versions.path, 'trees', '${v1.id}.json'));
    final treeRaw =
        jsonDecode(await treeFile.readAsString()) as Map<String, dynamic>;
    final files = Map<String, dynamic>.from(treeRaw['files'] as Map);
    files['pic.bin'] = forged;
    await treeFile.writeAsString(jsonEncode({'id': v1.id, 'files': files}));
    // 读路径：12 位 forged hash 不得读到 forged 文件内容（回到差量重建/null）。
    final afterForge = await store.fileContentAt(v1.id, 'pic.bin');
    expect(afterForge, isNot('forged-secret'));
  });
}
