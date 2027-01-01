// 外部改动自动记录回归：不看改动从哪来（拖入/删除/外部编辑器/命令行）都应
// 自动落一个 `auto-external` 节点，不需要用户去面板点「记录」；同一批变化
// 在静默窗口里合并成一次，改了又改回去不留节点。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Future<void> waitFor(bool Function() done, {int timeoutMs = 3000}) async {
    final deadline = DateTime.now().add(Duration(milliseconds: timeoutMs));
    while (!done() && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  Future<void> withStore(
    Future<void> Function(Directory root, CheckpointStore store) body, {
    bool baseline = true,
  }) async {
    final root = await Directory.systemTemp.createTemp('ck-auto-');
    final store = CheckpointStore();
    try {
      await File(p.join(root.path, 'base.txt')).writeAsString('base\n');
      await store.bindProject(root.path);
      if (baseline) {
        await store.checkpoint(message: '基线', kind: 'baseline');
      }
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

  test('外部写盘无需手动记录：静默窗口后自动落一个节点', () async {
    await withStore((root, store) async {
      expect(store.checkpoints.length, 1);
      await File(p.join(root.path, 'outside.txt')).writeAsString('a\n');
      // 不调 refreshPendingChanges，模拟"没人点记录、只有文件监听"的场景。
      store.scheduleAutoRecord(delay: const Duration(milliseconds: 20));
      // 落节点后自动记录还会强制重算一次清单，等到两者都稳定再断言。
      await waitFor(
        () => store.checkpoints.length > 1 && store.pendingCount == 0,
      );
      expect(store.checkpoints.length, 2, reason: '自动落一个节点');
      expect(store.checkpoints.first.kind, 'auto-external');
      expect(store.checkpoints.first.message, contains('outside.txt'));
      expect(store.pendingCount, 0, reason: '落节点后基线前移，清单归零');
    });
  });

  test('同一批连续变化合并成一次，同一文件不堆节点', () async {
    await withStore((root, store) async {
      final target = File(p.join(root.path, 'base.txt'));
      // 三次写盘 + 三个自动记录请求都在静默窗口内：只应落一个节点。
      for (final text in ['v1\n', 'v2\n', 'v3\n']) {
        await target.writeAsString(text);
        store.scheduleAutoRecord(delay: const Duration(milliseconds: 120));
      }
      await waitFor(() => store.checkpoints.length > 1);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(store.checkpoints.length, 2, reason: '一批改动只落一个节点');
      expect(store.checkpoints.first.kind, 'auto-external');
    });
  });

  test('新建后又删掉不留节点（净差异为空）', () async {
    await withStore((root, store) async {
      final temp = File(p.join(root.path, 'temp.txt'));
      await temp.writeAsString('tmp\n');
      await temp.delete();
      store.scheduleAutoRecord(delay: const Duration(milliseconds: 20));
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(store.checkpoints.length, 1, reason: '无净差异不得造空节点');
    });
  });

  test('显式动作的零延迟请求不被随后的静默窗口推后', () async {
    await withStore((root, store) async {
      await File(p.join(root.path, 'dropped.txt')).writeAsString('d\n');
      // 先排一次 2 秒的静默窗口（watch burst），再排零延迟（拖入/删除）。
      store.scheduleAutoRecord();
      store.scheduleAutoRecord(delay: Duration.zero);
      await waitFor(
        () => store.checkpoints.length > 1,
        timeoutMs: 1200,
      );
      expect(store.checkpoints.length, 2, reason: '零延迟请求立即生效');
    });
  });

  test('关闭开关后退回只刷清单，不落节点', () async {
    SharedPreferences.setMockInitialValues({
      CheckpointStore.autoRecordExternalPrefsKey: false,
    });
    await withStore((root, store) async {
      store.setPendingEnabled(true);
      await File(p.join(root.path, 'outside.txt')).writeAsString('a\n');
      store.scheduleAutoRecord(delay: const Duration(milliseconds: 20));
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(store.checkpoints.length, 1, reason: '关掉后不得自动建节点');
      expect(store.pendingCount, 1, reason: '改动仍进未记录变更清单');
    });
  });

  test('库里还没有基线时先立基线，不把全量现状记成外部改动', () async {
    await withStore(baseline: false, (root, store) async {
      await File(p.join(root.path, 'outside.txt')).writeAsString('a\n');
      store.scheduleAutoRecord(delay: const Duration(milliseconds: 20));
      await waitFor(() => store.checkpoints.isNotEmpty);
      expect(store.checkpoints.length, 1);
      expect(store.checkpoints.first.kind, 'baseline');
    });
  });
}
