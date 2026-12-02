// B 组（B39-B45）缺陷修复回归：版本库有界读/git 守卫、工作区删除清理
// 冲突标记、恢复侧车回收、目录改名占位、敏感文件 0600、死代码删除。
// 测试按功能分组、按行为命名（不含轮次标签）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:my_ide/workspace/workspace_controller.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late Directory dir;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('b_hard_');
  });

  tearDown(() async {
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  group('B39 git 守卫：safe.directory + fsmonitor 禁用', () {
    test('capture 不执行仓主 fsmonitor 命令（探针文件不产生）', () async {
      // 复现：capture 的 git status 此前不带 -c core.fsmonitor=false，
      // 仓主配置的 fsmonitor 集成在状态查询时执行任意脚本（S4-13 威胁）。
      final marker = File(p.join(dir.path, 'fsmonitor-ran'));
      final script = File(p.join(dir.path, 'fsmonitor-probe.sh'));
      await script.writeAsString(
        '#!/bin/sh\ntouch "${marker.path}"\nexec true\n',
      );
      try {
        await Process.run('chmod', ['+x', script.path]);
      } catch (_) {}
      final r = await Process.run(
        'git',
        ['init', dir.path],
      );
      if (r.exitCode != 0) return; // 无 git 环境：跳过（不视为失败）。
      await Process.run(
        'git',
        ['-C', dir.path, 'config', 'user.email', 't@t'],
      );
      await Process.run(
        'git',
        ['-C', dir.path, 'config', 'user.name', 't'],
      );
      await File(p.join(dir.path, 'a.txt')).writeAsString('v1');
      // 空仓 rev-parse HEAD 失败：先提交一次，保证 capture 能取到
      // branch/commit（safe.directory 保证属主校验不失败）。
      await Process.run('git', ['-C', dir.path, 'add', '-A']);
      await Process.run('git', ['-C', dir.path, 'commit', '-q', '-m', 'init']);
      // fsmonitor 钩子配置在提交之后再设（写操作自身不禁用 fsmonitor，
      // 提前设会让测试自己的 add/commit 触发探针，污染断言对象）。
      await Process.run(
        'git',
        ['-C', dir.path, 'config', 'core.fsmonitor', script.path],
      );
      final snap = await GitSnapshot.capture(dir.path);
      expect(snap.branch, isNotNull,
          reason: 'B39：safe.directory=* 使 rev-parse 不被拒绝');
      expect(await marker.exists(), isFalse,
          reason: 'B39：core.fsmonitor=false 使状态查询不执行仓主脚本');
    });
  });

  group('B40/B41 有界读：tree JSON 8MB / 旧 snapshots 2MB', () {
    test('超大树/快照文件命中有界读：readMetadataBounded 返回 null（不 OOM）',
        () async {
      // B40/B41：readMetadataBounded(8MB)/readFileBounded(2MB) 是各读点
      // 的统一闸门——_loadTree 的 tree JSON 与 fileContentAt 的旧
      // snapshots 直读均走它们；超限即 null（调用方按损坏/超限处理），
      // 不再 readAsString 全量进内存。
      final big = File(p.join(dir.path, 'big.json'));
      await big.writeAsString('{"files":${'  "x":"${'a' * (10 * 1024 * 1024)}"'}}');
      expect(await CheckpointStore.readMetadataBounded(big), isNull,
          reason: 'B40：8MB 上限外的 tree JSON 返回 null');
      expect(await CheckpointStore.readFileBounded(big, 2 * 1024 * 1024), isNull,
          reason: 'B41：2MB 上限外返回 null');
      // 门限内仍可读（正常 tree 不受影响）。
      final small = File(p.join(dir.path, 'small.json'));
      await small.writeAsString('{"files":{"a.txt":"x"}}');
      expect(await CheckpointStore.readMetadataBounded(small), contains('a.txt'));
    });

    test('超大 trees/<id>.json 的版本读取不崩溃、不 OOM', () async {
      final s = CheckpointStore();
      await s.bindProject(dir.path);
      await File(p.join(dir.path, 'a.txt')).writeAsString('v1');
      final info = await s.checkpoint(message: 'x');
      // 注入超大（10MB）tree JSON：覆盖后读取链路只能走有界读。
      final treeFile = File(p.join(dir.path, '.my_ide', 'versions', 'trees',
          '${info!.id}.json'));
      await treeFile.writeAsString('{"files":${'  "x":"${'a' * (10 * 1024 * 1024)}"'}}');
      // 不崩溃（snapshots 兼容或损坏分支二选一），且不再全量 readAsString。
      String? content;
      try {
        content = await s.fileContentAt(info.id, 'a.txt');
      } on StateError catch (_) {
        content = null; // 损坏分支：版本数据缺失
      }
      expect(content, anyOf(isNull, 'v1', ''));
      s.dispose();
    });

    test('旧 snapshots 格式大文件按超限跳过（2MB 门禁）', () async {
      final s = CheckpointStore();
      await s.bindProject(dir.path);
      await File(p.join(dir.path, 'a.txt')).writeAsString('v1');
      final info = await s.checkpoint(message: 'x');
      // 构造旧兼容格式：删 tree，建 snapshots/<id>/big.bin（3MB）。
      final treeFile = File(p.join(dir.path, '.my_ide', 'versions', 'trees',
          '${info!.id}.json'));
      await treeFile.delete();
      final snap = Directory(p.join(dir.path, '.my_ide', 'versions',
          'snapshots', info.id));
      await snap.create(recursive: true);
      await File(p.join(snap.path, 'big.bin'))
          .writeAsString('x' * (3 * 1024 * 1024));
      // B41：超 2MB 的兼容文件被跳过（R9-A2 同口径）→ 记录为空/无内容。
      expect(await s.fileContentAt(info.id, 'big.bin'), anyOf(isNull, ''));
      s.dispose();
    });
  });

  group('B42 删除清理冲突标记', () {
    test('删除带冲突标记文件后重名重建：外部变更检测恢复', () async {
      final c = WorkspaceController();
      await c.openFolder(dir.path);
      final f = File(p.join(dir.path, 'a.txt'));
      await f.writeAsString('base');
      // 标记冲突（编辑器三向合并路径）：外部写入避开 watch，直接 markConflict。
      c.markConflict(f.path);
      expect(c.hasConflict(f.path), isTrue);
      // 删除（进回收站）后标记应一并清。
      await c.deletePaths([f.path]);
      expect(c.hasConflict(f.path), isFalse,
          reason: 'B42：删除时清冲突标记');
      // 重名重建：watch/扫描不再被残留标记短路。
      await f.writeAsString('new');
      expect(c.hasConflict(f.path), isFalse);
      c.dispose();
    });
  });

  group('B43 恢复暂存侧车残留回收', () {
    test('.myide-restore 崩溃残留在绑定时回收', () async {
      final s = CheckpointStore();
      await s.bindProject(dir.path);
      // 崩溃残留：target 存在 → 应被删除。侧车与 target 同目录同级
      // （`<target>.<micros>-<rand>.myide-restore`），nonce 段严格结构匹配。
      await File(p.join(dir.path, 'target.txt')).writeAsString('new');
      final residue = File(
        p.join(dir.path, 'target.txt.1700000000000000-abc123.myide-restore'),
      );
      await residue.writeAsString('stale');
      final s2 = CheckpointStore();
      await s2.bindProject(dir.path); // 再绑一次触发对账。
      expect(await residue.exists(), isFalse,
          reason: 'B43：崩溃残留（target 存在）被回收');
      s.dispose();
      s2.dispose();
    });
  });

  group('B44 目录改名占位', () {
    test('预占空目标目录时 rename 中止且不丢外部目录', () async {
      final c = WorkspaceController();
      await c.openFolder(dir.path);
      final src = Directory(p.join(dir.path, 'src'));
      await src.create();
      await File(p.join(src.path, 'f.txt')).writeAsString('x');
      final dst = Directory(p.join(dir.path, 'dst'));
      await dst.create(); // 外部并发新建的空目录。
      // 删除 src 下的占位？无占位。直接 rename：
      final res = await c.renamePathDetailed(src.path, dst.path);
      expect(res.path, isNull, reason: 'B44：目标被外部占用时中止');

      expect(await dst.exists(), isTrue, reason: '外部空目录保留（未被顶掉）');
      expect(await src.exists(), isTrue, reason: '源目录保持原状');
      c.dispose();
    });
  });

  group('B45 恢复新建敏感文件 0600', () {
    test('敏感命名（.pem）恢复重建后 mode 收敛 0600', () async {
      if (Platform.isWindows) return; // POSIX mode 语义仅非 Windows。
      final s = CheckpointStore();
      await s.bindProject(dir.path);
      await File(p.join(dir.path, 'k.pem')).writeAsString('-----BEGIN-----');
      await Process.run('chmod', ['600', p.join(dir.path, 'k.pem')]);
      final id1 = await s.checkpoint(message: 'x');
      // 删除原文件 → 恢复到 id1（原文件不存在 → 走创建分支）。
      await File(p.join(dir.path, 'k.pem')).delete();
      await s.restoreWorkspaceTo(id1!.id, force: true);
      final restored = File(p.join(dir.path, 'k.pem'));
      expect(await restored.exists(), isTrue);
      final mode = (await restored.stat()).mode & 0xFFF;
      expect(mode, 384, reason: 'B45：敏感文件恢复重建后 0600（十进制 384）');
      s.dispose();
    });
  });

  test('B46：conflictPaths 死 getter 已删除（源码口径）', () {
    final src = File('lib/workspace/workspace_controller_conflict.dart')
        .readAsStringSync();
    expect(src.contains('get conflictPaths'), isFalse,
        reason: 'B46：全库零引用死 getter 已删除');
  });
}