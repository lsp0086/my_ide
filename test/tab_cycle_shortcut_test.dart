import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/workspace/workspace_controller.dart';
import 'package:path/path.dart' as p;

/// ⌃Tab / ⌃⇧Tab 标签循环（纯 workspace 侧，不起 UI）。
void main() {
  late Directory root;
  late WorkspaceController controller;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('myide_tabcycle_');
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

  group('⇧⌘T 重开已关闭标签', () {
    test('关掉活动标签后可原位重开', () {
      controller.openFile(abs('a.dart'));
      controller.openFile(abs('b.dart'));
      controller.closeTab(abs('b.dart'));
      expect(controller.tabs.length, 1);
      expect(controller.reopenLastClosedTab(), isTrue);
      expect(controller.tabs.map((t) => t.path), contains(abs('b.dart')));
      expect(controller.activePath, abs('b.dart'), reason: '重开即激活');
    });

    test('按后进先出顺序回退，栈空返回 false', () {
      controller.openFile(abs('a.dart'));
      controller.openFile(abs('b.dart'));
      controller.openFile(abs('c.dart'));
      controller.closeTab(abs('c.dart'));
      controller.closeTab(abs('b.dart'));
      expect(controller.reopenLastClosedTab(), isTrue);
      expect(controller.activePath, abs('b.dart'));
      expect(controller.reopenLastClosedTab(), isTrue);
      expect(controller.activePath, abs('c.dart'));
      expect(controller.reopenLastClosedTab(), isFalse, reason: '已全部恢复');
    });

    test('关闭栈只记最近 20 个，且重复关闭去重', () {
      for (var i = 0; i < 25; i++) {
        final path = p.join(root.path, 'f$i.dart');
        File(path).writeAsStringSync('// $i');
        controller.openFile(path);
        controller.closeTab(path);
      }
      var recovered = 0;
      while (controller.reopenLastClosedTab()) {
        recovered++;
      }
      expect(recovered, 20);
    });
  });

  test('单个标签不动', () {
    controller.openFile(abs('a.dart'));
    controller.activateNextTab(1);
    expect(controller.activePath, abs('a.dart'));
  });

  test('下一个循环前进并在末尾回卷', () {
    for (final n in ['a.dart', 'b.dart', 'c.dart']) {
      controller.openFile(abs(n));
    }
    controller.activateTab(abs('a.dart'));
    controller.activateNextTab(1);
    expect(controller.activePath, abs('b.dart'));
    controller.activateNextTab(1);
    expect(controller.activePath, abs('c.dart'));
    controller.activateNextTab(1);
    expect(controller.activePath, abs('a.dart'), reason: '末尾回卷到第一个');
  });

  test('上一个在首位回卷到末尾', () {
    for (final n in ['a.dart', 'b.dart', 'c.dart']) {
      controller.openFile(abs(n));
    }
    controller.activateTab(abs('a.dart'));
    controller.activateNextTab(-1);
    expect(controller.activePath, abs('c.dart'));
  });

  test('delta 0 / 未激活任何标签时稳退', () {
    controller.openFile(abs('a.dart'));
    controller.openFile(abs('b.dart'));
    controller.activateNextTab(0);
    expect(controller.activePath, abs('b.dart'));
  });
}
