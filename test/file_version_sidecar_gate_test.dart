import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:my_ide/version/git_anchor.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// 版本安全回归：编辑器保存等在途恢复关口、侧车残留只认带 nonce 结构、
/// redo 空串指纹分档、侧车排除清单补齐 .myide-orig、git C-quote 反转义。
void main() {
  group('编辑器保存等在途恢复关口', () {
    test('恢复提交中点并发等待被推迟，恢复完成后放行', () async {
      SharedPreferences.setMockInitialValues({});
      final root = await Directory.systemTemp.createTemp('save-gate-');
      final store = CheckpointStore();
      addTearDown(() async {
        store.dispose();
        CheckpointStore.debugModifyBeforeCommitRename = null;
        try {
          if (await root.exists()) await root.delete(recursive: true);
        } catch (_) {}
      });
      await store.bindProject(root.path);
      final f = File(p.join(root.path, 'doc.txt'));
      await f.writeAsString('v1');
      final base = await store.checkpoint(message: 'chore: 基线', kind: 'manual');
      expect(base, isNotNull);
      await f.writeAsString('v2');
      final v2 = await store.checkpoint(message: 'chore: 第二版', kind: 'manual');
      expect(v2, isNotNull);

      // 注入恢复中点：rename 前挂起，模拟编辑器保存与 restore 并发。
      final entered = Completer<void>();
      final release = Completer<void>();
      CheckpointStore.debugModifyBeforeCommitRename = (rel) async {
        if (rel == 'doc.txt' && !entered.isCompleted) {
          entered.complete();
          await release.future;
        }
      };
      final restoreFut = store.restoreWorkspaceTo(base!.id);
      await entered.future;
      expect(store.busy, isTrue, reason: '恢复在途（提交中点）');

      // 编辑器保存走同一公开关口：restore 在途不得放行。
      var gateDone = false;
      final gate = AgentToolsWriteChains.waitForNoRestoreGate(
        restoreBusy: () => store.busy,
      );
      unawaited(gate.whenComplete(() => gateDone = true));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(gateDone, isFalse, reason: '恢复中点保存必须被关口推迟');

      release.complete();
      await restoreFut;
      await gate.timeout(const Duration(seconds: 5));
      expect(gateDone, isTrue, reason: '恢复完成后关口放行（稳静窗口内）');
      expect(await f.readAsString(), 'v1', reason: '恢复结果不被并发保存覆盖');
    });

    test('busy 探针未注入直接放行', () async {
      await AgentToolsWriteChains.waitForNoRestoreGate(restoreBusy: null);
      await AgentToolsWriteChains.waitForNoRestoreGate(restoreBusy: () => false);
    });

    test('编辑器保存路径接入关口（源码口径）', () {
      final src = File('lib/ui/code_editor_save.dart').readAsStringSync();
      // 编辑器既有口径保持：落盘仍走统一写链。
      final chainIdx = src.indexOf('AgentTools.serializeFileWrites');
      expect(chainIdx, greaterThanOrEqualTo(0));
      final gateIdx = src.indexOf('AgentToolsWriteChains.waitForNoRestoreGate');
      expect(gateIdx, greaterThanOrEqualTo(0),
          reason: '编辑器保存须接入公开 restore 关口');
      // F3：原内容写盘与格式化结果回写共用同一落盘原语（atomicWrite +
      // gatedWrite），关口仍包在写链回调内（落盘前等待）。
      final wrapperIdx = src.indexOf('Future<bool> gatedWrite');
      expect(wrapperIdx, greaterThanOrEqualTo(0));
      expect(wrapperIdx, lessThan(chainIdx),
          reason: '关口包在写链回调内（落盘前等待），而非仅在链外');
      expect(src.contains('CheckpointScope.maybeOf'), isTrue,
          reason: '探针来自 CheckpointScope（无 scope 场景放行）');
      // F3：保存即格式化接线后仍须保持上述写链/关口口径。
      expect(src.contains('FormatOnSave.applyAfterWrite'), isTrue);
      // 格式化结果回写同样走串行写链（第二次 serializeFileWrites）。
      final secondChain = src.indexOf('AgentTools.serializeFileWrites', chainIdx + 1);
      expect(secondChain, greaterThan(wrapperIdx),
          reason: '格式化回写必须走同一串行写链');
    });
  });

  group('侧车残留只处理带 nonce 结构', () {
    test('固定名残留保留，nonce 侧车照常回迁/清理', () async {
      SharedPreferences.setMockInitialValues({});
      final root = await Directory.systemTemp.createTemp('sidecar-fix-');
      final store = CheckpointStore();
      addTearDown(() async {
        store.dispose();
        try {
          if (await root.exists()) await root.delete(recursive: true);
        } catch (_) {}
      });
      // 用户自建固定名侧车同名文件。
      await File(p.join(root.path, 'a.dart')).writeAsString('main(){}');
      await File(p.join(root.path, 'a.dart.myide-bak')).writeAsString('user bak');
      await File(p.join(root.path, 'notes.myide-restore'))
          .writeAsString('user restore');
      await File(p.join(root.path, 'x.myide-orig')).writeAsString('user orig');
      // 崩溃残留：nonce 侧车，target 缺失 → 回迁原名。
      await File(p.join(root.path, 'gone.txt.1712345678901234-k3j2h9.myide-bak'))
          .writeAsString('staged content');
      // 崩溃残留：nonce 侧车，target 存在 → 清理。
      await File(p.join(root.path, 'a.dart.1712345678901234-abcxy.myide-orig'))
          .writeAsString('rollback bytes');

      await store.bindProject(root.path);

      expect(File(p.join(root.path, 'a.dart.myide-bak')).existsSync(), isTrue,
          reason: '用户自建固定名 bak 不得被清扫');
      expect(
        await File(p.join(root.path, 'a.dart.myide-bak')).readAsString(),
        'user bak',
      );
      expect(File(p.join(root.path, 'notes.myide-restore')).existsSync(), isTrue,
          reason: '用户自建固定名 restore 不得被清扫');
      expect(File(p.join(root.path, 'x.myide-orig')).existsSync(), isTrue,
          reason: '用户自建固定名 orig 不得被错位回迁成 x');
      expect(File(p.join(root.path, 'a.dart')).existsSync(), isTrue);
      expect(
        await File(p.join(root.path, 'a.dart')).readAsString(),
        'main(){}',
      );
      expect(File(p.join(root.path, 'gone.txt')).existsSync(), isTrue,
          reason: 'nonce 侧车 target 缺失时回迁');
      expect(
        await File(p.join(root.path, 'gone.txt')).readAsString(),
        'staged content',
      );
      expect(
        File(p.join(root.path, 'gone.txt.1712345678901234-k3j2h9.myide-bak'))
            .existsSync(),
        isFalse,
      );
      expect(
        File(p.join(root.path, 'a.dart.1712345678901234-abcxy.myide-orig'))
            .existsSync(),
        isFalse,
        reason: 'nonce 侧车 target 存在时清理残留',
      );
    });
  });

  group('redo 空串指纹按缺指纹分档', () {
    test('redo.json 缺 baseDigests：结构化提示且不卡死', () async {
      SharedPreferences.setMockInitialValues({});
      final root = await Directory.systemTemp.createTemp('redo-digest-');
      addTearDown(() async {
        try {
          if (await root.exists()) await root.delete(recursive: true);
        } catch (_) {}
      });
      final store = CheckpointStore();
      await store.bindProject(root.path);
      final f = File(p.join(root.path, 'doc.txt'));
      await f.writeAsString('v1');
      final base = await store.checkpoint(message: 'chore: 基线', kind: 'manual');
      await f.writeAsString('v2');
      final v2 = await store.checkpoint(message: 'chore: 第二版', kind: 'manual');
      expect(v2, isNotNull);
      await store.restoreWorkspaceTo(base!.id);
      store.dispose();

      // 模拟崩溃残留：patches 有条目但 baseDigests 缺失（加载时按位补 ''）。
      final redoFile =
          File(p.join(root.path, '.my_ide', 'versions', 'redo.json'));
      expect(redoFile.existsSync(), isTrue);
      final data = jsonDecode(redoFile.readAsStringSync())
          as Map<String, dynamic>;
      expect((data['patches'] as List).isNotEmpty, isTrue);
      data.remove('baseDigests');
      redoFile.writeAsStringSync(jsonEncode(data));

      final store2 = CheckpointStore();
      addTearDown(store2.dispose);
      await store2.bindProject(root.path);
      expect(store2.canRedo, isTrue);
      await expectLater(
        store2.redoLastRestore(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('缺少恢复后基线指纹'),
          ),
        ),
        reason: '空串补位不得穿透为漂移复检的误导性报错',
      );
      expect(store2.busy, isFalse, reason: '结构化中止后 busy 复位');
      expect(store2.canRedo, isTrue, reason: '栈顶保留，处理现场后可重试');
    });
  });

  group('侧车排除清单补齐 .myide-orig', () {
    test('快照 capture 不计入 .myide-orig 残留', () async {
      SharedPreferences.setMockInitialValues({});
      final root = await Directory.systemTemp.createTemp('orig-snap-');
      final store = CheckpointStore();
      addTearDown(() async {
        store.dispose();
        try {
          if (await root.exists()) await root.delete(recursive: true);
        } catch (_) {}
      });
      await store.bindProject(root.path);
      await File(p.join(root.path, 'code.txt')).writeAsString('hello');
      await File(p.join(root.path, 'code.txt.1712345678901234-abcxy.myide-orig'))
          .writeAsString('rollback bytes');
      final info = await store.checkpoint(message: 'chore: 基线', kind: 'manual');
      expect(info, isNotNull);
      expect(info!.files, contains('code.txt'));
      expect(
        info.files,
        isNot(contains('code.txt.1712345678901234-abcxy.myide-orig')),
        reason: '回滚原件 sidecar 不进快照树',
      );
    });

    test('后台冲突快照不计入 .myide-orig 残留', () async {
      if (Platform.isWindows) return;
      SharedPreferences.setMockInitialValues({});
      final root = await Directory.systemTemp.createTemp('orig-conflict-');
      addTearDown(() async {
        try {
          if (await root.exists()) await root.delete(recursive: true);
        } catch (_) {}
      });
      await File(p.join(root.path, 'code.txt')).writeAsString('hello');
      final tools = AgentTools(rootPath: root.path);
      final fifo = p.join(root.path, 'hold.fifo');
      await Process.run('mkfifo', [fifo]);
      final bg = await tools.execute('run_command', {
        'command': 'cat hold.fifo',
        'background': true,
      });
      expect(bg.ok, isTrue, reason: bg.output);
      try {
        // 给后台进程启动时间后：改 code.txt（阳性对照）+ 新建残留侧车。
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await File(p.join(root.path, 'code.txt')).writeAsString('world');
        await File(p.join(root.path, 'code.txt.1712345678901234-abcxy.myide-orig'))
            .writeAsString('rollback bytes');
        final hit = await tools.backgroundTouchedConflict('write_file', {
          'path': 'code.txt',
        });
        expect(hit, isNotEmpty, reason: '阳性对照：真实改动必须命中冲突');
        final sidecarHit = await tools.backgroundTouchedConflict('delete_file', {
          'path': 'code.txt.1712345678901234-abcxy.myide-orig',
        });
        expect(sidecarHit, isEmpty,
            reason: '.myide-orig 残留不计入冲突快照树');
      } finally {
        await tools.disposeBackgroundTasks();
      }
    });
  });

  group('git 锚点 C-quote 反转义', () {
    test('含引号密钥文件变更不入锚点提交', () async {
      SharedPreferences.setMockInitialValues({'gitAnchorAutoCommit': true});
      final root = await Directory.systemTemp.createTemp('anchor-quote-');
      addTearDown(() async {
        try {
          if (await root.exists()) await root.delete(recursive: true);
        } catch (_) {}
      });
      Future<ProcessResult> git(List<String> args) =>
          Process.run('git', args, workingDirectory: root.path);
      expect((await git(['init'])).exitCode, 0);
      expect((await git(['config', 'user.email', 'test@example.com'])).exitCode,
          0);
      expect((await git(['config', 'user.name', 'tester'])).exitCode, 0);
      await File(p.join(root.path, 'readme.txt')).writeAsString('readme');
      // 文件名含非 ASCII：git status 输出为 C-quote（"密钥.pem" 的八进制
      // 转义形态），仅剥引号不反转义时敏感排除 pathspec 与真实文件名错位，
      // 密钥文件仍被 add -A 入历史。用非 ASCII 而非引号文件名：Windows
      // 文件名禁止 `"`（errno 123），中文名双平台均会触发 C-quote。
      await File(p.join(root.path, '密钥.pem')).writeAsString('PRIVATE KEY');

      final sha = await GitAnchor.maybeAnchorCommit(root.path, 'test: 锚点');
      expect(sha, isNotNull, reason: '锚点提交应成功（普通文件正常入库）');

      final committed = await git(['show', '--name-only', '--pretty=format:']);
      expect(committed.exitCode, 0);
      final names = committed.stdout
          .toString()
          .split('\n')
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      expect(names, contains('readme.txt'), reason: '阳性对照：普通文件入库');
      expect(
        names.any((n) => n.contains('.pem')),
        isFalse,
        reason: '含引号密钥文件不得进入锚点提交',
      );
      // 现场断言：密钥文件仍留在工作区未跟踪，排除清单与其真实文件名对齐。
      final status = await git(['status', '--porcelain', '-uall']);
      expect(status.stdout.toString(), contains('.pem'));
    });
  });
}
