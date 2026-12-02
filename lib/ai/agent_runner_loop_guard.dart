part of 'agent_runner.dart';

/// F4 LLM 循环检测（Gemini CLI disableLoopDetection 口径，
/// https://github.com/google-gemini/gemini-cli/blob/main/docs/reference/configuration.md）：
/// 对每轮产生的工具调用计算指纹（工具名+规范化参数，复用 R1-11 的
/// _toolCallFingerprint），同指纹连续 N 次（默认 5，可配、0=关）触发熔断：
/// 本轮中止并注入空转提示；用户"继续"后轮首重建守卫即重置计数。
class AgentLoopGuard {
  AgentLoopGuard({this.threshold = defaultLoopDetectThreshold});

  /// 默认阈值：同指纹连续 5 次熔断。
  static const int defaultLoopDetectThreshold = 5;

  /// 触发阈值；<=0 关闭（行为与未启用一致）。
  /// 1 = 最严格（首现豁免一次，同指纹第二次出现即熔断）；
  /// >=2 = 同指纹连续第 N 次出现即熔断。
  final int threshold;

  /// 实际熔断线：threshold=1 时取 2（首现豁免，第二次即熔断），其余原样。
  int get _tripAt => threshold == 1 ? 2 : threshold;

  String? _lastFingerprint;
  int _consecutive = 0;

  /// 当前连续同指纹次数。
  int get consecutive => _consecutive;

  /// 是否已触发熔断（threshold<=0 恒 false）。
  bool get tripped => threshold > 0 && _consecutive >= _tripAt;

  /// 本步最大连续次数 [n] 是否达熔断线（主循环执行前拦截判定用）。
  bool wouldTrip(int n) => threshold > 0 && n >= _tripAt;

  // ── H7 卡死检测（OpenHands Stuck Detector 本地化口径）─────────────────
  // 三模式分工（均软信号，不硬停，只置一次性换策略提示 _pendingStuckNotices，
  // 下一轮轮首 _loadTurnInputs 注入即清；run 轮间 putIfAbsent 保证同一批
  // 触发只提示一次）：
  // (a) 同工具+近同参数连续 ≥3 次失败：既有失败熔断（AgentFailureCircuit，
  //     run 轮间按 stopReason '连续失败熔断' 上报）承担；
  // (b) 5 步内同对事件交替（X,Y,X,Y…）：本守卫交替循环判定承担——同对
  //     指纹在窗口内交替重复，连续计数永不达线即漏检；
  // (c) 同工具+参数完全相同连续 ≥4 次零进展：本守卫零进展判定承担——
  //     record 在主循环执行前喂入（turn 域冻结调用点），同指纹连到第 4 次
  //     意味着前 3 次均已执行完毕且未触发失败熔断（同 key 连败 3 次即被
  //     失败熔断提前终止本轮），即"有效成功但零进展"，模型仍在原样复读。

  /// H7（测试可见）：交替循环判定所需的最少交替事件数——X,Y,X,Y 共
  /// 4 步，落在任务清单"5 步内同对事件交替"阈值内。
  static const int stuckAlternationMinEvents = 4;

  /// H7（测试可见）：交替循环检测的滑动窗口上限（步）。
  static const int stuckAlternationWindowSteps = 5;

  /// H7（测试可见）：零进展重复触发阈值——同指纹（工具名+规范化参数）
  /// 连续 ≥4 次即判定零进展卡死（低于既有 threshold 熔断线 5，先软提示
  /// 后硬熔断）。
  static const int stuckNoProgressThreshold = 4;

  final List<String> _recentFingerprints = [];
  bool _stuckTripped = false;
  bool _noProgressTripped = false;
  String? _stuckReason;

  /// H7：卡死闩锁是否已触发（交替循环或零进展任一；run 轮间据此置
  /// 一次性换策略提示。一次检测只提示一次；轮首重建实例即复位，与
  /// 既有连续计数的"轮首重置"同口径）。
  bool get stuckTripped => _stuckTripped || _noProgressTripped;

  /// H7：零进展重复闩锁是否已触发（模式 c 单独可见，测试断言用）。
  bool get stuckNoProgressTripped => _noProgressTripped;

  /// H7：卡死类型描述（'交替循环' / '零进展重复'；连续失败型由失败
  /// 熔断路径上报）。先触发者先占，不互相覆盖。
  String? get stuckReason => _stuckReason;

  /// H7：喂入一次动作指纹并做交替循环判定。返回本步是否新触发交替卡死。
  bool _recordStuckEvent(String fingerprint) {
    _recentFingerprints.add(fingerprint);
    while (_recentFingerprints.length > stuckAlternationWindowSteps) {
      _recentFingerprints.removeAt(0);
    }
    if (_stuckTripped) return false;
    final w = _recentFingerprints;
    if (w.length < stuckAlternationMinEvents) return false;
    // 最近 4 个事件呈 X,Y,X,Y（X≠Y）即判定交替循环；正常工作流
    // （读→改→读→改参数变化/纯重试同指纹）不会命中：参数一变指纹即变，
    // 同指纹连续走既有 threshold / 零进展通道。
    final a = w[w.length - 4];
    final b = w[w.length - 3];
    final c = w[w.length - 2];
    final d = w[w.length - 1];
    if (a != b && a == c && b == d) {
      _stuckTripped = true;
      _stuckReason ??= '交替循环';
      return true;
    }
    return false;
  }

  /// 记录一次调用指纹：同指纹连续 +1，指纹变化即重新起算。返回连续次数。
  /// H7：同时喂入交替循环与零进展检测（不改变既有连续计数语义与返回值）。
  int record(String fingerprint) {
    _recordStuckEvent(fingerprint);
    if (_lastFingerprint == fingerprint) {
      _consecutive++;
    } else {
      _lastFingerprint = fingerprint;
      _consecutive = 1;
    }
    if (!_noProgressTripped && _consecutive >= stuckNoProgressThreshold) {
      _noProgressTripped = true;
      _stuckReason ??= '零进展重复';
    }
    return _consecutive;
  }

  // A12：reset() 已删除（全库生产零调用）——生产路径轮首重建实例
  // （_runAgentTurn 每次 new AgentLoopGuard 挂回 _loopGuardsBySession）
  // 即完成重置，实例级 reset 无消费方，属死代码。
}
