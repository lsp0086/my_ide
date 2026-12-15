import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/workspace/workspace_controller.dart';
import 'package:path/path.dart' as p;

import 'support/safe_delete.dart';

void main() {
  late Directory rootA;
  late Directory rootB;
  late WorkspaceController controller;
  const editedPath = '/tmp/unmounted/a.dart';

  setUp(() async {
    rootA = await Directory.systemTemp.createTemp('draft-guard-a-');
    rootB = await Directory.systemTemp.createTemp('draft-guard-b-');
    controller = WorkspaceController();
    expect(await controller.openFolder(rootA.path), isNull);
    controller.stashDraft(editedPath, 'new unsaved text');
    controller.setDirty(editedPath, true);
  });

  tearDown(() async {
    final draftsBlock = File(p.join(rootA.path, '.my_ide', 'drafts'));
    if (await draftsBlock.exists()) await draftsBlock.delete();
    await controller.closeWorkspace();
    safeDeleteDir(rootA);
    safeDeleteDir(rootB);
  });

  File draftsBlock() => File(p.join(rootA.path, '.my_ide', 'drafts'));
  File oldLock() => File(p.join(rootA.path, '.my_ide', 'project.lock'));
  File newLock() => File(p.join(rootB.path, '.my_ide', 'project.lock'));

  test('切根时侧车写失败：保留旧根、旧锁与内存稿，新项目锁回收', () async {
    await draftsBlock().writeAsString('not a directory');

    final err = await controller.openFolder(rootB.path);

    expect(err, contains('已取消切换项目'));
    expect(controller.rootPath, rootA.path);
    expect(await oldLock().exists(), isTrue);
    expect(await newLock().exists(), isFalse);
    expect(controller.takeDraft(editedPath), 'new unsaved text');
  });

  test('关闭时侧车写失败：保留工作区现场，故障解除后可正常关闭', () async {
    await draftsBlock().writeAsString('not a directory');

    final err = await controller.closeWorkspace();

    expect(err, contains('已取消关闭项目'));
    expect(controller.rootPath, rootA.path);
    expect(await oldLock().exists(), isTrue);
    expect(controller.takeDraft(editedPath), 'new unsaved text');

    controller.stashDraft(editedPath, 'new unsaved text');
    await draftsBlock().delete();
    expect(await controller.closeWorkspace(), isNull);
    expect(controller.rootPath, isNull);
  });
}
