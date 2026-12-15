part of 'agent_runner.dart';

/// 流式内容/当前工具/待审批查询
extension AgentRunnerStreaming on AgentRunner {
  // 第6轮-A10：删除恒假分支——`_cancelRequested ||` 前置后 sessionId
  // 为空的分支恒取左值（不可达），空会话取消态即全局取消态本身。
  bool isRunSessionCancelled(String sessionId) =>
      _cancelRequested ||
      (sessionId.isNotEmpty && _cancelledRunSessions.contains(sessionId));
  String streamContentOf(String sessionId) =>
      _streamContentBySession[sessionId]?.toString() ?? '';
  String streamReasoningOf(String sessionId) =>
      _streamReasoningBySession[sessionId]?.toString() ?? '';
  String? currentToolOf(String sessionId) => _currentToolBySession[sessionId];
  // A11：兼容转发壳已删——审批状态唯一真相源是 ApprovalGate，
  // UI 与测试一律走 runner.approvals.pendingApproval/pendingQuestion。
}
