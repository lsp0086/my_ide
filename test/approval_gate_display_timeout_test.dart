import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_runner.dart' show PendingApproval;
import 'package:my_ide/ai/approval_gate.dart';

/// 规则1 #10：审批超时从**上屏**时刻起算而非入队时刻。旧实现给
/// completer.future 直接挂 5 分钟 timeout——队列后排/分组卡里的审批
/// 还没展示就被 complete(false)，分组卡片与实际决议错位。
/// 现由 _armApprovalTimeout 在成为展示项时武装 Timer，离开展示集即撤。
void main() {
  test('排队中的审批不因未上屏被提前拒绝（计时起点=上屏）', () async {
    ApprovalGate.approvalTimeoutForTest = const Duration(milliseconds: 400);
    addTearDown(() {
      ApprovalGate.approvalTimeoutForTest = const Duration(minutes: 5);
    });
    final gate = ApprovalGate();
    addTearDown(gate.dispose);

    // 两条命令类审批（非只读白名单 → 超时恒拒，不受 continue 开关影响）。
    final a = gate.askApproval(
      PendingApproval(kind: 'command', title: 'A', detail: 'd'),
      sessionId: 's-a',
    );
    final b = gate.askApproval(
      PendingApproval(kind: 'command', title: 'B', detail: 'd'),
      sessionId: 's-b',
    );

    // A 是队首展示项：计时从此刻起算。
    expect(gate.pendingApproval?.title, 'A');
    expect(await a, isFalse, reason: 'A 上屏满一个超时周期后按拒绝结算');

    // A 结算后 B 才成为展示项——它的倒计时此刻才武装。
    expect(gate.pendingApproval?.title, 'B',
        reason: '队列串行：B 在 A 结算后才上屏');
    final probe = Future<bool?>.delayed(
      const Duration(milliseconds: 150),
      () => null,
    );
    final raced = await Future.any<bool?>([b, probe]);
    expect(raced, isNull,
        reason: 'B 未上屏满一个超时周期，不得被提前拒绝（旧实现此刻已 false）');
    expect(await b, isFalse);
    expect(gate.pendingApproval, isNull);
  });

  test('同会话只读分组卡成员与队首同屏展示、同刻起算', () async {
    ApprovalGate.approvalTimeoutForTest = const Duration(milliseconds: 400);
    ApprovalGate.approvalTimeoutContinueForTest = true;
    addTearDown(() {
      ApprovalGate.approvalTimeoutForTest = const Duration(minutes: 5);
      ApprovalGate.approvalTimeoutContinueForTest = null;
    });
    final gate = ApprovalGate();
    addTearDown(gate.dispose);

    // 只读白名单 kind + 超时继续开关 → 超时放行；两条同会话只读审批
    // 组成 G5 分组卡（与队首同屏展示），超时同刻放行。
    final a = gate.askApproval(
      PendingApproval(kind: 'file-read', title: '读取A', detail: 'd'),
      sessionId: 's-group',
    );
    final b = gate.askApproval(
      PendingApproval(kind: 'file-read', title: '读取B', detail: 'd'),
      sessionId: 's-group',
    );
    expect(gate.pendingApprovalGroupSize, 2,
        reason: '同会话连续只读段组成分组卡');
    expect(await a, isTrue, reason: '只读白名单 + continue：超时放行');
    expect(await b, isTrue);
  });
}