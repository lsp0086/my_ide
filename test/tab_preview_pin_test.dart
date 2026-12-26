import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/workspace/workspace_controller.dart';
import 'package:path/path.dart' as p;

/// 单击预览位（VS Code / Trae 口径）：单击替换、编辑转正、再次打开转正。
void main() {
  late Directory root;
  late WorkspaceController controller;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('myide_preview_');
    for (final name in ['a.dart', 'b.dart', 'c.dart']) {
      await File(p.join(root.path, name)).writeAsString('// $name');
    }
    controller = WorkspaceController();
    expect(await controller.openFolder(root.path), isNull);
  });

  tearDown(() async {
    await controller.closeWorkspace();
    if (await root.exists()) await root.delete(recursive: true);
  });

  String abs(String name) => p.join(root.path, name);

  bool transientOf(String path) =>
      controller.tabs.firstWhere((t) => t.path == path).isTransient;

  test('文件树单击进预览位，下一个单击替换它', () {
    controller.selectInTree(abs('a.dart'), isDirectory: false);
    expect(transientOf(abs('a.dart')), isTrue);
    controller.selectInTree(abs('b.dart'), isDirectory: false);
    expect(
      controller.tabs.map((t) => t.path),
      [abs('b.dart')],
      reason: '预览位只有一个，上一次没被编辑就顶掉',
    );
    expect(controller.activePath, abs('b.dart'));
  });

  test('普通打开（搜索跳转/符号跳转）不占预览位也不顶掉预览', () {
    controller.selectInTree(abs('a.dart'), isDirectory: false);
    controller.openFile(abs('b.dart'));
    expect(transientOf(abs('b.dart')), isFalse);
    expect(
      controller.tabs.map((t) => t.path),
      containsAll([abs('a.dart'), abs('b.dart')]),
    );
  });

  test('编辑（setDirty true）即转正，之后的单击不再顶掉它', () {
    controller.selectInTree(abs('a.dart'), isDirectory: false);
    controller.setDirty(abs('a.dart'), true);
    expect(transientOf(abs('a.dart')), isFalse, reason: '有编辑就该固定');
    controller.selectInTree(abs('c.dart'), isDirectory: false);
    expect(
      controller.tabs.map((t) => t.path),
      containsAll([abs('a.dart'), abs('c.dart')]),
    );
  });

  test('再次单击同一文件 = 决定留下（转正）', () {
    controller.selectInTree(abs('a.dart'), isDirectory: false);
    controller.selectInTree(abs('a.dart'), isDirectory: false);
    expect(transientOf(abs('a.dart')), isFalse);
    controller.selectInTree(abs('b.dart'), isDirectory: false);
    expect(
      controller.tabs.map((t) => t.path),
      containsAll([abs('a.dart'), abs('b.dart')]),
      reason: '转正后不会被下一次单击替换',
    );
  });

  test('pinTab 只影响预览位，对普通标签无损', () {
    controller.openFile(abs('a.dart'));
    controller.pinTab(abs('a.dart'));
    expect(transientOf(abs('a.dart')), isFalse);
    controller.selectInTree(abs('b.dart'), isDirectory: false);
    controller.pinTab(abs('b.dart'));
    expect(transientOf(abs('b.dart')), isFalse);
  });
}
