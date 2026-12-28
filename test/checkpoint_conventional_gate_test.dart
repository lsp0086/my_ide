import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:path/path.dart' as p;
import 'support/safe_delete.dart';

/// 规则2 #3：手动命名入口的 Conventional Commits 门禁——此前非规范命名
/// 一律被 'chore:' 静默兜底，空消息/随手中文照样入库。系统自动 kind
/// （message 由系统生成）豁免，手动 kind 不合规直接拒绝。
void main() {
  late Directory root;
  late CheckpointStore store;

  setUp(() async {
    root = Directory.systemTemp.createTempSync('conv_gate');
    File(p.join(root.path, 'a.txt')).writeAsStringSync('a');
    store = CheckpointStore();
    await store.bindProject(root.path);
  });

  tearDown(() {
    store.dispose();
    safeDeleteDirSync(root);
  });

  test('手动命名非 Conventional：直接拒绝且文案含规范说明', () async {
    expect(
      () => store.checkpoint(message: '随手写的版本', kind: 'manual'),
      throwsStateError,
    );
    try {
      await store.checkpoint(message: '', kind: 'manual');
      fail('空消息必须被拒绝');
    } on StateError catch (e) {
      expect(e.message, contains('Conventional'));
    }
    expect(store.checkpoints, isEmpty, reason: '被拒的命名不得留下节点');
  });

  test('手动命名合规：创建成功（feat/fix/chore 各一例）', () async {
    final a = await store.checkpoint(message: 'feat: 新增示例文件', kind: 'manual');
    expect(a, isNotNull);
    final b = await store.checkpoint(message: 'fix: 修崩溃', kind: 'manual');
    expect(b, isNotNull);
    final c = await store.checkpoint(message: 'chore: 杂项', kind: 'manual');
    expect(c, isNotNull);
    expect(store.checkpoints.length, 3);
  });

  test('系统自动 kind 豁免：user-edit / ai-edit 中文系统消息照常入库', () async {
    // 每个 kind 前制造一次真实变更（无变更跳过是既有 keepEmpty 语义，
    // 与门禁无关）。
    final a = await store.checkpoint(message: '用户编辑 a.txt', kind: 'user-edit');
    expect(a, isNotNull);
    File(p.join(root.path, 'a.txt')).writeAsStringSync('a2');
    final b = await store.checkpoint(
      message: 'AI 改动 a.txt',
      kind: 'ai-edit',
    );
    expect(b, isNotNull);
    File(p.join(root.path, 'a.txt')).writeAsStringSync('a3');
    final c = await store.checkpoint(message: '打开项目时的工作区现状', kind: 'auto');
    expect(c, isNotNull);
    expect(store.checkpoints.length, 3);
  });
}