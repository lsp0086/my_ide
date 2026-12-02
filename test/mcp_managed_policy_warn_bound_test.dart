import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/mcp/mcp_managed_policy.dart';

/// 规则1 #17：warn-once 记录集合此前只增不减，长驻多项目按 root 缓慢
/// 累积。现有界（512）环形逐出——逐出后该类告警可能重复一次（可接受），
/// 但不无界常驻。
void main() {
  final warnings = <String>[];

  setUp(() {
    warnings.clear();
    McpManagedPolicy.resetWarnOnceForTest();
    McpManagedPolicy.warnSinkForTest = warnings.add;
  });

  tearDown(() {
    McpManagedPolicy.warnSinkForTest = null;
    McpManagedPolicy.resetWarnOnceForTest();
  });

  test('600 个不同 root 首次加载各告警一次，但集合不超过 512', () async {
    // 均未托管（路径不存在 → missing warn 一次每 root）。
    for (var i = 0; i < 600; i++) {
      await McpManagedPolicy.loadFor('/tmp/warn_bound_probe/r$i');
    }
    expect(warnings.length, 600, reason: '每个 root 首次都告警');
    expect(
      McpManagedPolicy.warnedKeyCountForTest(),
      lessThanOrEqualTo(512),
      reason: '集合有界：逐出最旧记录，不无界常驻',
    );
  });

  test('被逐出的最旧 root 再次加载会再告警（提示一次重复，可接受）', () async {
    for (var i = 0; i < 600; i++) {
      await McpManagedPolicy.loadFor('/tmp/warn_bound_probe2/r$i');
    }
    warnings.clear();
    await McpManagedPolicy.loadFor('/tmp/warn_bound_probe2/r0');
    expect(warnings.length, 1,
        reason: 'r0 早已逐出，再次加载重新告警（宁可重复一次）');
  });

  test('同一 root 同 kind 仍只告警一次（warn-once 语义不回归）', () async {
    await McpManagedPolicy.loadFor('/tmp/warn_bound_probe3');
    await McpManagedPolicy.loadFor('/tmp/warn_bound_probe3');
    expect(warnings.length, 1);
  });
}