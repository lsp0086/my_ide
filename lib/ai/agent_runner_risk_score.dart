part of 'agent_runner.dart';

/// B3 LLM 风险评分动态确认（OpenHands security analyzer 口径，
/// https://docs.openhands.dev/sdk/arch/security）：审批门在 auto 直放前
/// 回调本评分器——轻量 LLM 风险分析（复用会话绑定快照的供应商客户端），
/// 低风险放行 / 高风险强制人工；无 Key（绑定快照缺失）/ 超时 / 失败 /
/// 输出不可解析一律返回 null → 审批门 fail-closed 转人工（fail-closed，
/// 宁弹勿放）。评分输入为审批卡同源的脱敏摘要（detail），不复述原始
/// 参数；输出只含档位与简要原因，审计由审批门统一落 security.llm-risk。
extension AgentRunnerRiskScore on AgentRunner {
  /// 评分调用：流式收集后解析 JSON。消费回调逐事件检查会话取消，
  /// 完成即收口（与 F2 _classifyToolOutputViaLlm 同模式：手动订阅防
  /// 孤儿流，超时/取消即 cancel 订阅断开底层连接）。
  Future<LlmRiskScore?> _scoreApprovalRisk(
    PendingApproval approval,
    String sessionId,
  ) async {
    final binding = _turnBindingBySession[sessionId];
    // 无绑定快照 = 无可用 Key/模型（本会话未发起过请求）：评分不可用，
    // 返回 null 由审批门 fail-closed 转人工。
    if (binding == null) return null;
    return _scoreApprovalRiskWithBinding(
      approval,
      sessionId,
      binding.provider,
      binding.model,
    );
  }

  /// A26 测试钩子：绕过 turnBinding 快照直驱评分链路（挂起流注入
  /// 内部超时与订阅取消行为）。生产入口仍走 _scoreApprovalRisk。
  @visibleForTesting
  Future<LlmRiskScore?> scoreApprovalRiskForTest(
    PendingApproval approval,
    String sessionId, {
    required AiProviderConfig provider,
    required AiModelOption model,
  }) =>
      _scoreApprovalRiskWithBinding(approval, sessionId, provider, model);

  Future<LlmRiskScore?> _scoreApprovalRiskWithBinding(
    PendingApproval approval,
    String sessionId,
    AiProviderConfig provider,
    AiModelOption model,
  ) async {
    final buf = StringBuffer();
    final events = _client.streamChat(
      provider: provider,
      model: model,
      messages: [
        {
          'role': 'user',
          'content': LlmRiskScoring.prompt(
            kind: approval.kind,
            title: approval.title,
            detail: approval.detail,
          ),
        },
      ],
      // 评分不挂工具
      tools: null,
      toolChoiceAuto: false,
      sessionId: sessionId,
    );
    final finished = Completer<void>();
    late final StreamSubscription<AgentStreamEvent> sub;
    sub = events.listen(
      (event) {
        if (finished.isCompleted) return;
        if (_gate.isSessionCancelled(sessionId)) {
          finished.complete();
          return;
        }
        if (event.content != null) buf.write(event.content);
        if (event.done) finished.complete();
      },
      onError: (Object e, StackTrace st) {
        if (finished.isCompleted) return;
        finished.completeError(e, st);
      },
      onDone: () {
        if (!finished.isCompleted) finished.complete();
      },
      cancelOnError: true,
    );
    try {
      // A26 内部超时：外层审批门的 scorer(...).timeout 只放弃等待、不取消
      // 底层流（Future.timeout 不传播取消），慢评分会后台跑满 5 分钟
      // deadline 持续烧 token。与 F2 _classifyToolOutputViaLlm 同款——
      // 内部到期即放弃，finally 取消订阅断开底层连接；超时按失败处理
      // 返回 null（审批门 fail-closed 转人工，语义不变）。
      await finished.future.timeout(riskScoreTimeoutForTest);
    } catch (_) {
      return null;
    } finally {
      await sub.cancel();
    }
    if (_gate.isSessionCancelled(sessionId)) return null;
    return LlmRiskScoring.parse(buf.toString());
  }
}
