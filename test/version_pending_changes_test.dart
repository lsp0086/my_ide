// 未记录变更（git status 口径）回归：外部改动/拖入/删除是否能被算出、
// 同一文件重复变化是否只留一条、改回原样是否自动消失、显式记录才落节点。
// 测试不写轮次标签（迭代规则），按能力命名。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Future<void> withStore(
    Future<void> Function(Directory root, CheckpointStore store) body,
  ) async {
    final root = await Directory.systemTemp.createTemp('ck-pending-');
    final store = CheckpointStore();
    try {
      await File(p.join(root.path, 'base.txt')).writeAsString('base\n');
      await store.bindProject(root.path);
      // 基线节点：后续所有差异都相对它算。
      await store.checkpoint(message: '基线', kind: 'baseline');
      store.setPendingEnabled(true);
      // 等首扫落地：确保用例内的 force 刷新没有并存扫描（并行是允许的，
      // 但用例断言要看得到自己的写入结果，先把它消化干净）。
      await store.refreshPendingChanges(force: true);
      await body(root, store);
    } finally {
      store.setPendingEnabled(false);
      store.dispose();
      try {
        await root.delete(recursive: true);
      } catch (_) {}
    }
  }

  test('外部新建文件被算进未记录变更（不靠事件流）', () async {
    await withStore((root, store) async {
      expect(store.pendingCount, 0, reason: '刚记过基线应与工作区一致');
      // 完全绕过工作区控制器直接落盘，模拟命令行/外部编辑器/拖入。
      await File(p.join(root.path, 'outside.txt')).writeAsString('a\n');
      await store.refreshPendingChanges(force: true);
      expect(store.pendingCount, 1);
      expect(store.pendingChanges.single.path, 'outside.txt');
      expect(store.pendingChanges.single.type, 'added');
    });
  });

  test('同一文件连续变化只留一条（净差异去重）', () async {
    await withStore((root, store) async {
      final f = File(p.join(root.path, 'base.txt'));
      for (final text in ['v1\n', 'v2\n', 'v3\n']) {
        await f.writeAsString(text);
        await store.refreshPendingChanges(force: true);
        expect(store.pendingCount, 1, reason: '反复改写不得堆出多条');
        expect(store.pendingChanges.single.type, 'modified');
      }
      // 改回原样即自动消失——不产生任何节点，这正是事件流做不到的。
      await f.writeAsString('base\n');
      await store.refreshPendingChanges(force: true);
      expect(store.pendingCount, 0);
    });
  });

  test('外部删除被算成 deleted', () async {
    await withStore((root, store) async {
      await File(p.join(root.path, 'base.txt')).delete();
      await store.refreshPendingChanges(force: true);
      expect(store.pendingCount, 1);
      expect(store.pendingChanges.single.type, 'deleted');
    });
  });

  test('显式记录才落节点，记录后清单清空', () async {
    await withStore((root, store) async {
      expect(store.checkpoints.length, 1);
      await File(p.join(root.path, 'outside.txt')).writeAsString('a\n');
      await store.refreshPendingChanges(force: true);
      expect(store.pendingCount, 1);
      final info = await store.recordPendingChanges();
      expect(info, isNotNull);
      expect(store.checkpoints.length, 2, reason: '记录后多一个节点');
      expect(store.pendingCount, 0, reason: '记录后基线前移，清单应清空');
      // 无改动时再记录应为 null（不造空节点）。
      expect(await store.recordPendingChanges(), isNull);
      expect(store.checkpoints.length, 2);
    });
  });

  test('未记录变更的行级差异可算出（新增/修改/删除）', () async {
    await withStore((root, store) async {
      final base = File(p.join(root.path, 'base.txt'));
      await base.writeAsString('base\nnext\n');
      await File(p.join(root.path, 'new.txt')).writeAsString('hello\n');
      await store.refreshPendingChanges(force: true);
      final byPath = {for (final c in store.pendingChanges) c.path: c};
      expect(byPath['base.txt']?.type, 'modified');
      expect(byPath['new.txt']?.type, 'added');
      expect(await store.pendingDiffOf(byPath['base.txt']!), contains('+next'));
      expect(await store.pendingDiffOf(byPath['new.txt']!), contains('+hello'));
      // 新建又删掉 = 从没存在过：基线里没有它，净差异归零。
      await File(p.join(root.path, 'new.txt')).delete();
      // 基线里有的文件被删 = deleted，行级差异从基线文本算。
      await base.delete();
      await store.refreshPendingChanges(force: true);
      expect(store.pendingCount, 1, reason: '新建后又删掉的文件不得留在清单里');
      expect(store.pendingChanges.single.path, 'base.txt');
      expect(store.pendingChanges.single.type, 'deleted');
      expect(
        await store.pendingDiffOf(store.pendingChanges.single),
        contains('-base'),
      );
    });
  });

  test('面板不可见时不扫描，只置脏标；重新可见即补扫', () async {
    await withStore((root, store) async {
      store.setPendingEnabled(false);
      await File(p.join(root.path, 'outside.txt')).writeAsString('a\n');
      await store.refreshPendingChanges();
      expect(store.pendingCount, 0, reason: '不可见时不得扫盘');
      store.setPendingEnabled(true);
      // setPendingEnabled(true) 会立刻补一次扫描，等它落地。
      for (var i = 0; i < 40 && store.pendingCount == 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(store.pendingCount, 1);
    });
  });
}
