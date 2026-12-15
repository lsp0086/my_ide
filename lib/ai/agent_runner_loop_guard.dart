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
  //
  // E1 补充：语义判重（normalizeSignature 忽略 uuid/时间戳/长数字串等
  // 易变字段）——同型调用仅易变标识不同同样计入重复（同观测 ≥4 次），
  // 以及同动作反复报错（≥3 次且任一次失败）。命中后不终止 agent，经
  // 既有 _pendingStuckNotices 通道上报"检测到重复动作循环"提示。

  /// H7（测试可见）：交替循环判定所需的最少交替事件数——X,Y,X,Y 共
  /// 4 步，落在任务清单"5 步内同对事件交替"阈值内。
  static const int stuckAlternationMinEvents = 4;

  /// H7（测试可见）：交替循环检测的滑动窗口上限（步）。
  static const int stuckAlternationWindowSteps = 5;

  /// H7（测试可见）：零进展重复触发阈值——同指纹（工具名+规范化参数）
  /// 连续 ≥4 次即判定零进展卡死（低于既有 threshold 熔断线 5，先软提示
  /// 后硬熔断）。
  static const int stuckNoProgressThreshold = 4;

  // ── E1 重复动作语义检测（OpenHands Stuck Detector 本地化口径）─────────
  // 在既有"同指纹完全相同"判重之外补语义判重：指纹先过
  // [normalizeSignature] 归一（uuid/时间戳/长数字串/长十六进制 id 换占位
  // 符），仅易变标识不同的同型调用同样计入重复。两类高频模式（均软信号，
  // 不硬停，只置一次性提示，经既有 run 轮间 stuckTripped →
  // _pendingStuckNotices 通道上报"检测到重复动作循环"）：
  //   (a) 同动作同观测连续 ≥[stuckSemanticRepeatThreshold] 次——模型换着
  //       易变 id 原样复读同一调用（观测不变、工作区零进展）；
  //   (b) 同动作连续 ≥[stuckRepeatErrorThreshold] 次且任一次失败——模型
  //       对同一失败操作死磕重试（AgentFailureCircuit 覆盖同 key 连败，
  //       此处补"归一化后同型反复报错"的语义判重）。
  // 归一只剔除易变标识：短数字参数（行号/偏移/小索引）保留，避免把
  // 不同目标误判为同型（正常多样化流程不误报）。

  /// E1（测试可见）：同动作同观测语义重复阈值——归一化签名连续 ≥4 次。
  static const int stuckSemanticRepeatThreshold = 4;

  /// E1（测试可见）：同动作报错重复阈值——归一化签名连续 ≥3 次且其中
  /// 任一次记录为失败。
  static const int stuckRepeatErrorThreshold = 3;

  /// E1：uuid 形态易变标识（8-4-4-4-12 十六进制）。
  static final RegExp _volatileUuidRe = RegExp(
    r'[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}',
  );

  /// E1：ISO 8601 时间戳（日期 + 时分秒，可选小数与 Z/±hh:mm 时区）。
  static final RegExp _volatileTimestampRe = RegExp(
    r'\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(:\d{2})?(\.\d+)?(Z|[+-]\d{2}:?\d{2})?',
  );

  /// E1：长十六进制 id（≥16，前后非十六进制字符，防误伤普通单词）。
  static final RegExp _volatileHexIdRe = RegExp(
    r'(?<![0-9a-fA-F])[0-9a-fA-F]{16,}(?![0-9a-fA-F])',
  );

  /// E1：长数字串（≥9 位，epoch 秒/毫秒/纳秒与长 id 量级；短数字如行号
  /// 与偏移不归一，保留目标签差异）。
  static final RegExp _volatileNumberRe = RegExp(r'\d{9,}');

  /// E1（测试可见）：语义归一化——工具名（首段，空格分隔）保持原样，
  /// 其余部分的 uuid/时间戳/长数字串/长十六进制 id 一律替换为占位符，
  /// 仅易变标识不同的同型调用归一后相等。
  static String normalizeSignature(String fingerprint) {
    final sp = fingerprint.indexOf(' ');
    final head = sp < 0 ? fingerprint : fingerprint.substring(0, sp);
    final body = sp < 0 ? '' : fingerprint.substring(sp);
    final norm = body
        .replaceAll(_volatileUuidRe, '<id>')
        .replaceAll(_volatileTimestampRe, '<ts>')
        .replaceAll(_volatileHexIdRe, '<id>')
        .replaceAll(_volatileNumberRe, '<num>');
    return '$head$norm';
  }

  final List<String> _recentFingerprints = [];
  bool _stuckTripped = false;
  bool _noProgressTripped = false;
  String? _stuckReason;
  // E1：归一化签名连续计数（语义判重）与其中是否出现过失败。
  String? _lastNormSig;
  int _normConsecutive = 0;
  bool _normFailedAny = false;
  bool _semanticRepeatTripped = false;
  bool _repeatErrorTripped = false;

  /// H7：卡死闩锁是否已触发（交替循环、零进展或 E1 语义重复任一；run 轮间
  /// 据此置一次性换策略提示。一次检测只提示一次；轮首重建实例即复位，与
  /// 既有连续计数的"轮首重置"同口径）。
  bool get stuckTripped =>
      _stuckTripped ||
      _noProgressTripped ||
      _semanticRepeatTripped ||
      _repeatErrorTripped;

  /// H7：零进展重复闩锁是否已触发（模式 c 单独可见，测试断言用）。
  bool get stuckNoProgressTripped => _noProgressTripped;

  /// E1（测试可见）：同动作同观测语义重复闩锁（归一化签名连续 ≥4 次）。
  bool get semanticRepeatTripped => _semanticRepeatTripped;

  /// E1（测试可见）：同动作报错重复闩锁（归一化签名连续 ≥3 次且任一次
  /// 失败）。生产路径经执行后 [noteFailure] 补标失败（record 在执行前
  /// 喂入，无法预知结果）；测试亦可直接 record(failed: true)。
  bool get repeatErrorTripped => _repeatErrorTripped;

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
  /// E1：[failed] 由调用方按本次调用结果透传（true=该动作已失败）：
  /// 归一化签名连续重复且任一次失败达 [stuckRepeatErrorThreshold] 即判
  /// "同动作反复报错"；不透传时（既有生产调用点）按同观测模式判重。
  /// 语义判重在既有零进展判定之后置位：同指纹完全相同时先占
  /// '零进展重复' 文案，仅归一化后同型（易变标识不同）才占
  /// '重复动作循环'，两类提示互不覆盖。
  int record(String fingerprint, {bool failed = false}) {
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
    _recordSemanticRepeat(fingerprint, failed: failed);
    return _consecutive;
  }

  /// E1：语义判重——归一化签名连续重复计数 + 失败标记累计。
  void _recordSemanticRepeat(String fingerprint, {required bool failed}) {
    // threshold<=0（关闭）不做语义判重，与 F4 "0=关闭"口径一致。
    if (threshold <= 0) return;
    final norm = normalizeSignature(fingerprint);
    if (_lastNormSig == norm) {
      _normConsecutive++;
      if (failed) _normFailedAny = true;
    } else {
      _lastNormSig = norm;
      _normConsecutive = 1;
      _normFailedAny = failed;
    }
    if (!_repeatErrorTripped &&
        _normFailedAny &&
        _normConsecutive >= stuckRepeatErrorThreshold) {
      _repeatErrorTripped = true;
      _stuckReason ??= '重复动作报错';
    }
    if (!_semanticRepeatTripped &&
        _normConsecutive >= stuckSemanticRepeatThreshold) {
      _semanticRepeatTripped = true;
      _stuckReason ??= '重复动作循环';
    }
  }

  /// E1：事后失败标记——record 在工具执行前喂入、无法预知结果，调用方在
  /// 执行失败后凭同一指纹补标"该动作已失败"（供"同动作反复报错"模式）。
  /// 只标记、不递增连续计数（避免与执行前 record 双计）；仅对当前归一化
  /// 签名有效（中途换了动作不补标上一个）。
  void noteFailure(String fingerprint) {
    if (threshold <= 0) return;
    final norm = normalizeSignature(fingerprint);
    if (_lastNormSig != norm || _normFailedAny) return;
    _normFailedAny = true;
    if (!_repeatErrorTripped &&
        _normConsecutive >= stuckRepeatErrorThreshold) {
      _repeatErrorTripped = true;
      _stuckReason ??= '重复动作报错';
    }
  }

  // A12：reset() 已删除（全库生产零调用）——生产路径轮首重建实例
  // （_runAgentTurn 每次 new AgentLoopGuard 挂回 _loopGuardsBySession）
  // 即完成重置，实例级 reset 无消费方，属死代码。
}
