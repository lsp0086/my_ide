// Agent 审批与续跑记账回归：审批提问超时 Timer 在 cancel/beginRun/endRun 路径
// 齐备取消；执行后取消分支同样登记已执行工具输出（续跑 executedOutputs 与主循环
// executedToolOutputs），避免取消后断点续跑重复执行/漏记账。源码结构断言锁定修复点。
// 按功能域从自检回归集归位（断言内日期注释为 lib 历史修复锚点，保持原样不改生产代码）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String src(String path) => File(path).readAsStringSync();

void main() {
  group('审批提问 Timer 取消路径（源码锁定）', () {
    test('requestCancel/beginRun/endRun 均撤 timeoutTimer', () {
      final cancel = src('lib/ai/approval_gate_cancel.dart');
      expect(cancel.contains('_pendingQuestionEntry?.timeoutTimer?.cancel()'),
          isTrue, reason: 'requestCancel 路径须撤 Timer');
      final gate = src('lib/ai/approval_gate.dart');
      expect('_pendingQuestionEntry?.timeoutTimer?.cancel()'
              .allMatches(gate).length,
          greaterThanOrEqualTo(3),
          reason: 'beginRun + endRun 两路径（endRun 原有两处）须都在');
    });
  });

  group('执行后取消的续跑记账（源码锁定）', () {
    test('断点续跑取消分支登记 executedOutputs', () {
      final resume = src('lib/ai/agent_runner_resume.dart');
      expect(resume.contains('executedOutputs[call.id] = result.output;'),
          isTrue,
          reason: '续跑取消分支须登记 executedOutputs');
      expect(resume.contains('A1（2026-12-22 轮）：执行后取消同样登记已执行输出'),
          isTrue);
    });

    test('主循环取消分支登记 executedToolOutputs（正常+取消两路）', () {
      final turn = src('lib/ai/agent_runner_turn.dart');
      expect(
          turn.contains('A1（2026-12-22 轮）：执行后取消同样登记续跑记账'), isTrue);
      expect(
          'executedToolOutputs[pending.id] = toolResult.output;'
                  .allMatches(turn)
                  .length,
          greaterThanOrEqualTo(2),
          reason: '取消分支 + 正常路径均须登记');
    });
  });
}
