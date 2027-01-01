// 对话气泡「已更改 x」差异数据源：
// 一轮里会为「其它文件」也落节点（ai-edit-step / ai-edit），而节点里的 diff
// 只记「相对上一个节点」的变化。所以对某个文件取差异时，最后那个节点常常
// 对它零差异——lineDiff 退化成只有 ---/+++ 两行文件头，用户看到的就是
// 「外面说改了、点开却没内容」。lineDiffForTurn 需沿 prev 链回溯取回最近
// 一次真实改动。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// 只剩 `--- a/x` `+++ b/x` 两行文件头（注意别用 contains('\n+') 判断：
/// 文件头本身就带 -/+ 前缀）。
bool _headerOnly(String diff) {
  if (diff.isEmpty) return false;
  final lines = diff.split('\n').where((l) => l.isNotEmpty);
  return lines.every((l) => l.startsWith('--- ') || l.startsWith('+++ '));
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('lineDiffForTurn 取回本轮真实改动', () {
    late Directory root;
    late CheckpointStore store;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('ck-turndiff-');
      store = CheckpointStore();
      await store.bindProject(root.path);
    });

    tearDown(() async {
      store.dispose();
      try {
        await root.delete(recursive: true);
      } catch (_) {}
    });

    test('末个节点只记了别的文件时，回溯 step 节点仍能看到增删行', () async {
      final md = File(p.join(root.path, '任务清单.md'));
      final other = File(p.join(root.path, 'other.dart'));

      await md.writeAsString('# 任务清单\n\n旧条目\n');
      await store.checkpoint(message: 'AI 编辑前自动备份', kind: 'auto-backup');

      // 本轮第一步：清空任务清单 → 真实改动落在这一步的节点上。
      await md.writeAsString('# 任务清单\n');
      final step1 = await store.checkpoint(
        message: 'step1',
        kind: 'ai-edit-step',
      );
      expect(step1, isNotNull);

      // 同轮后续步骤只改了另一个文件：节点对该清单文件零差异。
      await other.writeAsString('void main() {}\n');
      final step2 = await store.checkpoint(
        message: 'step2',
        kind: 'ai-edit-step',
      );
      expect(step2, isNotNull);

      final plain = await store.lineDiff(step2!.id, '任务清单.md');
      expect(
        _headerOnly(plain),
        isTrue,
        reason: '末个节点直接取差异只剩文件头，这正是原 bug 的现象',
      );

      final walked = await store.lineDiffForTurn(step2.id, '任务清单.md');
      expect(walked, contains('@@ '));
      expect(walked, contains('-旧条目'));
    });

    test('轮末 ai-edit 节点零差异时同样能回溯到 step 节点', () async {
      final md = File(p.join(root.path, 'a.md'));
      await md.writeAsString('x\n');
      await store.checkpoint(message: 'baseline', kind: 'auto-backup');
      await md.writeAsString('x\ny\n');
      final step = await store.checkpoint(message: 'step', kind: 'ai-edit-step');
      expect(step, isNotNull);
      final other = File(p.join(root.path, 'b.md'));
      await other.writeAsString('b\n');
      final after = await store.checkpoint(message: 'turn', kind: 'ai-edit');
      expect(after, isNotNull);

      expect(_headerOnly(await store.lineDiff(after!.id, 'a.md')), isTrue);
      final walked = await store.lineDiffForTurn(after.id, 'a.md');
      expect(walked, contains('+y'));
    });

    test('回溯到 auto-backup 轮起点即停，不跨进上一轮', () async {
      final md = File(p.join(root.path, 'c.md'));
      await md.writeAsString('old\n');
      await store.checkpoint(message: 'baseline', kind: 'auto-backup');

      // 新一轮起点（显式建边界节点，即使无变化）。
      final boundary = await store.checkpoint(
        message: 'AI 编辑前自动备份',
        kind: 'auto-backup',
        allowEmpty: true,
      );
      expect(boundary, isNotNull);

      final walked = await store.lineDiffForTurn(boundary!.id, 'c.md');
      expect(
        _headerOnly(walked),
        isTrue,
        reason: '本轮没改这个文件：边界节点前一轮的改动不得被当成本轮差异',
      );
    });

    test('未知/越界版本 id 返回空串而不抛', () async {
      expect(await store.lineDiffForTurn('../../etc/passwd', 'x.md'), '');
    });
  });
}
