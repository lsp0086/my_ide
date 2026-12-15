import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 读取 lib 源码：主文件与同名 `_` 前缀的 part 文件（库拆分后按整库断言）。
Future<String> readLibSource(String relPath) async {
  final base = File('lib/$relPath');
  var out = await base.readAsString();
  final stem = relPath.split('/').last.replaceAll('.dart', '');
  final parts = base.parent.listSync().whereType<File>().where((f) {
    final name = f.uri.pathSegments.last;
    return name.startsWith('${stem}_') && name.endsWith('.dart');
  }).toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  for (final f in parts) {
    out += await f.readAsString();
  }
  return out;
}

/// A2：子 Agent 工具熔断（30s）/取消路径不得直接放弃在途 fut——随后
/// run() finally 的 disposeTools 与在途 execute 构成 use-after-dispose，
/// fut 迟以错误完成即未处理异步异常。两条放弃路径必须等孤儿收敛
/// （5s 上限）并收敛其错误通道（then 透传）。
/// A3：子 Agent 全局硬顶 8 的内层拒绝条件必须含全局维度——否则全局
/// 8 在途、本会话空桶时仍放行，实际并发 9+。
/// A5：spawn 的 runParallel taskTimeout 与 SubagentRuntime 默认超时
/// 必须对齐写审批等待（300s）——审批等待期 runtime 未入集、onAbandon
/// 找不到可取消实例，60s 后点"允许"会让超时占位与真实摘要并存。
void main() {
  test('A2 熔断与取消路径对在途 fut 做收敛处理（源码口径）', () async {
    // ignore: avoid_slow_async_io
    final src = await readLibSource('ai/subagent_runtime.dart');
    // fut 提升到外层作用域（熔断/取消分支可见）。
    expect(
      src.contains('Future<AgentToolResult>? fut;'),
      isTrue,
      reason: 'fut 声明须在 execute 之前、catch 分支可见处',
    );
    // 两条放弃路径均等 5s 收敛 + then 透传错误通道。
    final convergeCount = 'unawaited(fut!.then<void>((_) {}, onError: (Object _) {}));'
        .allMatches(src)
        .length;
    expect(
      convergeCount,
      greaterThanOrEqualTo(2),
      reason: '熔断与取消两条路径都要收敛 fut 错误通道',
    );
    expect(
      RegExp(r'await fut!\.timeout\(const Duration\(seconds: 5\)\)')
          .allMatches(src)
          .length,
      greaterThanOrEqualTo(2),
      reason: '两条路径都等孤儿 5s 收敛再返回',
    );
  });

  test('A3 全局硬顶进入内层拒绝条件（源码口径）', () async {
    // ignore: avoid_slow_async_io
    final src = await readLibSource('ai/agent_runner_subagents.dart');
    expect(src.contains('const globalHardCap = 8;'), isTrue);
    final innerIdx = src.indexOf('_activeSubagents.length >= globalHardCap');
    expect(innerIdx, greaterThan(0), reason: '内层拒绝条件含全局硬顶');
    // 第6轮-A9：外层综合守卫与内层拒绝条件合并为单个 if——硬顶判断与
    // 本轮名额/本会话在途两档并列于同一拒绝条件。断言改为结构口径：
    // 落在同一 if 条件块内、且先于名额预占（拒绝先于记账），不再依赖
    // 与 newTurnQuotaLeft 的先后顺序（合并后配额成为 if 的操作数）。
    expect(src.contains('final newTurnQuotaLeft = 3 -'), isTrue,
        reason: '合并后 newTurnQuotaLeft 仍作为 if 条件操作数计算');
    final condStart = src.lastIndexOf('if ((', innerIdx);
    final condEnd = src.indexOf(')) {', innerIdx);
    expect(condStart, greaterThan(0));
    expect(condEnd, greaterThan(condStart));
    final cond = src.substring(condStart, condEnd);
    expect(cond.contains('_subagentsThisTurnOf(sessionId) >= 3'), isTrue,
        reason: '合并后的拒绝条件仍含本轮名额档');
    expect(cond.contains('_activeSubagents.length >= globalHardCap'), isTrue,
        reason: '合并后的拒绝条件仍含全局硬顶档');
    final preoccupyIdx = src.indexOf('_subagentsThisTurn[sessionId] =');
    expect(preoccupyIdx, greaterThan(innerIdx),
        reason: '全局硬顶拒绝先于名额预占生效（超限即拒）');
  });

  test('A5 spawn 超时对齐写审批 300s（源码口径）', () async {
    // ignore: avoid_slow_async_io
    final fanout = await readLibSource('ai/agent_runner_readonly_exec.dart');
    expect(
      fanout.contains('taskTimeout: const Duration(seconds: 300)'),
      isTrue,
      reason: 'runParallel taskTimeout 覆盖写审批 300s 等待',
    );
    final runtime = await readLibSource('ai/subagent_runtime.dart');
    expect(
      runtime.contains('this.timeoutSeconds = 300,'),
      isTrue,
      reason: 'SubagentRuntime 默认超时对齐写审批 300s',
    );
  });
}