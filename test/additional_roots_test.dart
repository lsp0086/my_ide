import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/fs/workspace_fs.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:my_ide/workspace/workspace_controller.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// F7 多根工作区（附加根）：fs 收敛点/校验/控制器/持久化/快照边界。
void main() {
  late Directory root;
  late Directory extra;
  late WorkspaceController c;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('f7-main-');
    extra = await Directory.systemTemp.createTemp('f7-extra-');
    c = WorkspaceController();
    await c.openFolder(root.path);
  });

  tearDown(() async {
    await c.closeWorkspace();
    c.dispose();
    // 注册表清理：防静态附加根跨测试残留（fail-closed 不依赖用例自身注销）。
    WorkspaceFs.setAdditionalRoots(root.path, const []);
    for (final d in [root, extra]) {
      try {
        if (await d.exists()) await d.delete(recursive: true);
      } catch (_) {}
    }
  });

  group('F7 附加根 fs 收敛点（zoneOf/审批范围）', () {
    test('注册后附加根内路径判区内；注销后回到区外；区外仍拒', () {
      WorkspaceFs.setAdditionalRoots(root.path, [extra.path]);
      final fs = WorkspaceFs(rootPath: root.path);
      final inside = File(p.join(extra.path, 'a.txt'))
        ..writeAsStringSync('x');
      expect(fs.zoneOf(inside.path), FsZone.inside);
      // 未落盘的附加根子路径（realpath 父目录解析）同样判区内。
      expect(fs.zoneOf(p.join(extra.path, 'sub', 'b.txt')), FsZone.inside);
      // 区外仍拒。
      expect(fs.zoneOf('/etc/passwd'), FsZone.outside);
      WorkspaceFs.setAdditionalRoots(root.path, const []);
      expect(fs.zoneOf(inside.path), FsZone.outside);
    });

    test('附加根内敏感相对路径仍判 sensitive（.ssh 不豁免）', () async {
      WorkspaceFs.setAdditionalRoots(root.path, [extra.path]);
      Directory(p.join(extra.path, '.ssh')).createSync();
      File(p.join(extra.path, '.ssh', 'id_rsa')).writeAsStringSync('k');
      final fs = WorkspaceFs(rootPath: root.path);
      expect(
        fs.zoneOf(p.join(extra.path, '.ssh', 'id_rsa')),
        FsZone.sensitive,
      );
    });

    test('附加根下写/读走区内审批档位成功；两根之外仍拒', () async {
      WorkspaceFs.setAdditionalRoots(root.path, [extra.path]);
      final tools = AgentTools(rootPath: root.path);
      // 收敛点判定：附加根路径按区内档位（approveCreateInside 同通道）。
      expect(tools.fs.zoneOf(p.join(extra.path, 'new.txt')), FsZone.inside);
      final w = await tools.execute('write_file', {
        'path': p.join(extra.path, 'new.txt'),
        'content': 'hello extra',
      });
      expect(w.ok, isTrue, reason: w.output);
      expect(
        await File(p.join(extra.path, 'new.txt')).readAsString(),
        'hello extra',
      );
      final r = await tools.execute('read_file', {
        'path': p.join(extra.path, 'new.txt'),
      });
      expect(r.ok, isTrue, reason: r.output);
      expect(r.output, contains('hello extra'));
      final outside = await Directory.systemTemp.createTemp('f7-outside-');
      addTearDown(() async {
        try {
          await outside.delete(recursive: true);
        } catch (_) {}
      });
      final wOut = await tools.execute('write_file', {
        'path': p.join(outside.path, 'x.txt'),
        'content': 'no',
      });
      expect(wOut.ok, isFalse, reason: wOut.output);
      expect(File(p.join(outside.path, 'x.txt')).existsSync(), isFalse);
    });

    test('附加根内 symlink 逃逸拒写（终点链接指向根外）', () async {
      WorkspaceFs.setAdditionalRoots(root.path, [extra.path]);
      // 区外终点用独立临时目录文件而非 /etc/passwd：POSIX 之外平台
      // 该路径不存在，读取即抛（Windows errno 3），断言链断在平台差异。
      final outside = await Directory.systemTemp.createTemp('f7-leak-');
      addTearDown(() async {
        try {
          await outside.delete(recursive: true);
        } catch (_) {}
      });
      final outsideFile = File(p.join(outside.path, 'passwd'))
        ..writeAsStringSync('root:x:0:0');
      await Link(p.join(extra.path, 'leak')).create(outsideFile.path);
      final tools = AgentTools(rootPath: root.path);
      final w = await tools.execute('write_file', {
        'path': p.join(extra.path, 'leak'),
        'content': 'evil',
      });
      expect(w.ok, isFalse, reason: w.output);
      // 拒因可能是 read-before-write（链接跟随视为已存在）或链接检查，
      // 安全口径一致：拒写且区外终点文件未被改动。
      expect(outsideFile.readAsStringSync(), isNot(contains('evil')));
    });
  });

  group('F7 附加根校验：重复/嵌套拒绝', () {
    test('与主根/既有附加根重复或嵌套一律拒绝', () async {
      expect(
        WorkspaceFs.validateAdditionalRoot(root.path, root.path, const []),
        isNotNull,
        reason: '与主根相同拒绝',
      );
      final child = Directory(p.join(root.path, 'child'))..createSync();
      expect(
        WorkspaceFs.validateAdditionalRoot(child.path, root.path, const []),
        isNotNull,
        reason: '主根子目录（嵌套）拒绝',
      );
      expect(
        WorkspaceFs.validateAdditionalRoot(
          root.parent.path,
          root.path,
          const [],
        ),
        isNotNull,
        reason: '主根父目录（反向嵌套）拒绝',
      );
      expect(
        WorkspaceFs.validateAdditionalRoot(extra.path, root.path, [extra.path]),
        isNotNull,
        reason: '与既有附加根重复拒绝',
      );
      final extraChild = Directory(p.join(extra.path, 'sub'))..createSync();
      expect(
        WorkspaceFs.validateAdditionalRoot(
          extraChild.path,
          root.path,
          [extra.path],
        ),
        isNotNull,
        reason: '与既有附加根嵌套拒绝',
      );
      expect(
        WorkspaceFs.validateAdditionalRoot('/nonexistent_dir_f7', root.path, const []),
        isNotNull,
        reason: '不存在的文件夹拒绝',
      );
      final other = await Directory.systemTemp.createTemp('f7-other-');
      addTearDown(() async {
        try {
          await other.delete(recursive: true);
        } catch (_) {}
      });
      expect(
        WorkspaceFs.validateAdditionalRoot(other.path, root.path, [extra.path]),
        isNull,
        reason: '无关目录合法',
      );
    });

    test('symlink 别名指向主根被拒（realpath 层）', () async {
      await Link(p.join(extra.path, 'alias-root')).create(root.path);
      expect(
        WorkspaceFs.validateAdditionalRoot(
          p.join(extra.path, 'alias-root'),
          root.path,
          const [],
        ),
        isNotNull,
      );
    });
  });

  group('F7 控制器：两根展示/持久化/切换清空', () {
    test('addAdditionalRoot 后树含两根（并列顶级节点，可懒展开）', () async {
      final err = await c.addAdditionalRoot(extra.path);
      expect(err, isNull);
      expect(c.additionalRoots, [p.normalize(extra.path)]);
      expect(c.tree, hasLength(2));
      expect(c.tree.last.path, p.normalize(extra.path));
      expect(c.tree.last.isDirectory, isTrue);
      await c.expandDir(extra.path);
      expect(c.tree.last.childrenLoaded, isTrue);
    });

    test('重复/嵌套/上限（≤4）拒绝', () async {
      expect(await c.addAdditionalRoot(root.path), isNotNull);
      final child = Directory(p.join(root.path, 'sub2'))..createSync();
      expect(await c.addAdditionalRoot(child.path), isNotNull);
      expect(await c.addAdditionalRoot(extra.path), isNull);
      expect(await c.addAdditionalRoot(extra.path), isNotNull);
      for (var i = 0; i < 3; i++) {
        final d = await Directory.systemTemp.createTemp('f7-cap-');
        addTearDown(() async {
          try {
            await d.delete(recursive: true);
          } catch (_) {}
        });
        expect(await c.addAdditionalRoot(d.path), isNull);
      }
      final overflow = await Directory.systemTemp.createTemp('f7-over-');
      addTearDown(() async {
        try {
          await overflow.delete(recursive: true);
        } catch (_) {}
      });
      expect(await c.addAdditionalRoot(overflow.path), contains('最多'));
    });

    test('session.json 持久化，重开同项目恢复附加根', () async {
      await c.addAdditionalRoot(extra.path);
      await c.persistSessionNow();
      final session = File(
        p.join(root.path, '.my_ide', 'session.json'),
      ).readAsStringSync();
      expect(session, contains('additionalRoots'));
      await c.closeWorkspace();
      final c2 = WorkspaceController();
      await c2.openFolder(root.path);
      addTearDown(() async {
        await c2.closeWorkspace();
        c2.dispose();
      });
      expect(c2.additionalRoots, [p.normalize(extra.path)]);
      expect(c2.tree, hasLength(2));
    });

    test('切换项目即清空附加根', () async {
      await c.addAdditionalRoot(extra.path);
      final root2 = await Directory.systemTemp.createTemp('f7-main2-');
      addTearDown(() async {
        try {
          await root2.delete(recursive: true);
        } catch (_) {}
      });
      final err = await c.openFolder(root2.path);
      expect(err, isNull);
      expect(c.additionalRoots, isEmpty);
      expect(c.tree, hasLength(1));
    });

    test('removeAdditionalRoot 收回树并注销 fs 注册', () async {
      await c.addAdditionalRoot(extra.path);
      File(p.join(extra.path, 'a.txt')).writeAsStringSync('x');
      await c.removeAdditionalRoot(extra.path);
      expect(c.additionalRoots, isEmpty);
      expect(c.tree, hasLength(1));
      expect(
        WorkspaceFs(rootPath: root.path).zoneOf(p.join(extra.path, 'a.txt')),
        FsZone.outside,
        reason: '移除后附加根路径必须回到区外（不再进审批范围）',
      );
    });

    test('附加根下 UI 文件操作：新建/删除按多根围栏放行', () async {
      await c.addAdditionalRoot(extra.path);
      final created = await c.createFile(extra.path, 'ui-made.txt');
      expect(created, isNotNull);
      expect(File(p.join(extra.path, 'ui-made.txt')).existsSync(), isTrue);
      final deleted = await c.deletePaths([created!]);
      expect(deleted, ['ui-made.txt']);
      expect(File(p.join(extra.path, 'ui-made.txt')).existsSync(), isFalse);
      // 区外新建仍拒
      final outside = await Directory.systemTemp.createTemp('f7-ui-out-');
      addTearDown(() async {
        try {
          await outside.delete(recursive: true);
        } catch (_) {}
      });
      expect(await c.createFile(outside.path, 'nope.txt'), isNull);
    });
  });

  group('F7 边界：快照仍只含主根', () {
    test('checkpoint 不包含附加根文件', () async {
      await c.addAdditionalRoot(extra.path);
      await File(p.join(root.path, 'main-file.txt')).writeAsString('main');
      await File(
        p.join(extra.path, 'EXTRA_ONLY_MARKER.txt'),
      ).writeAsString('extra');
      final store = CheckpointStore();
      await store.bindProject(root.path);
      addTearDown(() => store.dispose());
      final info = await store.checkpoint(message: 'chore: f7', kind: 'manual');
      expect(info, isNotNull);
      expect(info!.files, contains('main-file.txt'));
      expect(
        info.files.where((f) => f.contains('EXTRA_ONLY_MARKER')).toList(),
        isEmpty,
        reason: '附加根文件不得进入 checkpoint 快照（只锚主根）',
      );
    });

    test('B3：主根别名指向附加根的区内别名写放行（多根口径收敛）', () async {
      WorkspaceFs.setAdditionalRoots(root.path, [extra.path]);
      Directory(p.join(extra.path, 'sub')).createSync(recursive: true);
      final targetFile = File(p.join(extra.path, 'sub', 't.txt'))
        ..writeAsStringSync('v1');
      // 主根内 alias -> 附加根内文件：终点 realpath 落在注册根（附加根）
      // 内 = 区内别名，非逃逸。旧判以主根为基准比对别名终点即误拒。
      await Link(p.join(root.path, 'alias')).create(targetFile.path);
      final tools = AgentTools(rootPath: root.path);
      // 读侧跟随别名建立基线（读侧允许跟随不受影响）。
      final r = await tools.execute('read_file', {'path': 'alias'});
      expect(r.ok, isTrue, reason: r.output);
      // 写侧：insideAnyRootReal 多根口径放行（与 _isOutsideAfterRealpath
      // 同一收敛点），内容按提交前字节回滚基线可比对。
      final w = await tools.execute('write_file', {
        'path': 'alias',
        'content': 'v2-via-alias',
        'expectedContent': 'v1',
      });
      expect(w.ok, isTrue, reason: w.output);
      expect(await targetFile.readAsString(), 'v2-via-alias');
      // 逃逸对照：主根 alias2 -> 区外，仍拒（realpath 不落任何注册根）。
      final outside = await Directory.systemTemp.createTemp('f7-alias2-');
      addTearDown(() async {
        try {
          await outside.delete(recursive: true);
        } catch (_) {}
      });
      final outsideFile = File(p.join(outside.path, 'passwd'))
        ..writeAsStringSync('root:x:0:0');
      await Link(p.join(root.path, 'alias2')).create(outsideFile.path);
      final wOut = await tools.execute('write_file', {
        'path': 'alias2',
        'content': 'evil',
      });
      expect(wOut.ok, isFalse, reason: wOut.output);
      expect(outsideFile.readAsStringSync(), isNot(contains('evil')));
    });
  });

  group('E1 多根写侧链接门禁：父链以主根+全部附加根为界', () {
    test('附加根内中间段外链：以主根为基准的 isWriteLink 判链接', () async {
      WorkspaceFs.setAdditionalRoots(root.path, [extra.path]);
      // 复现：附加根内 `/extra/a -> 区外目录`，目标 `/extra/a/evil.txt`。
      // 旧实现父链循环只以主根为界，首轮迭代即判附加根内路径"不在主根
      // 跨度"而 break，中间链接段永不检测（/extra/a→/etc 写穿）。
      final outside = await Directory.systemTemp.createTemp('e1-leak-');
      addTearDown(() async {
        try {
          await outside.delete(recursive: true);
        } catch (_) {}
      });
      await Link(p.join(extra.path, 'a')).create(outside.path);
      // 主根为基准（旧缺陷口径：调用方只传主根时附加根内路径被放行）。
      expect(
        WorkspaceFs.isWriteLink(p.join(extra.path, 'a', 'evil.txt'), root.path),
        isTrue,
        reason: '附加根内父链外联段必须被判出（多根边界）',
      );
      // 附加根自身为基准同样判出（containingRootOf 收敛路径）。
      expect(
        WorkspaceFs.isWriteLink(
          p.join(extra.path, 'a', 'evil.txt'),
          extra.path,
        ),
        isTrue,
      );
      // 区外终点文件未被写入。
      expect(File(p.join(outside.path, 'evil.txt')).existsSync(), isFalse);
      // 端到端：AgentTools 写路径拒绝。
      final tools = AgentTools(rootPath: root.path);
      final w = await tools.execute('write_file', {
        'path': p.join(extra.path, 'a', 'evil.txt'),
        'content': 'evil',
      });
      expect(w.ok, isFalse, reason: w.output);
      expect(File(p.join(outside.path, 'evil.txt')).existsSync(), isFalse);
      // 对照：附加根内普通路径（无外链段）写成功，多根边界不放宽正常写。
      final okWrite = await tools.execute('write_file', {
        'path': p.join(extra.path, 'plain.txt'),
        'content': 'ok-extra',
      });
      expect(okWrite.ok, isTrue, reason: okWrite.output);
      expect(
        await File(p.join(extra.path, 'plain.txt')).readAsString(),
        'ok-extra',
      );
    });

    test('附加根内中间段外链：isWriteLink 不因多根注册漏检上溯段', () async {
      WorkspaceFs.setAdditionalRoots(root.path, [extra.path]);
      // 嵌套两段：/extra/mid/seg -> 区外；目标 /extra/mid/seg/x.txt。
      final outside = await Directory.systemTemp.createTemp('e1-leak2-');
      addTearDown(() async {
        try {
          await outside.delete(recursive: true);
        } catch (_) {}
      });
      await Directory(p.join(extra.path, 'mid')).create();
      await Link(p.join(extra.path, 'mid', 'seg')).create(outside.path);
      expect(
        WorkspaceFs.isWriteLink(
          p.join(extra.path, 'mid', 'seg', 'x.txt'),
          root.path,
        ),
        isTrue,
      );
    });
  });
}
