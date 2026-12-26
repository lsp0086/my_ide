import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ui/ide_shell.dart';

/// 标签批量关闭编排（右键「关闭其他 / 关闭右侧 / 关闭全部」共用
/// `closeTabsSequentially`）：逐个走关闭守卫，任一标签取消或保存失败仍在
/// 列表即停手，剩余标签不再继续关闭（VS Code / Trae 同口径）。
void main() {
  // 内存标签列表模拟 workspace.tabs（路径即身份）。
  late List<String> openTabs;
  late List<String> closeCalls;
  // 这些路径的守卫"取消"或"保存失败"：closeOne 不移除，标签保留在列表。
  late Set<String> stuckPaths;

  Future<void> closeOne(String path) async {
    closeCalls.add(path);
    if (stuckPaths.contains(path)) return; // 守卫取消 / 保存失败：标签未关
    openTabs.remove(path);
  }

  bool stillOpen(String path) => openTabs.contains(path);

  setUp(() {
    openTabs = ['a', 'b', 'c', 'd'];
    closeCalls = <String>[];
    stuckPaths = <String>{};
  });

  test('全部可关：按顺序关闭全部目标', () async {
    await closeTabsSequentially(
      paths: List<String>.of(openTabs),
      closeOne: closeOne,
      isStillOpen: stillOpen,
    );
    expect(closeCalls, ['a', 'b', 'c', 'd']);
    expect(openTabs, isEmpty);
  });

  test('关闭全部：第二个脏标签点取消即停手，后面的 c/d 不再关闭', () async {
    stuckPaths = {'b'}; // b 有未保存改动，用户在保存对话框点「取消」
    await closeTabsSequentially(
      paths: List<String>.of(openTabs),
      closeOne: closeOne,
      isStillOpen: stillOpen,
    );
    expect(closeCalls, ['a', 'b'], reason: '关到 b 被取消即停，不碰 c/d');
    expect(openTabs, ['b', 'c', 'd'], reason: 'a 已关，b/c/d 全部保留');
  });

  test('保存失败未关与取消同口径：停手且剩余标签保留', () async {
    stuckPaths = {'c'}; // c 保存失败，_requestCloseTab 不关标签
    await closeTabsSequentially(
      paths: List<String>.of(openTabs),
      closeOne: closeOne,
      isStillOpen: stillOpen,
    );
    expect(closeCalls, ['a', 'b', 'c']);
    expect(openTabs, ['c', 'd'], reason: 'c 未关掉，d 不再继续');
  });

  test('关闭其他：传入除当前标签外的路径，当前标签不受影响', () async {
    // 右键在 b 上 → 关闭其他 = a/c/d。
    final others = openTabs.where((p) => p != 'b').toList();
    await closeTabsSequentially(
      paths: others,
      closeOne: closeOne,
      isStillOpen: stillOpen,
    );
    expect(closeCalls, ['a', 'c', 'd']);
    expect(openTabs, ['b']);
  });

  test('关闭右侧：只传右侧快照，当前与左侧不碰', () async {
    // index=1（b），右侧 = skip(2) = c/d。
    final right = openTabs.skip(2).toList();
    await closeTabsSequentially(
      paths: right,
      closeOne: closeOne,
      isStillOpen: stillOpen,
    );
    expect(closeCalls, ['c', 'd']);
    expect(openTabs, ['a', 'b']);
  });

  test('空目标不调用 closeOne，标签原样保留', () async {
    await closeTabsSequentially(
      paths: const <String>[],
      closeOne: closeOne,
      isStillOpen: stillOpen,
    );
    expect(closeCalls, isEmpty);
    expect(openTabs, ['a', 'b', 'c', 'd']);
  });
}
