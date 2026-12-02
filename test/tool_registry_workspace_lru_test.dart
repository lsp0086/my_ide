// R1-1（规则1#1）多工作区并存回归：_bindWorkspace 此前每次绑定即 dispose
// 其它全部工作区的 AgentTools/浏览器工具，双工作区并行会话交替执行时 A 的
// 一次工具调用会把 B 在途的后台任务/终端杀掉（use-after-dispose）。
// 本文件锁定 LRU 有界缓存口径：
// - 上限内（其它 4 个非当前绑定项）交替绑定返回同一实例，不重建不 dispose；
// - 超过上限才逐出最久未用者（被逐出工作区下次绑定重建实例）；
// - dispose() 全清口径不变（全清后同样重建）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_runner.dart' show AgentMode;
import 'package:my_ide/ai/approval_gate.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/tool_registry.dart';
import 'package:path/path.dart' as p;

AiProviderConfig _provider() => AiProviderConfig(
      id: 'r1-1',
      name: 'r1-1',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

AiModelOption _model() => AiModelOption(id: 'm');

void main() {
  late ApprovalGate gate;
  late ToolRegistry registry;

  setUp(() {
    gate = ApprovalGate();
    registry = ToolRegistry(gate: gate);
  });

  tearDown(() async {
    await registry.dispose();
    gate.dispose();
  });

  /// 造一个带种子文件的工作区根（read_file 成功即绑定完成）。
  Future<Directory> makeRoot(String tag) async {
    final root = await Directory.systemTemp.createTemp('r1-1-$tag-');
    await File(p.join(root.path, 'seed.txt')).writeAsString(tag);
    addTearDown(() async {
      try {
        if (await root.exists()) await root.delete(recursive: true);
      } catch (_) {}
    });
    return root;
  }

  /// 绑定工作区：read_file 走 executeWithGuards（_bindWorkspace 触点+建缺）。
  Future<void> bind(Directory root, {String session = 's-lru'}) async {
    final r = await registry.executeWithGuards(
      toolName: 'read_file',
      args: {'path': p.join(root.path, 'seed.txt')},
      mode: AgentMode.agent,
      provider: _provider(),
      model: _model(),
      rootPath: root.path,
      sessionId: session,
    );
    expect(r?.ok, isTrue, reason: '绑定前read_file应成功：${r?.output}');
  }

  test('两个工作区交替 obtainWorkspaceTools 返回同一实例（未被 dispose 重建）', () async {
    final rootA = await makeRoot('a');
    final rootB = await makeRoot('b');
    await bind(rootA);
    await bind(rootB);
    final firstA = await registry.obtainWorkspaceTools(rootA.path);
    final firstB = await registry.obtainWorkspaceTools(rootB.path);
    expect(firstA, isNotNull);
    expect(firstB, isNotNull);
    // 双工作区并行会话交替执行的形态：A/B/A/B 反复绑定。
    for (var round = 0; round < 3; round++) {
      expect(
        identical(await registry.obtainWorkspaceTools(rootA.path), firstA),
        isTrue,
        reason: '第 $round 轮 A 被 dispose 重建（回归：一次绑定杀其它工作区）',
      );
      expect(
        identical(await registry.obtainWorkspaceTools(rootB.path), firstB),
        isTrue,
        reason: '第 $round 轮 B 被 dispose 重建（回归：一次绑定杀其它工作区）',
      );
    }
  });

  test('超过 LRU 上限后逐出最旧工作区，被逐出者重新绑定即重建', () async {
    // 上限 = 其它 4 个非当前绑定项 + 当前 1 个 = 缓存 5 个工作区。
    final roots = [for (var i = 0; i < 9; i++) await makeRoot('w$i')];
    // 先绑 5 个（缓存占满）：LRU=[0,1,2,3,4]。
    for (var i = 0; i <= 4; i++) {
      await bind(roots[i]);
    }
    // 触点 0/2 后 LRU=[1,3,4,0,2]；取两个窗口内实例做基准。
    final r0 = await registry.obtainWorkspaceTools(roots[0].path);
    final r2 = await registry.obtainWorkspaceTools(roots[2].path);
    expect(r0, isNotNull);
    expect(r2, isNotNull);
    // 继续绑定新工作区：每超 1 个逐出 1 个最久未用项（1、3、4 依次被逐出）。
    await bind(roots[5]);
    await bind(roots[6]);
    await bind(roots[7]);
    // 窗口内的 roots[2] 从未被逐出：仍是同一实例（未被 dispose 重建）。
    expect(
      identical(await registry.obtainWorkspaceTools(roots[2].path), r2),
      isTrue,
      reason: '上限之内的最近使用工作区不得被 dispose 重建',
    );
    // 绑定第 9 个工作区：最旧项 roots[0] 被逐出。
    await bind(roots[8]);
    final r0Rebuilt = await registry.obtainWorkspaceTools(roots[0].path);
    expect(
      identical(r0Rebuilt, r0),
      isFalse,
      reason: '超过上限后最久未用的 roots[0] 应被逐出，重新绑定即重建',
    );
    // 重建后的实例稳定（缓存恢复可用，再次获取不重建）。
    expect(
      identical(await registry.obtainWorkspaceTools(roots[0].path), r0Rebuilt),
      isTrue,
    );
    // 刚绑定的 roots[8] 在缓存内。
    expect(await registry.obtainWorkspaceTools(roots[8].path), isNotNull);
  });

  test('dispose() 全清后再绑定重建实例（全清口径不变）', () async {
    final rootA = await makeRoot('disp');
    await bind(rootA);
    final before = await registry.obtainWorkspaceTools(rootA.path);
    expect(before, isNotNull);
    await registry.dispose();
    final after = await registry.obtainWorkspaceTools(rootA.path);
    expect(after, isNotNull);
    expect(identical(after, before), isFalse, reason: 'dispose 后应重建实例');
    // 重建后再次获取仍是同一实例（缓存恢复可用）。
    expect(identical(await registry.obtainWorkspaceTools(rootA.path), after),
        isTrue);
  });
}