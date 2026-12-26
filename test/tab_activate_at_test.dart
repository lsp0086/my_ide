import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/workspace/workspace_controller.dart';
import 'package:path/path.dart' as p;

/// ⌘1…⌘9 按序号激活标签（VS Code / Trae 口径）。
void main() {
  late Directory root;
  late WorkspaceController controller;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('myide_tabat_');
    for (final name in ['a.dart', 'b.dart', 'c.dart', 'd.dart']) {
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

  void openAll() {
    for (final name in ['a.dart', 'b.dart', 'c.dart', 'd.dart']) {
      controller.openFile(abs(name));
    }
  }

  test('⌘N 激活第 N 个标签', () {
    openAll();
    controller.activateTab(abs('a.dart'));
    expect(controller.activePath, abs('a.dart'));
    controller.activateTabAt(3);
    expect(controller.activePath, abs('c.dart'), reason: '第 3 个标签是 c.dart');
    controller.activateTabAt(1);
    expect(controller.activePath, abs('a.dart'));
  });

  test('⌘9 激活最后一个标签（标签数不足 9 个时）', () {
    openAll();
    controller.activateTab(abs('a.dart'));
    controller.activateTabAt(9);
    expect(controller.activePath, abs('d.dart'));
  });

  test('序号越界（标签数不足）不动', () {
    openAll();
    controller.activateTab(abs('b.dart'));
    controller.activateTabAt(7);
    expect(
      controller.activePath,
      abs('b.dart'),
      reason: '只有 4 个标签，⌘7 不该误跳',
    );
  });

  test('无标签 / 传入 0 或负数时不动', () {
    expect(controller.tabs, isEmpty);
    controller.activateTabAt(1);
    expect(controller.activePath, isNull);

    openAll();
    controller.activateTab(abs('c.dart'));
    controller.activateTabAt(0);
    controller.activateTabAt(-2);
    expect(controller.activePath, abs('c.dart'));
  });

  test('激活当前标签是无操作（不触发多余持久化）', () {
    openAll();
    controller.activateTab(abs('b.dart'));
    controller.activateTabAt(2);
    expect(controller.activePath, abs('b.dart'));
  });
}
