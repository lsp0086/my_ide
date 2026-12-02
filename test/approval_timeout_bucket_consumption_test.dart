import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_runner.dart'
    show AgentQuestion, PendingApproval;
import 'package:my_ide/ai/approval_gate.dart';

/// A7：审批超时标记消费不得被 || 短路残缺化。
/// 场景：同会话先发生提问超时（提问桶置位），随后敏感读审批超时恒拒
/// （审批桶置位）。首次 takeApprovalTimeout 返回 true（确有审批超时），
/// 但旧实现 `a.remove() || b.remove()` 短路使提问桶不被消费而残留；
/// 同会话下一次"用户真拒绝"到来时 takeApprovalTimeout 误回 true——把
/// 拒绝误报为"审批超时未决，已跳过"。修复后两桶无条件消费，第二次
/// take 正确返回 false。
void main() {
  test('A7 提问桶与审批桶同会话共存时 takeApprovalTimeout 消费后不残留', () async {
    ApprovalGate.approvalTimeoutForTest = const Duration(milliseconds: 30);
    ApprovalGate.approvalTimeoutContinueForTest = true;
    addTearDown(() {
      ApprovalGate.approvalTimeoutForTest = const Duration(minutes: 5);
      ApprovalGate.approvalTimeoutContinueForTest = null;
    });
    final gate = ApprovalGate();
    addTearDown(gate.dispose);

    // 1. 提问超时：askUser 走同一 approvalTimeoutForTest，超时置提问桶。
    final question = gate.askUser(
      AgentQuestion(question: '继续？', options: ['是', '否']),
      sessionId: 's-a7',
    );
    expect(await question, isNull, reason: '提问超时按无回答结算');

    // 2. 审批超时（敏感读恒拒路径置审批桶）。
    final approval = gate.askApproval(
      PendingApproval(
        kind: 'file-read',
        title: '读取敏感路径',
        detail: 'd',
      ),
      sessionId: 's-a7',
    );
    expect(await approval, isFalse, reason: '敏感读超时恒拒（fail-closed）');

    // 3. 首次消费：确有审批超时 → true。
    expect(
      gate.takeApprovalTimeout('s-a7'),
      isTrue,
      reason: '审批桶命中应报超时',
    );

    // 4. 同会话下一次真实拒绝到来时：两桶均已消费 → 不得再误报超时。
    expect(
      gate.takeApprovalTimeout('s-a7'),
      isFalse,
      reason: '首次消费后提问桶不得残留污染后续拒绝定性',
    );
  });

  test('A7 仅提问桶命中时首次消费为 true 且不留残留', () async {
    ApprovalGate.approvalTimeoutForTest = const Duration(milliseconds: 30);
    addTearDown(() {
      ApprovalGate.approvalTimeoutForTest = const Duration(minutes: 5);
    });
    final gate = ApprovalGate();
    addTearDown(gate.dispose);

    final question = gate.askUser(
      AgentQuestion(question: '继续？', options: ['是', '否']),
      sessionId: 's-a7b',
    );
    expect(await question, isNull);
    // 仅提问桶：首次兜底为 true（提问超时语义可区分），随后必须清空。
    expect(gate.takeApprovalTimeout('s-a7b'), isTrue);
    expect(
      gate.takeApprovalTimeout('s-a7b'),
      isFalse,
      reason: '提问桶消费即摘，不得跨事件残留',
    );
  });
}