import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/ai/subagent_fanout.dart';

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

/// A5-OVERALL：spawn 扇出只传 taskTimeout=300s 未传 overallTimeout 时，
/// runParallel 默认整批兜底被 120s 上限截断（R-OVERALL-CAP）——批内写
/// 审批挂起 >120s 即整批放弃，与单任务 300s 口径分叉。修复：扇出显式
/// 传 overallTimeout=310s（覆盖 taskTimeout+余量，显式传参不受默认
/// 上限约束）。
void main() {
  test('A5-OVERALL spawn 扇出显式传 overallTimeout 覆盖审批窗口（源码口径）',
      () async {
    // ignore: avoid_slow_async_io
    final fanout = await readLibSource('ai/agent_runner_readonly_exec.dart');
    final taskIdx = fanout.indexOf(
      'taskTimeout: const Duration(seconds: 300)',
    );
    expect(
      taskIdx,
      greaterThan(0),
      reason: 'spawn 扇出 taskTimeout 覆盖写审批 300s 等待',
    );
    expect(
      fanout.contains('overallTimeout: const Duration(seconds: 310)'),
      isTrue,
      reason: 'spawn 扇出必须显式传 overallTimeout=310s，'
          '否则 runParallel 默认整批 120s 截断批审批窗口',
    );
    // 显式 overallTimeout 须与 taskTimeout 同点传入（同一 runParallel 调用）。
    final overallIdx = fanout.indexOf(
      'overallTimeout: const Duration(seconds: 310)',
    );
    expect(
      overallIdx,
      greaterThan(taskIdx),
      reason: 'overallTimeout 与 taskTimeout 同在 spawn runParallel 调用内',
    );
    final callHead = fanout.lastIndexOf(
      'final review = await runParallel(',
      overallIdx,
    );
    expect(
      callHead,
      greaterThan(0),
      reason: 'overallTimeout 位于 spawn 扇出的 runParallel 调用块内',
    );
  });

  test('A5-OVERALL 行为：显式 overallTimeout 覆盖批内长挂起，整批不放弃',
      () async {
    // 复现缩放：生产配对 taskTimeout=300s / overallTimeout=310s，
    // 此处按 1000× 缩放为 300ms/310ms；子 Agent 模拟写审批挂起
    // 280ms 后成功（< 单任务超时），整批须拿回真实结果而非超时占位。
    final review = await runParallel(
      [FanoutTask(id: 'appr-1', task: '等审批的写任务')],
      (t) async {
        await Future<void>.delayed(const Duration(milliseconds: 280));
        return AgentToolResult(ok: true, output: '审批通过，落盘完成');
      },
      taskTimeout: const Duration(milliseconds: 300),
      overallTimeout: const Duration(milliseconds: 310),
    );
    expect(review.results.length, 1);
    final r = review.results.single;
    expect(r.ok, isTrue, reason: r.output);
    expect(r.timedOut, isFalse);
    expect(r.output, '审批通过，落盘完成');
  });

  test('A5-OVERALL 行为：显式 overallTimeout 按原值生效，不被默认上限替换',
      () async {
    // 显式传参优先于 runParallel 内部默认兜底（含 120s 上限）——
    // 这是"显式 310s 能真正覆盖 300s 审批窗口"的行为前提：
    // 若显式值被静默替换，310s 会退回 120s 重新截断。
    final review = await runParallel(
      [FanoutTask(id: 'honor-1', task: '慢任务')],
      (t) async {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        return AgentToolResult(ok: true, output: 'done');
      },
      taskTimeout: const Duration(seconds: 5),
      // 显式 50ms < 默认兜底（5s+10s）：须按 50ms 截断，证明显式值原样生效。
      overallTimeout: const Duration(milliseconds: 50),
    );
    expect(review.results.length, 1);
    expect(review.results.single.timedOut, isTrue);
    expect(review.results.single.output, contains('整批超时'));
    // 反向：显式 overallTimeout 长于挂起时长时同口径不截断。
    final kept = await runParallel(
      [FanoutTask(id: 'honor-2', task: '慢任务')],
      (t) async {
        await Future<void>.delayed(const Duration(milliseconds: 120));
        return AgentToolResult(ok: true, output: 'done');
      },
      taskTimeout: const Duration(seconds: 5),
      overallTimeout: const Duration(milliseconds: 300),
    );
    expect(kept.results.single.ok, isTrue);
    expect(kept.results.single.timedOut, isFalse);
  });
}