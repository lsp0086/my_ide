// F5 Lead/Worker 双模型分工（Goose lead-worker 口径，
// https://block.github.io/goose/docs/tutorials/lead-worker/）：
// 主对话 lead 模型起步；连续 K 轮"普通执行步"（无规划/无卡壳）路由
// worker 模型；worker 连续失败 M 次或触发 Plan/Review/压缩等关键动作
// 时回切 lead。路由决策为纯函数便于单测；未配置 worker 时恒 lead，
// 行为与旧版完全一致。

/// 本轮主链应使用的模型角色。
enum AgentModelRole { lead, worker }

/// 单轮历史摘要：路由决策与状态推进的输入。
class LeadWorkerTurnSummary {
  const LeadWorkerTurnSummary({
    this.ordinary = false,
    this.failed = false,
    this.critical = false,
  });

  /// 普通执行步：完成收尾、无规划/Review/压缩、无卡壳。
  final bool ordinary;

  /// 失败/卡壳轮：请求失败、连续失败熔断、循环检测熔断。
  final bool failed;

  /// 关键动作轮：Plan/Review/压缩等（恒回切 lead 并清计数）。
  final bool critical;
}

/// Lead/Worker 路由状态机（按会话持有）。
class AgentLeadWorkerRouter {
  AgentLeadWorkerRouter({
    this.routeAfterOrdinaryTurns = defaultRouteAfterOrdinaryTurns,
    this.maxWorkerFailures = defaultMaxWorkerFailures,
  });

  /// K：连续普通执行轮数达阈值后路由 worker。
  static const int defaultRouteAfterOrdinaryTurns = 3;

  /// M：worker 连续失败轮数达阈值后回切 lead。
  static const int defaultMaxWorkerFailures = 2;

  int routeAfterOrdinaryTurns;
  int maxWorkerFailures;

  /// 连续普通执行轮数（非普通轮清零）。
  int consecutiveOrdinaryTurns = 0;

  /// worker 连续失败轮数（worker 普通完成轮/关键动作轮清零）。
  int workerConsecutiveFailures = 0;

  /// 上一轮路由结果：失败归属判定用（worker 的失败才计入 M）。
  bool onWorker = false;

  /// 纯路由决策（单测直调）：输入轮次历史计数/失败计数，输出本轮用哪个模型。
  /// 未配置 worker 或关键动作恒 lead；worker 未连续失败达 M 时不轻易回切。
  static AgentModelRole routeForNextTurn({
    required bool workerConfigured,
    required int consecutiveOrdinaryTurns,
    required int workerConsecutiveFailures,
    required bool criticalAction,
    int routeAfterOrdinaryTurns = defaultRouteAfterOrdinaryTurns,
    int maxWorkerFailures = defaultMaxWorkerFailures,
  }) {
    if (!workerConfigured) return AgentModelRole.lead;
    if (criticalAction) return AgentModelRole.lead;
    if (workerConsecutiveFailures >= maxWorkerFailures) {
      return AgentModelRole.lead;
    }
    if (consecutiveOrdinaryTurns >= routeAfterOrdinaryTurns) {
      return AgentModelRole.worker;
    }
    // 已在 worker 上且失败未达 M：再给一次机会，不因单次失败抖动回切。
    if (workerConsecutiveFailures > 0) return AgentModelRole.worker;
    return AgentModelRole.lead;
  }

  /// 轮首路由：输出本轮角色并记录到 [onWorker]（失败归属依据）。
  AgentModelRole route({
    required bool workerConfigured,
    required bool criticalAction,
  }) {
    final role = routeForNextTurn(
      workerConfigured: workerConfigured,
      consecutiveOrdinaryTurns: consecutiveOrdinaryTurns,
      workerConsecutiveFailures: workerConsecutiveFailures,
      criticalAction: criticalAction,
      routeAfterOrdinaryTurns: routeAfterOrdinaryTurns,
      maxWorkerFailures: maxWorkerFailures,
    );
    onWorker = role == AgentModelRole.worker;
    return role;
  }

  /// 轮末推进状态（按本轮摘要）。
  void recordTurn(LeadWorkerTurnSummary summary) {
    if (summary.critical) {
      // 关键动作轮：回切 lead，普通轮与 worker 失败计数一并清零。
      consecutiveOrdinaryTurns = 0;
      workerConsecutiveFailures = 0;
      onWorker = false;
      return;
    }
    if (summary.failed) {
      consecutiveOrdinaryTurns = 0;
      // 只有 worker 轮的失败才计入 M（lead 失败由 fallback 重试承担）。
      if (onWorker) workerConsecutiveFailures++;
      return;
    }
    if (summary.ordinary) {
      workerConsecutiveFailures = 0;
      consecutiveOrdinaryTurns++;
    } else {
      // 非普通非失败（用户中断/预算停等）：普通轮计数清零，其余保持。
      consecutiveOrdinaryTurns = 0;
    }
  }
}
