import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_runner.dart' show AgentMode, ApprovalAction;
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/ai/approval_gate.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/tool_registry.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;
  late Directory outside;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('fsafety-root-');
    outside = await Directory.systemTemp.createTemp('fsafety-out-');
  });

  tearDown(() async {
    AgentTools.debugFileLengthProbeForTest = null;
    CheckpointStore.debugModifyBeforeRestoreApply = null;
    if (await root.exists()) await root.delete(recursive: true);
    if (await outside.exists()) await outside.delete(recursive: true);
  });

  group('B2 artifacts 回读豁免', () {
    test('落盘 artifacts 的产物 read_file 可读回（超长输出回读闭环）', () async {
      final artifacts = Directory(p.join(root.path, '.my_ide', 'artifacts'))
        ..createSync(recursive: true);
      File(p.join(artifacts.path, 'run-1.log')).writeAsStringSync('BUILD OK');
      final tools = AgentTools(rootPath: root.path);
      final r = await tools.execute(
        'read_file',
        {'path': '.my_ide/artifacts/run-1.log'},
      );
      expect(r.ok, isTrue, reason: r.output);
      expect(r.output, contains('BUILD OK'));
    });

    test('artifacts 之外的 .my_ide/ 路径仍按敏感拒读（豁免不外溢）', () async {
      Directory(p.join(root.path, '.my_ide')).createSync(recursive: true);
      File(p.join(root.path, '.my_ide', 'mem.json')).writeAsStringSync('{}');
      final tools = AgentTools(rootPath: root.path);
      final r = await tools.execute('read_file', {'path': '.my_ide/mem.json'});
      expect(r.ok, isFalse);
      expect(r.output, contains('敏感'));
      // 越界伪装（.. 回溯到 artifacts 外）同样不豁免。
      final r2 = await tools.execute(
        'read_file',
        {'path': '.my_ide/artifacts/../mem.json'},
      );
      expect(r2.ok, isFalse, reason: r2.output);
    });
  });

  group('B2 写通道保留可执行位', () {
    test('write_file/edit_file 覆盖脚本后 +x 不丢', () async {
      final script = File(p.join(root.path, 'run.sh'));
      await script.writeAsString('#!/bin/sh\necho v1\n');
      if (!Platform.isWindows) {
        await Process.run('chmod', ['+x', script.path]);
      }
      final before = FileStat.statSync(script.path).mode;
      final tools = AgentTools(rootPath: root.path);
      // read-before-write 门：先读再写（常规会话流程）。
      final rd = await tools.execute('read_file', {'path': 'run.sh'});
      expect(rd.ok, isTrue, reason: rd.output);
      final w = await tools.execute('write_file', {
        'path': 'run.sh',
        'content': '#!/bin/sh\necho v2\n',
      });
      expect(w.ok, isTrue, reason: w.output);
      expect(FileStat.statSync(script.path).mode, before,
          reason: 'write_file 覆盖不得丢可执行位');
      final e = await tools.execute('edit_file', {
        'path': 'run.sh',
        'oldText': 'echo v2',
        'newText': 'echo v3',
      });
      expect(e.ok, isTrue, reason: e.output);
      expect(FileStat.statSync(script.path).mode, before,
          reason: 'edit_file 覆盖不得丢可执行位');
      expect(await script.readAsString(), contains('echo v3'));
    });
  });

  group('区外审批写豁免（批了也要能写）', () {
    test('区外路径审批后 write/edit 落盘成功', () async {
      final tools = AgentTools(rootPath: root.path);
      final outsideFile = p.join(outside.path, 'approved.txt');
      final w = await tools.executeApprovedWrite('write_file', {
        'path': outsideFile,
        'content': 'ok-outside',
      });
      expect(w.ok, isTrue, reason: w.output);
      expect(await File(outsideFile).readAsString(), 'ok-outside');

      final e = await tools.executeApprovedWrite('edit_file', {
        'path': outsideFile,
        'oldText': 'ok-outside',
        'newText': 'edited',
      });
      expect(e.ok, isTrue, reason: e.output);
      expect(await File(outsideFile).readAsString(), 'edited');
    });

    test('区外审批写仍拒绝符号链接目标（链接检查保留）', () async {
      if (Platform.isWindows) return;
      final tools = AgentTools(rootPath: root.path);
      await Link(p.join(root.path, 'lnk')).create(outside.path);
      final r = await tools.executeApprovedWrite('write_file', {
        'path': 'lnk/evil.txt',
        'content': 'x',
      });
      expect(r.ok, isFalse);
      expect(r.output, contains('符号链接'));
      expect(await File(p.join(outside.path, 'evil.txt')).exists(), isFalse);
    });
  });

  group('大小预检 fail-closed', () {
    test('edit_file 大小探测失败显式拒绝且不落盘', () async {
      final tools = AgentTools(rootPath: root.path);
      await File(p.join(root.path, 'e.txt')).writeAsString('hello');
      AgentTools.debugFileLengthProbeForTest =
          (f) async => throw StateError('stat boom');
      final r = await tools.execute('edit_file', {
        'path': 'e.txt',
        'oldText': 'hello',
        'newText': 'world',
      });
      expect(r.ok, isFalse);
      expect(r.output, contains('大小探测失败'));
      expect(r.output, contains('stat boom'));
      expect(await File(p.join(root.path, 'e.txt')).readAsString(), 'hello');
    });

    test('写/编辑/删除预览与媒体读取探测失败全部拒绝', () async {
      final tools = AgentTools(rootPath: root.path);
      await File(p.join(root.path, 'm.txt')).writeAsString('body');
      AgentTools.debugFileLengthProbeForTest =
          (f) async => throw StateError('stat boom');

      final wp = await tools.preview('write_file', {
        'path': 'm.txt',
        'content': 'new',
      });
      expect(wp.ok, isFalse);
      expect(wp.output, contains('大小探测失败'));

      final ep = await tools.preview('edit_file', {
        'path': 'm.txt',
        'oldText': 'body',
        'newText': 'new',
      });
      expect(ep.ok, isFalse);
      expect(ep.output, contains('大小探测失败'));

      final dp = await tools.preview('delete_file', {'path': 'm.txt'});
      expect(dp.ok, isFalse);
      expect(dp.output, contains('大小探测失败'));

      final rm = await tools.execute('read_media', {'path': 'm.txt'});
      expect(rm.ok, isFalse);
      expect(rm.output, contains('大小探测失败'));

      // 文件内容未被读侧意外改动。
      expect(await File(p.join(root.path, 'm.txt')).readAsString(), 'body');
    });
  });

  group('后台任务冲突检查', () {
    test('绝对路径参数同样命中在途后台任务改动', () async {
      if (Platform.isWindows) return;
      final tools = AgentTools(rootPath: root.path);
      final sub = Directory(p.join(root.path, 'src'))..createSync();
      final target = File(p.join(sub.path, 'a.txt'))
        ..writeAsStringSync('v1');
      // 在途后台任务：cat 阻塞在 FIFO 上保活，快照基线含 src/a.txt 旧状态。
      final fifo = p.join(root.path, 'hold.fifo');
      await Process.run('mkfifo', [fifo]);
      final bg = await tools.execute('run_command', {
        'command': 'cat hold.fifo',
        'background': true,
      });
      expect(bg.ok, isTrue, reason: bg.output);
      try {
        // 给后台进程一点启动时间后再改文件。
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await target.writeAsString('v2');

        final relHit = await tools.backgroundTouchedConflict('delete_file', {
          'path': 'src/a.txt',
        });
        expect(relHit, isNotEmpty);
        // 修复前绝对路径被词法归一化、与快照相对键永不相交而漏检。
        final absHit = await tools.backgroundTouchedConflict('delete_file', {
          'path': target.path,
        });
        expect(absHit, isNotEmpty);
        // 返回值为原始目标串（供审批弹窗展示）。
        expect(absHit.first, target.path);
      } finally {
        await tools.disposeBackgroundTasks();
      }
    });
  });

  group('回收站恢复与并行写互斥', () {
    test('并发 write_file 与 trashRestore 串行无静默覆盖', () async {
      final tools = AgentTools(rootPath: root.path);
      for (var round = 0; round < 3; round++) {
        final rel = 'doc$round.txt';
        await File(p.join(root.path, rel)).writeAsString('trash-content');
        final del = await tools.execute('delete_file', {'path': rel});
        expect(del.ok, isTrue, reason: del.output);
        final entries = await tools.trashList();
        expect(entries, isNotEmpty);
        final name = entries.first;

        final results = await Future.wait([
          tools.trashRestore(name),
          tools.execute('write_file', {
            'path': rel,
            'content': 'from-write',
            'expectedContent': '__MYIDE_NOT_EXISTS__',
          }),
        ]);
        final restore = results[0];
        final write = results[1];

        // 互斥：双双成功即存在"restore rename 顶掉刚写入内容"的静默覆盖窗口。
        expect(
          restore.ok && write.ok,
          isFalse,
          reason: '恢复与写入同轮成功（round=$round）：${restore.output} / ${write.output}',
        );
        // 终态内容必为两者之一的完整内容（无交错半写）。
        final got = await File(p.join(root.path, rel)).readAsString();
        expect(got, anyOf('trash-content', 'from-write'));
        // 账实相符：恢复成功则条目被消费、内容为回收站内容；恢复被拒则写入内容在盘。
        if (restore.ok) {
          expect(got, 'trash-content');
          expect(await tools.trashList(), isNot(contains(name)));
        } else {
          expect(got, 'from-write');
          expect(restore.output, contains('目标已存在'));
          final stillThere =
              Directory(p.join(root.path, '.my_ide', 'trash'))
                  .listSync()
                  .where((e) => p.basename(e.path) == name);
          expect(stillThere, isNotEmpty);
        }
      }
    });
  });

  group('命令输出 artifact', () {
    test('落盘提示包含真实字节数而非 0B', () async {
      final tools = AgentTools(rootPath: root.path);
      final payload = 'a' * 30000;
      final r = await tools.execute('run_command', {
        'command': "echo '$payload'",
      });
      expect(r.ok, isTrue, reason: r.output);
      expect(r.output, contains('完整输出已落盘'));
      // 修复前 takeFull 清空缓冲后 fullLength 恒 0B。
      expect(r.output, isNot(contains('stdout 0B')));
      expect(RegExp(r'stdout \d{5,}B').hasMatch(r.output), isTrue);
      final artifacts = Directory(
        p.join(root.path, '.my_ide', 'artifacts'),
      ).listSync().whereType<File>().toList();
      expect(artifacts, isNotEmpty);
      final total = artifacts.fold<int>(0, (sum, f) => sum + f.lengthSync());
      expect(total, greaterThanOrEqualTo(payload.length));
    });
  });

  group('版本恢复链有界读', () {
    test('readFileBounded 超限返回 null、未超限返回全量', () async {
      final f = File(p.join(root.path, 'b.txt'));
      await f.writeAsString('0123456789');
      final ok = await CheckpointStore.readFileBounded(f, 10);
      expect(ok, isNotNull);
      expect(utf8.decode(ok!), '0123456789');
      final over = await CheckpointStore.readFileBounded(f, 9);
      expect(over, isNull);
    });

    test('恢复准备窗口被外部改写时中止恢复（漂移复检）', () async {
      final store = CheckpointStore();
      try {
        await store.bindProject(root.path);
        final f = File(p.join(root.path, 'r.txt'));
        await f.writeAsString('v1');
        final v1 = await store.checkpoint(message: 'chore: v1', kind: 'manual');
        expect(v1, isNotNull);
        await f.writeAsString('v2');
        final v2 = await store.checkpoint(message: 'chore: v2', kind: 'manual');
        expect(v2, isNotNull);
        CheckpointStore.debugModifyBeforeRestoreApply = (rel) async {
          await f.writeAsString('tampered');
        };
        await expectLater(
          store.restoreWorkspaceTo(v1!.id),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('外部修改'),
            ),
          ),
        );
        // 现场未被恢复触碰（中止语义）。
        expect(await f.readAsString(), 'tampered');
      } finally {
        CheckpointStore.debugModifyBeforeRestoreApply = null;
        store.dispose();
      }
    });

    test('恢复中止弹栈回收 Redo 保险，不留孤儿 patch 污染 Redo 链', () async {
      // 保险入栈后任何中止（B4 复检/apply 失败）都必须弹栈回收：留栈则
      // patch 与基线指纹永久失配，后续成功的 restore 只再 push 一个指纹，
      // redoLastRestore 恒 fail-closed（"缺少恢复后基线指纹"），此前成功
      // restore 的恢复前现场一并失去找回手段。
      final store = CheckpointStore();
      try {
        await store.bindProject(root.path);
        final f = File(p.join(root.path, 'r2.txt'));
        await f.writeAsString('v1');
        final v1 = await store.checkpoint(message: 'chore: v1', kind: 'manual');
        expect(v1, isNotNull);
        await f.writeAsString('v2');
        final v2 = await store.checkpoint(message: 'chore: v2', kind: 'manual');
        expect(v2, isNotNull);
        CheckpointStore.debugModifyBeforeRestoreApply = (rel) async {
          await f.writeAsString('tampered');
        };
        await expectLater(
          store.restoreWorkspaceTo(v1!.id),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('外部修改'),
            ),
          ),
        );
        CheckpointStore.debugModifyBeforeRestoreApply = null;
        // 现场回正（与已记录的 v2 一致，消除未记录漂移），再成功恢复到 v1。
        await f.writeAsString('v2');
        await store.restoreWorkspaceTo(v1.id);
        expect(await f.readAsString(), 'v1');
        // Redo 链未被孤儿 patch 污染：正常回放到恢复前现场（v2）。
        final label = await store.redoLastRestore();
        expect(label, isNotNull);
        expect(await f.readAsString(), 'v2');
      } finally {
        CheckpointStore.debugModifyBeforeRestoreApply = null;
        store.dispose();
      }
    });

    test('单文件回退落盘前漂移复检：窗口内未记录改动不被覆盖', () async {
      // 安全快照（可能为 null）→ materialize/relink/manifest/GC 数秒窗口
      // → 落盘。窗口内用户/自动保存的未记录改动此前被旧版本内容静默覆盖。
      // 修复后落盘前复检：盘上内容在版本链中找不到记录即中止，不覆盖。
      final store = CheckpointStore();
      try {
        await store.bindProject(root.path);
        final f = File(p.join(root.path, 'rw.txt'));
        await f.writeAsString('v1');
        final v1 = await store.checkpoint(message: 'chore: v1', kind: 'manual');
        expect(v1, isNotNull);
        await f.writeAsString('v2');
        final v2 = await store.checkpoint(message: 'chore: v2', kind: 'manual');
        expect(v2, isNotNull);
        CheckpointStore.debugBeforeRevertSyncWrite = (rel) async {
          await f.writeAsString('tampered');
        };
        await expectLater(
          store.revertSingleFile(versionId: v2!.id, relativePath: 'rw.txt'),
          throwsStateError,
        );
        CheckpointStore.debugBeforeRevertSyncWrite = null;
        expect(await f.readAsString(), 'tampered',
            reason: '未记录改动不得被旧版本内容覆盖');
      } finally {
        CheckpointStore.debugBeforeRevertSyncWrite = null;
        store.dispose();
      }
    });

    test('单文件回退正常路径不受漂移复检影响（已记录内容安全回退）', () async {
      final store = CheckpointStore();
      try {
        await store.bindProject(root.path);
        final f = File(p.join(root.path, 'rw2.txt'));
        await f.writeAsString('v1');
        final v1 = await store.checkpoint(message: 'chore: v1', kind: 'manual');
        expect(v1, isNotNull);
        await f.writeAsString('v2');
        final v2 = await store.checkpoint(message: 'chore: v2', kind: 'manual');
        expect(v2, isNotNull);
        final ok = await store.revertSingleFile(
          versionId: v2!.id,
          relativePath: 'rw2.txt',
        );
        expect(ok, isTrue, reason: '盘上 v2 已在版本链记录，正常回退不受影响');
        expect(await f.readAsString(), 'v1');
      } finally {
        CheckpointStore.debugBeforeRevertSyncWrite = null;
        store.dispose();
      }
    });
  });

  group('恢复世代等待', () {
    test('进入后世代已推进时不即刻放行（稳静窗口）', () async {
      final store = CheckpointStore();
      try {
        await store.bindProject(root.path);
        await File(p.join(root.path, 'g.txt')).writeAsString('v1');
        final v1 = await store.checkpoint(message: 'chore: v1', kind: 'manual');
        expect(v1, isNotNull);
        await store.restoreWorkspaceTo(v1!.id);
        // enterGen 为进入前旧世代：世代已推进即至少稳静 200ms 再放行，
        // 不再作为死参被丢弃后即刻返回。
        final staleGen = CheckpointStore.currentRestoreGen - 1;
        final sw = Stopwatch()..start();
        await CheckpointStore.waitForNoRestore(
          enterGen: staleGen,
          restoreBusy: () => false,
        );
        expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(200));

        final sw2 = Stopwatch()..start();
        await CheckpointStore.waitForNoRestore(
          enterGen: CheckpointStore.currentRestoreGen,
          restoreBusy: () => false,
        );
        expect(sw2.elapsedMilliseconds, lessThan(150));
      } finally {
        store.dispose();
      }
    });

    test('两连发恢复间隙等待不放行直到恢复全部结束', () async {
      final store = CheckpointStore();
      try {
        await store.bindProject(root.path);
        final f = File(p.join(root.path, 'q.txt'));
        await f.writeAsString('v1');
        final v1 = await store.checkpoint(message: 'chore: v1', kind: 'manual');
        await f.writeAsString('v2');
        final v2 = await store.checkpoint(message: 'chore: v2', kind: 'manual');
        expect(v1, isNotNull);
        expect(v2, isNotNull);
        var busy = true;
        final fut = CheckpointStore.waitForNoRestore(
          enterGen: CheckpointStore.currentRestoreGen,
          restoreBusy: () => busy,
          timeout: const Duration(seconds: 5),
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await store.restoreWorkspaceTo(v1!.id);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await store.restoreWorkspaceTo(v2!.id);
        busy = false;
        final sw = Stopwatch()..start();
        await fut;
        // 放行发生在最后一次活动后的稳静窗口，不落在两连发恢复的间隙。
        expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(180));
      } finally {
        store.dispose();
      }
    });
  });

  group('区外单文件读取', () {
    test('区外文件 list 返回 stat 信息而非目录错误', () async {
      final tools = AgentTools(rootPath: root.path);
      final outsideFile = p.join(outside.path, 'one.txt');
      await File(outsideFile).writeAsString('12345');
      final r = await tools.executeApprovedRead('list_files', {
        'path': outsideFile,
      });
      expect(r.ok, isTrue, reason: r.output);
      expect(r.output, contains('5 字节'));
    });

    test('区外目录 list 仍拒绝枚举', () async {
      final tools = AgentTools(rootPath: root.path);
      final r = await tools.executeApprovedRead('list_files', {
        'path': outside.path,
      });
      expect(r.ok, isFalse);
      expect(r.output, contains('不支持枚举'));
    });
  });

  group('原子写 nonce', () {
    test('并发写同一目标互不损坏且无 tmp 残留', () async {
      final target = File(p.join(root.path, 'artifact.txt'));
      final payloads = List.generate(16, (i) => 'payload-$i-${'x' * 2000}');
      await Future.wait([
        for (final s in payloads) ToolRegistry.atomicWriteStringForTest(target, s),
      ]);
      final got = await target.readAsString();
      // 终态完整等于其中一个载荷（无同微秒 nonce 撞名导致的交错/半写）。
      expect(payloads, contains(got));
      final residue = Directory(root.path)
          .listSync()
          .where((e) => p.basename(e.path).endsWith('.tmp'));
      expect(residue, isEmpty);
    });
  });

  group('工作区快照条目上限', () {
    test('超限工作区扫描有界且截断旗标可见', () async {
      // 本地构造 5000+ 文件再全量 diff 代价过高：注入小上限验证
      // 截断旗标与有界扫描（生产上限 5000 同一判定路径）。
      CheckpointStore.debugCaptureMaxEntriesOverrideForTest = 20;
      final store = CheckpointStore();
      try {
        await store.bindProject(root.path);
        final many = Directory(p.join(root.path, 'many'))..createSync();
        for (var i = 0; i < 30; i++) {
          File(p.join(many.path, 'f$i.txt')).writeAsStringSync('x');
        }
        final node = await store.checkpoint(message: 'chore: big', kind: 'manual');
        expect(node, isNotNull);
        expect(store.debugLastCaptureTruncatedForTest, isTrue);
        // 移除大目录后旗标复位：未超限的工作区快照不截断。
        await many.delete(recursive: true);
        final small = File(p.join(root.path, 'small.txt'))
          ..writeAsStringSync('s');
        expect(small.existsSync(), isTrue);
        final node2 = await store.checkpoint(message: 'chore: small', kind: 'manual');
        expect(node2, isNotNull);
        expect(store.debugLastCaptureTruncatedForTest, isFalse);
      } finally {
        CheckpointStore.debugCaptureMaxEntriesOverrideForTest = null;
        store.dispose();
      }
    });
  });

  group('git 元信息有界执行', () {
    test('超大 stdout 被有界截断（杀进程按失败处理）', () async {
      if (Platform.isWindows) return;
      final over = await GitSnapshot.runProcessBounded(
        '/bin/sh',
        ['-c', 'head -c 5000000 /dev/zero'],
        timeout: const Duration(seconds: 10),
      );
      expect(over, isNull, reason: '5MB 输出超过 2MB 上限应杀进程返回 null');
      final ok = await GitSnapshot.runProcessBounded(
        '/bin/sh',
        ['-c', 'echo hello'],
        timeout: const Duration(seconds: 10),
      );
      expect(ok, isNotNull);
      expect(ok!.stdout.trim(), 'hello');
    });
  });

  group('B2 写通道乐观锁：空文件与不存在区分', () {
    AiProviderConfig provider() => AiProviderConfig(
      id: 't',
      name: 't',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

    /// 经 ToolRegistry 审批链执行 write_file（哨兵下发逻辑在审批链内）。
    Future<AgentToolResult?> approvedWrite(
      ToolRegistry reg,
      ApprovalGate gate,
      String sessionId,
      Map<String, dynamic> args,
    ) async {
      final future = reg.executeWithGuards(
        toolName: 'write_file',
        args: args,
        mode: AgentMode.agent,
        provider: provider(),
        model: AiModelOption(id: 'm'),
        rootPath: root.path,
        sessionId: sessionId,
      );
      for (var i = 0; i < 500 && gate.pendingApproval == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(gate.pendingApproval, isNotNull, reason: '写审批未在 5s 内弹出');
      gate.resolveApproval(true);
      return future;
    }

    test('覆盖“存在但为空”文件成功（哨兵碰撞不再恒拒）', () async {
      final empty = File(p.join(root.path, 'empty.txt'));
      await empty.writeAsString('');
      final gate = ApprovalGate();
      final reg = ToolRegistry(gate: gate)
        ..approveCreateInside = ApprovalAction.ask;
      final r = await approvedWrite(reg, gate, 'b2-empty', {
        'path': 'empty.txt',
        'content': 'now-full',
      });
      expect(r, isNotNull);
      expect(r!.ok, isTrue, reason: r.output);
      expect(await empty.readAsString(), 'now-full');
      await reg.dispose();
    });

    test('新建文件（预览时不存在）仍走哨兵成功', () async {
      final gate = ApprovalGate();
      final reg = ToolRegistry(gate: gate)
        ..approveCreateInside = ApprovalAction.ask;
      final r = await approvedWrite(reg, gate, 'b2-fresh', {
        'path': 'fresh-b2.txt',
        'content': 'v1',
      });
      expect(r, isNotNull);
      expect(r!.ok, isTrue, reason: r.output);
      expect(await File(p.join(root.path, 'fresh-b2.txt')).readAsString(), 'v1');
      await reg.dispose();
    });

    test('审批窗口内目标被外部改写仍中止落盘（锁不放松）', () async {
      final f = File(p.join(root.path, 'raced-b2.txt'));
      await f.writeAsString('v1');
      final gate = ApprovalGate();
      final reg = ToolRegistry(gate: gate)
        ..approveCreateInside = ApprovalAction.ask;
      final future = reg.executeWithGuards(
        toolName: 'write_file',
        args: {'path': 'raced-b2.txt', 'content': 'agent-write'},
        mode: AgentMode.agent,
        provider: provider(),
        model: AiModelOption(id: 'm'),
        rootPath: root.path,
        sessionId: 'b2-race',
      );
      for (var i = 0; i < 500 && gate.pendingApproval == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(gate.pendingApproval, isNotNull);
      await f.writeAsString('v2-external-in-window');
      gate.resolveApproval(true);
      final r = await future;
      expect(r, isNotNull);
      expect(r!.ok, isFalse, reason: r.output);
      expect(r.output, contains('中止'));
      expect(await f.readAsString(), 'v2-external-in-window',
          reason: '外部新内容不被覆盖');
      await reg.dispose();
    });
  });

  group('E2 mkdir 写操作走审批（不进白名单直放）', () {
    test('run_command mkdir -p 弹审批且审批通过才落盘', () async {
      final gate = ApprovalGate();
      final reg = ToolRegistry(gate: gate)
        ..approveCommand = ApprovalAction.ask;
      final future = reg.executeWithGuards(
        toolName: 'run_command',
        args: {'command': 'mkdir -p e2dir/sub'},
        mode: AgentMode.agent,
        provider: AiProviderConfig(
          id: 'p',
          name: 't',
          baseUrl: 'http://127.0.0.1',
          fullUrl: true,
        ),
        model: AiModelOption(id: 'm'),
        rootPath: root.path,
        sessionId: 'e2-mkdir',
      );
      var approved = false;
      for (var i = 0; i < 500; i++) {
        if (gate.pendingApproval != null) {
          approved = true;
          gate.resolveApproval(true);
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(approved, isTrue, reason: 'mkdir 必须走命令审批（写操作不直放）');
      final r = await future;
      // 审批允许后命令执行（本机 mkdir 可用）；拒绝则不建目录。
      if (r != null && r.ok) {
        expect(Directory(p.join(root.path, 'e2dir', 'sub')).existsSync(),
            isTrue);
      }
      await reg.dispose();
    });

    test('run_command mkdir 审批拒绝即不建目录', () async {
      final gate = ApprovalGate();
      final reg = ToolRegistry(gate: gate)
        ..approveCommand = ApprovalAction.ask;
      final future = reg.executeWithGuards(
        toolName: 'run_command',
        args: {'command': 'mkdir -p e2deny/sub'},
        mode: AgentMode.agent,
        provider: AiProviderConfig(
          id: 'p',
          name: 't',
          baseUrl: 'http://127.0.0.1',
          fullUrl: true,
        ),
        model: AiModelOption(id: 'm'),
        rootPath: root.path,
        sessionId: 'e2-mkdir-deny',
      );
      for (var i = 0; i < 500 && gate.pendingApproval == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(gate.pendingApproval, isNotNull);
      gate.resolveApproval(false);
      await future;
      expect(Directory(p.join(root.path, 'e2deny')).existsSync(), isFalse,
          reason: '拒绝后不得建目录（与 write 同口径）');
      await reg.dispose();
    });
  });

  group('E3 git 元数据口径统一（读审批/写永拒，capture 不追踪）', () {
    test('.git/config 写永拒不弹窗；读走敏感审批；capture 不收 .git', () async {
      final gate = ApprovalGate();
      // 1) 写侧永拒（敏感路径不弹窗）——与 .git/hooks 同口径。
      final reg = ToolRegistry(gate: gate);
      final w = await reg.executeWithGuards(
        toolName: 'write_file',
        args: {'path': '.git/config', 'content': '[core]\nhooksPath=/tmp'},
        mode: AgentMode.agent,
        provider: AiProviderConfig(
          id: 't',
          name: 't',
          baseUrl: 'http://127.0.0.1',
          fullUrl: true,
        ),
        model: AiModelOption(id: 'm'),
        rootPath: root.path,
        sessionId: 'e3-git-write',
      );
      expect(w?.ok, isFalse, reason: w?.output);
      expect(gate.pendingApproval, isNull,
          reason: '敏感路径永拒不弹窗（既有口径）');
      expect(File(p.join(root.path, '.git', 'config')).existsSync(), isFalse);

      // 2) 读侧走"读取敏感路径"审批（不自动放行）——git 元数据不直读。
      final readFut = reg.executeWithGuards(
        toolName: 'read_file',
        args: {'path': '.git/config'},
        mode: AgentMode.agent,
        provider: AiProviderConfig(
          id: 't',
          name: 't',
          baseUrl: 'http://127.0.0.1',
          fullUrl: true,
        ),
        model: AiModelOption(id: 'm'),
        rootPath: root.path,
        sessionId: 'e3-git-read',
      );
      var sawReadApproval = false;
      for (var i = 0; i < 300; i++) {
        final pending = gate.pendingApproval;
        if (pending != null && pending.kind == 'file-read') {
          sawReadApproval = true;
          gate.resolveApproval(true);
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(sawReadApproval, isTrue, reason: '.git/config 读取必须人工确认');
      final rr = await readFut;
      // 执行层对敏感路径（含 .git 元数据）审批后仍拒绝直读（既有口径：
      // 读侧敏感路径不给 Agent 直读通道，读取 git 状态请走只读 git 命令）。
      if (rr != null) {
        expect(rr.ok, isFalse, reason: '敏感路径审批后仍不直读（既有口径）');
      }
      await reg.dispose();

      // 3) capture 侧印证：.git 不入快照（版本库不追踪 git 元数据）。
      final store = CheckpointStore();
      await store.bindProject(root.path);
      try {
        Directory(p.join(root.path, '.git')).createSync(recursive: true);
        File(p.join(root.path, '.git', 'config')).writeAsStringSync(
            '[core]\n\trepositoryformatversion = 0');
        File(p.join(root.path, 'a.txt')).writeAsString('one');
        final v1 = await store.checkpoint(message: 'chore: v1', kind: 'manual');
        expect(v1, isNotNull);
        expect(v1!.files.contains('.git/config'), isFalse,
            reason: 'capture 不收 .git（与 fs 侧拒绝写 git 元数据互证）');
        expect(v1.files.contains('a.txt'), isTrue);
      } finally {
        store.dispose();
      }
    });
  });
}
