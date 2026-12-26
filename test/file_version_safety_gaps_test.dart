import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/fs/landlock_sandbox.dart';
import 'package:my_ide/fs/workspace_fs.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:my_ide/version/git_anchor.dart';
import 'package:my_ide/workspace/workspace_search.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// 文件/版本安全 10 项缺陷（A2-1 ~ A2-10）回归测试。
/// 行为测试优先；重脚手架（Linux-only Landlock libc、UI 控制器、无法定时
/// 命中的窗口）以源码断言兜底（读 lib 源码断言关键修复代码存在）。

/// 假 Landlock syscall 实现（绝不真 syscall）：记录 releaseShellExec 调用。
/// releaseShellExec 为 A2-6 新增抽象成员，假实现若缺项即编译失败，
/// 本身就是对接口声明的编译期校验。
class FakeLandlockSyscalls implements LandlockSyscalls {
  FakeLandlockSyscalls(this.forkResult);

  /// fork() 返回值：-1 = fork 失败；>0 = fork 成功（父侧收割视角）。
  final int forkResult;
  final List<LandlockShellExec> released = [];

  @override
  LandlockProbe probe() => const LandlockProbe.supported(4);
  @override
  int createRuleset(int handledFsRights, int handledNetRights) => 7;
  @override
  int addPathBeneath(int rulesetFd, int parentFd, int allowedRights) => 0;
  @override
  int restrictSelf(int rulesetFd) => 0;
  @override
  int prctlNoNewPrivs() => 0;
  @override
  int openPathOpath(String path) => 11;
  @override
  void closeFd(int fd) {}
  @override
  int lastErrno() => 0;
  @override
  int fork() => forkResult;
  @override
  int setsid() => 0;
  @override
  LandlockShellExec? prepareShellExec(String wrapper) => LandlockShellExec(
    executablePath: '/bin/sh',
    argv: const ['/bin/sh', '-c'],
    wrapperForTest: wrapper,
  );
  @override
  int execvePrepared(LandlockShellExec prep) => -1;
  @override
  void releaseShellExec(LandlockShellExec prep) => released.add(prep);
  @override
  void exitProcess(int code) {}
  @override
  int waitpidNoHang(int pid) => forkResult > 0 ? 0 : -1;
  @override
  int killGroup(int pid) => 0;
}

void main() {
  // 读 lib 源码（源码断言兜底用）。flutter test 以包根为工作目录。
  String libSource(String rel) =>
      File(p.join(Directory.current.path, 'lib', rel)).readAsStringSync();

  /// 截取 [src] 中 [start] 锚点到其后首个 [end] 锚点之间的片段。
  String slice(String src, String start, String end) {
    final i = src.indexOf(start);
    expect(i, greaterThanOrEqualTo(0), reason: '源码未找到起始锚点：$start');
    final j = src.indexOf(end, i + start.length);
    expect(j, greaterThan(i), reason: '源码未找到结束锚点：$end');
    return src.substring(i, j);
  }

  group('A2-1 git 锚点 fail-closed', () {
    test('A2-1 git status 探测失败时锚点返回 null 且不执行 add -A', () async {
      SharedPreferences.setMockInitialValues({'gitAnchorAutoCommit': true});
      final root = await Directory.systemTemp.createTemp('a2-1-nogit-');
      addTearDown(() async {
        try {
          if (await root.exists()) await root.delete(recursive: true);
        } catch (_) {}
      });
      final calls = <List<String>>[];
      GitSnapshot.gitCallRecorderForTest = (_, args) => calls.add(args);
      addTearDown(() => GitSnapshot.gitCallRecorderForTest = null);
      // 注入"已捕获快照"：hasRepo=true 但 statusOutput=null（探测失败语义）。
      // root 为非 git 目录 → 自跑 status 失败 → 走 A2-1 fail-closed 分支。
      const snap = GitSnapshot(branch: 'main', commit: 'deadbeef');
      final sha = await GitAnchor.maybeAnchorCommit(
        root.path,
        '锚点回归',
        snapshot: snap,
      );
      expect(sha, isNull, reason: 'status 探测失败必须放弃本轮锚点');
      expect(
        calls.any((a) => a.contains('status')),
        isTrue,
        reason: '自跑 status 探测应已尝试（探测失败而非未探测）',
      );
      expect(
        calls.any((a) => a.contains('add')),
        isFalse,
        reason: 'fail-closed 后不得执行 git add -A',
      );
      // stderr 留痕：dart:io stderr 无法进程内拦截，用源码断言兜底——
      // fail-closed 分支内须有 stderr.writeln + return null。
      final seg = slice(
        libSource('version/git_anchor.dart'),
        'if (statusText == null) {',
        'for (final line in statusText',
      );
      expect(seg.contains('stderr.writeln'), isTrue, reason: '失败须留痕 stderr');
      expect(
        seg.contains('return null'),
        isTrue,
        reason: 'fail-closed 返回 null',
      );
    });
  });

  group('A2-2 全文搜索有界读', () {
    test('A2-2 搜索对超 1MB 大文件不崩溃且不进结果', () async {
      WorkspaceSearch.clearRecentCache();
      addTearDown(WorkspaceSearch.clearRecentCache);
      final root = await Directory.systemTemp.createTemp('a2-2-search-');
      addTearDown(() async {
        try {
          if (await root.exists()) await root.delete(recursive: true);
        } catch (_) {}
      });
      await File(
        p.join(root.path, 'small.txt'),
      ).writeAsString('hello needleXYZ\n');
      // 超限文件（>1MB）：命中内容在阈值之外——若实现回退为无界读，
      // 该文件会进结果；若裸 readAsBytesSync 崩溃则整轮搜索失败。
      final big = 'a' * (1024 * 1024 + 64) + '\nneedleXYZ beyond limit\n';
      await File(p.join(root.path, 'big.txt')).writeAsString(big);
      final groups = await WorkspaceSearch.search(
        rootPath: root.path,
        query: 'needleXYZ',
      );
      final names = groups.map((g) => p.basename(g.relativePath)).toSet();
      expect(names, contains('small.txt'));
      expect(names, isNot(contains('big.txt')), reason: '超限文件不进搜索结果（有界跳过）');
      // 源码断言兜底：单次有界读（lengthSync→read 间隙膨胀也只读 max+1）。
      expect(
        libSource(
          'workspace/workspace_search.dart',
        ).contains('bounded.readSync(maxFileBytes + 1)'),
        isTrue,
      );
    });
  });

  group('A2-3 回滚路径权限登记清空', () {
    test('A2-3 提交失败 catch 回滚分支清空 _pendingChmods', () {
      final src = libSource('version/checkpoint_store_commit.dart');
      // _commitOps 唯一的 `catch (e)` 即回滚分支；rethrow 前须先清登记表，
      // 且清空必须发生在回滚写回（committed.reversed）之前，否则回滚后
      // 残留条目会被下一轮成功提交的 _flushPendingChmods 套到旧文件上。
      final rollback = slice(src, '} catch (e) {', 'rethrow;');
      expect(
        rollback.contains('_pendingChmods.clear();'),
        isTrue,
        reason: '回滚路径必须清空权限复原登记表',
      );
      final clearIdx = rollback.indexOf('_pendingChmods.clear();');
      final loopIdx = rollback.indexOf('committed.reversed');
      expect(loopIdx, greaterThan(clearIdx), reason: '清空应先于回滚写回执行');
    });
  });

  group('A2-4 回收站名剥离单一来源', () {
    test('A2-4 trashStripOriginalName 恢复原名与 pid-rand 收紧', () {
      // 新格式 <stamp>_<pid-rand>_<原名>：合法 pid-rand 后缀剥离，原名复原。
      expect(
        WorkspaceFs.trashStripOriginalName(
          '1712345678_501-k3j2h9_.ssh-x_config',
        ),
        '.ssh-x_config',
        reason: '原名含连字符段（.ssh-x_config）不误剥',
      );
      expect(
        WorkspaceFs.trashStripOriginalName('1712345678_501-k3j2h9_.ssh_config'),
        '.ssh_config',
      );
      expect(
        WorkspaceFs.trashStripOriginalName('1712345678_501-k3j2h9_2_.env'),
        '.env',
        reason: '碰撞计数段（纯数字）一并剥离',
      );
      // 旧格式 <stamp>_<原名>：原名首段含 '-'（.ssh-x_config）此前被误判为
      // 新格式 pid-rand 剥错恢复名，收紧后须原样保留。
      expect(
        WorkspaceFs.trashStripOriginalName('1712345678_.ssh-x_config'),
        '.ssh-x_config',
      );
      // 旧格式 <stamp>_<n>_<原名>。
      expect(
        WorkspaceFs.trashStripOriginalName('1712345678_3_notes.txt'),
        'notes.txt',
      );
      // 无前后缀原名原样返回。
      expect(WorkspaceFs.trashStripOriginalName('readme.md'), 'readme.md');
      // A18：原名以"纯数字+下划线"开头——首段非时间戳（<10 位）不认
      // 前缀，整名即原名（此前被当旧格式误剥成 x.txt）。
      expect(
        WorkspaceFs.trashStripOriginalName('123_x.txt'),
        '123_x.txt',
        reason: '短数字首段不是时间戳，不得剥离',
      );
      expect(
        WorkspaceFs.trashStripOriginalName('2026_notes_v2.md'),
        '2026_notes_v2.md',
      );
      // 敏感复检经单一来源仍然生效。
      expect(
        WorkspaceFs.isSensitiveTrashEntry('1712345678_501-k3j2h9_2_.env'),
        isTrue,
      );
      expect(WorkspaceFs.isSensitiveTrashEntry('1712345678_.env'), isTrue);
      expect(
        WorkspaceFs.isSensitiveTrashEntry('1712345678_501-k3j2h9_readme.md'),
        isFalse,
      );
    });
  });

  group('A2-5 跨盘删除回退预算', () {
    test('A2-5 回退拷贝前有条目/字节预算且超限抛 StateError', () {
      final src = libSource('workspace/workspace_controller_files.dart');
      final deletePaths = slice(
        src,
        'Future<List<String>> deletePaths(',
        'bool get _hasWorkspaceSafe',
      );
      expect(
        deletePaths.contains('budgetEntries > 50000'),
        isTrue,
        reason: '5 万条目预算存在',
      );
      expect(
        deletePaths.contains('budgetBytes > 512 * 1024 * 1024'),
        isTrue,
        reason: '512MB 字节预算存在',
      );
      expect(
        deletePaths.contains('回收站拷贝已中止'),
        isTrue,
        reason: '超预算抛 StateError 且文案可定位',
      );
      // 预算在回退拷贝开始之前完成（无半拷贝残留）。
      final budgetIdx = deletePaths.indexOf('budgetEntries > 50000');
      final copyIdx = deletePaths.indexOf(
        'await Directory(dest).create(recursive: true);',
      );
      expect(copyIdx, greaterThan(budgetIdx));
    });
  });

  group('A2-6 Landlock 预编码缓冲释放', () {
    test('A2-6 fork 失败与成功路径均释放预编码缓冲（行为）', () async {
      final root = await Directory.systemTemp.createTemp('a2-6-landlock-');
      addTearDown(() async {
        try {
          if (await root.exists()) await root.delete(recursive: true);
        } catch (_) {}
      });

      // 路径一：fork 失败（child < 0）——同样必须释放。
      final fail = FakeLandlockSyscalls(-1);
      final failRes = await LandlockSandbox.run(
        command: 'echo hi',
        workspaceRoot: root.path,
        tier: LandlockTier.readOnly,
        syscalls: fail,
      );
      expect(failRes.refused, isNotNull);
      expect(failRes.refused, contains('fork 失败'));
      expect(
        fail.released,
        hasLength(1),
        reason: 'fork 失败路径此前泄漏 4 块预编码内存，现须释放',
      );

      // 路径二：fork 成功（父侧收割正常）——父侧 fork 后即释。
      final ok = FakeLandlockSyscalls(4242);
      final okRes = await LandlockSandbox.run(
        command: 'echo hi',
        workspaceRoot: root.path,
        tier: LandlockTier.readOnly,
        syscalls: ok,
      );
      expect(okRes.exitCode, 0);
      expect(ok.released, hasLength(1), reason: '成功路径父侧也须释放预编码缓冲');
    });

    test('A2-6 接口声明/四块内存 free/两处调用点（源码断言）', () {
      final src = libSource('fs/landlock_sandbox.dart');
      // 要素一：接口新增抽象方法声明。
      expect(
        src.contains('void releaseShellExec(LandlockShellExec prep);'),
        isTrue,
        reason: 'LandlockSyscalls 须声明 releaseShellExec',
      );
      // 要素二：_Libc.releaseShellExec 释放四块预编码内存。
      final libcImpl = slice(
        src,
        '父进程 fork 后即释预编码缓冲',
        'void exitProcess(int code)',
      );
      for (final buf in ['pathBuf', 'cBuf', 'wBuf', 'argvBuf']) {
        expect(
          libcImpl.contains('_freeFn(prep.$buf.cast())'),
          isTrue,
          reason: '预编码缓冲 $buf 必须被 free',
        );
      }
      // 要素三：run() 内 fork 失败/成功两处调用点。
      expect(
        'sc.releaseShellExec(prep)'.allMatches(src).length,
        greaterThanOrEqualTo(2),
        reason: 'run() 须有 fork 失败与成功两处释放调用',
      );
    });
  });

  group('A2-7 恢复删除分支退避重试', () {
    test('A2-7 删除分支 5/25/50ms 退避重试后仍失败才上抛', () {
      final src = libSource('version/checkpoint_store_commit.dart');
      final seg = slice(src, '// A2-7：删除同样走重试', '恢复删除失败（目标可能被占用）');
      for (final anchor in [
        'Duration(milliseconds: 5)',
        'Duration(milliseconds: 25)',
        'Duration(milliseconds: 50)',
        'await target.delete()',
        'lastDeleteError',
      ]) {
        expect(seg.contains(anchor), isTrue, reason: '缺少锚点：$anchor');
      }
    });
  });

  group('A2-8 拷贝成功删源失败上浮', () {
    test('A2-8 回退路径 delete 调用不在吞错 try 内', () {
      final src = libSource('workspace/workspace_controller_files.dart');
      final deletePaths = slice(
        src,
        'Future<List<String>> deletePaths(',
        'bool get _hasWorkspaceSafe',
      );
      // 剥掉 // 注释后再做结构判定，避免注释里的"catch"字样误报。
      final codeOnly = deletePaths
          .split('\n')
          .map((line) => line.replaceFirst(RegExp(r'//.*$'), ''))
          .join('\n');
      final okIdx = codeOnly.indexOf('if (copyOk) {');
      final delIdx = codeOnly.indexOf(
        'await Directory(abs).delete(recursive: true);',
      );
      expect(okIdx, greaterThanOrEqualTo(0), reason: 'copyOk 分支存在');
      expect(delIdx, greaterThan(okIdx), reason: '删源在拷贝成功分支内');
      expect(
        codeOnly.substring(okIdx, delIdx).contains(RegExp(r'catch\s*\(')),
        isFalse,
        reason: '删源调用不得被吞错 try/catch 包裹（失败必须上浮）',
      );
      expect(deletePaths.contains('// A2-8'), isTrue);
    });
  });

  group('A2-9 恢复删除跳过链接并留痕', () {
    test('A2-9 恢复删除遇符号链接跳过且 skippedLinks 日志留痕（行为）', () async {
      if (Platform.isWindows) return; // CI Windows 创建 symlink 需额外权限。
      final root = await Directory.systemTemp.createTemp('restore-link-root-');
      final outside = await Directory.systemTemp.createTemp(
        'restore-link-outside-',
      );
      final store = CheckpointStore();
      try {
        await store.bindProject(root.path);
        final target = File(p.join(root.path, 'a.txt'));
        final keep = File(p.join(root.path, 'keep.txt'));
        final outsideFile = File(p.join(outside.path, 'outside.txt'));
        await outsideFile.writeAsString('v1');
        await target.writeAsString('v1');
        await keep.writeAsString('one');
        final withFile = await store.checkpoint(
          message: 'chore: with file',
          kind: 'manual',
        );
        expect(withFile, isNotNull);

        // 第二版删除 a.txt 并推进 keep.txt；随后把现场恢复到第一版内容，
        // 使 restore 到第二版时同时包含一个删除操作和一个写入操作。
        await target.delete();
        await keep.writeAsString('two');
        final withoutFile = await store.checkpoint(
          message: 'chore: without file',
          kind: 'manual',
        );
        expect(withoutFile, isNotNull);
        await target.writeAsString('v1');
        await keep.writeAsString('one');

        // 复检→提交窗口把删除目标换成链接，链接指向内容相同的区外文件。
        // 旧实现会在统一门禁抛 StateError，整轮恢复中止；修复后必须跳过
        // 该删除、继续写入 keep.txt，且链接与区外目标都保持原样。
        CheckpointStore.debugModifyBeforeRestoreApply = (rel) async {
          if (rel != 'a.txt') return;
          if (await target.exists()) await target.delete();
          await Link(target.path).create(outsideFile.path);
        };
        await store.restoreWorkspaceTo(withoutFile!.id);

        expect(
          FileSystemEntity.typeSync(target.path, followLinks: false),
          FileSystemEntityType.link,
          reason: '恢复不得删除最终符号链接',
        );
        expect(await Link(target.path).target(), outsideFile.path);
        expect(await outsideFile.readAsString(), 'v1');
        expect(await keep.readAsString(), 'two', reason: '跳过链接删除不得中止同轮其他恢复操作');
      } finally {
        CheckpointStore.debugModifyBeforeRestoreApply = null;
        store.dispose();
        if (await root.exists()) await root.delete(recursive: true);
        if (await outside.exists()) await outside.delete(recursive: true);
      }
    });

    test('A2-9 恢复删除链接计入 skippedLinks 并收尾留痕（源码断言）', () {
      final src = libSource('version/checkpoint_store_commit.dart');
      expect(
        src.contains('final skippedLinks = <String>{};'),
        isTrue,
        reason: '删除分支链接跳过集合存在',
      );
      final deleteBranch = slice(
        src,
        'if (!op.delete) continue;',
        'if (skippedLinks.isNotEmpty)',
      );
      expect(
        deleteBranch.contains('FileSystemEntityType.link'),
        isTrue,
        reason: '删除分支有链接判定',
      );
      expect(
        deleteBranch.contains('skippedLinks.add(op.rel);'),
        isTrue,
        reason: '链接目标计入 skippedLinks',
      );
      final tail = slice(src, 'if (skippedLinks.isNotEmpty)', '} catch (e) {');
      expect(
        tail.contains('AppLogger.instance.warn'),
        isTrue,
        reason: '收尾经日志通道留痕',
      );
      expect(tail.contains('提交跳过链接目标'), isTrue, reason: '留痕文案含跳过链接目标');
    });
  });

  group('B组 文件安全与版本管理（源码口径）', () {
    test('B2 恢复链逐文件流水线：_WsOp 惰性加载，不再预构建全量 bytes', () {
      final commit = libSource('version/checkpoint_store_commit.dart');
      expect(
        commit.contains('_WsOp.write(entry.key, () async {'),
        isTrue,
        reason: '_applyTreeToWorkspace 改惰性加载器',
      );
      expect(
        commit.contains('await op.load?.call()'),
        isTrue,
        reason: 'staging 阶段逐文件 读→写→释放',
      );
      expect(
        commit.contains('this.bytes'),
        isFalse,
        reason: '_WsOp 不再持有全量 bytes 字段',
      );
      expect(
        commit.contains('rename 前中止'),
        isTrue,
        reason: 'missing 统一在 rename 前中止（失败回滚语义保持）',
      );
      final restore = libSource('version/checkpoint_store_restore.dart');
      expect(
        restore.contains('() async => bytes'),
        isTrue,
        reason: '_syncPathToLatest 同走惰性加载通道',
      );
      expect(
        restore.contains('textOp.skip = true'),
        isTrue,
        reason: 'redo 回放 TOCTOU 直通经 skip 信号（不写不删，不按 missing 中止）',
      );
    });

    test('B3 元数据读取统一 readMetadataBounded(8MB)，jsonDecode 裸读收口', () {
      expect(
        libSource(
          'version/checkpoint_store.dart',
        ).contains('static Future<String?> readMetadataBounded'),
        isTrue,
        reason: '有界元数据读助手存在（cap 8MB）',
      );
      for (final f in [
        'checkpoint_store_persist.dart',
        'checkpoint_store_manifest.dart',
        'checkpoint_store_diffing.dart',
        'checkpoint_store_atomic.dart',
      ]) {
        final src = libSource('version/$f');
        expect(
          src.contains('readAsString())'),
          isFalse,
          reason: '$f 的 jsonDecode 元数据裸读全部收口到 readMetadataBounded',
        );
        expect(src.contains('readMetadataBounded'), isTrue);
      }
    });

    test('B5 _loadTree 缓存复检词法化（无 typeSync）', () {
      final src = libSource('version/checkpoint_store_blobs.dart');
      final cacheIdx = src.indexOf('if (_treeCache.containsKey(id)) {');
      expect(cacheIdx, greaterThanOrEqualTo(0));
      final cacheEnd = src.indexOf('final versions = _versionsDir;', cacheIdx);
      final cacheBody = src.substring(cacheIdx, cacheEnd);
      expect(
        cacheBody.contains('_isLexicallySafeRel'),
        isTrue,
        reason: '缓存命中复检改纯词法门禁',
      );
      expect(
        cacheBody.contains('_isSafeRestoreRel'),
        isFalse,
        reason: '复检不再走每 key typeSync 的完整门禁',
      );
      expect(src.contains('bool _isLexicallySafeRel'), isTrue);
    });

    test('B6 项目锁复检失败清理本进程 pid 残留（两个分支）', () {
      final src = libSource('workspace/workspace_controller_locks.dart');
      expect(
        RegExp(r'// B6：').allMatches(src).length,
        greaterThanOrEqualTo(2),
        reason: '陈旧锁与空锁两个复检分支都必须清理残留',
      );
      expect(
        src.contains('await _deleteLockFileIfOwned(lockPath);'),
        isTrue,
        reason: '复检失败经属主校验清理（对端已接管时自动不动）',
      );
    });

    test('B7 文件树 git status 改带 kill 的有界执行', () {
      final tree = libSource('workspace/workspace_controller_tree.dart');
      expect(tree.contains('GitSnapshot.runProcessBounded'), isTrue);
      expect(
        tree.contains('.timeout(const Duration(seconds: 8))'),
        isFalse,
        reason: 'Process.run().timeout 的超时孤儿模式已移除',
      );
      final ws = libSource('workspace/workspace_controller.dart');
      expect(
        ws.contains(
          "import '../version/checkpoint_store.dart' show CheckpointStore, GitSnapshot;",
        ),
        isTrue,
      );
    });

    test('B10 批量 chmod 改 runProcessBounded', () {
      final src = libSource('version/checkpoint_store.dart');
      final flushIdx = src.indexOf('Future<void> _flushPendingChmods');
      final body = src.substring(
        flushIdx,
        src.indexOf('static bool Function(String rel)?', flushIdx),
      );
      expect(body.contains('GitSnapshot.runProcessBounded'), isTrue);
      expect(
        body.contains('Process.run'),
        isFalse,
        reason: 'Process.run().timeout 超时孤儿模式已移除',
      );
    });

    test('B11 capture 读后死代码分支已删除', () {
      final src = libSource('version/checkpoint_store_capture.dart');
      expect(
        src.contains('if (hash != null && !result.containsKey(rel))'),
        isFalse,
        reason: 'hash 已算出后不可能再抛，回填分支恒不可达',
      );
    });

    test('B12 trash 半拷贝清理且不误报已删', () {
      final src = libSource('workspace/workspace_controller_files.dart');
      expect(src.contains('B12：半拷贝清理'), isTrue);
      expect(
        src.contains('await Directory(dest).delete(recursive: true);'),
        isTrue,
        reason: 'copyOk==false 时递归删除半拷贝 dest',
      );
      expect(
        src.contains('回收站拷贝未完成'),
        isTrue,
        reason: '半拷贝上抛（外层 catch 摘除本条：不进 deletedRel、不关 tab）',
      );
    });
  });

  group('A2-10 clearAll 重绑在 busy 内', () {
    test('A2-10 clearAll 借位调 bindProject 且先于 _busy 释放', () {
      final src = libSource('version/checkpoint_store_undo.dart');
      final clearAll = src.substring(src.indexOf('Future<void> clearAll()'));
      final iBusyOn = clearAll.indexOf('_busy = true;');
      final iBorrowUp = clearAll.indexOf('_busyBorrow++');
      final iBind = clearAll.indexOf('await bindProject(_rootPath)');
      final iBorrowDown = clearAll.indexOf('_busyBorrow--');
      final iBusyOff = clearAll.indexOf('_busy = false;');
      expect(iBusyOn, greaterThanOrEqualTo(0));
      expect(iBorrowUp, greaterThan(iBusyOn), reason: '重绑借位须在占 _busy 之后开启');
      expect(iBind, greaterThan(iBorrowUp), reason: 'bindProject 须在借位区间内调用');
      expect(iBorrowDown, greaterThan(iBind), reason: '借位须归还');
      expect(
        iBusyOff,
        greaterThan(iBorrowDown),
        reason: '重绑完成后才释放 _busy（重绑不再暴露在 busy 窗口外）',
      );
      expect(
        RegExp(r'await bindProject\(').allMatches(clearAll).length,
        1,
        reason: 'clearAll 内 bindProject 调用仅此一处，且已被移入 busy 区间',
      );
    });
  });
}
