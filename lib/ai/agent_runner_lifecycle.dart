part of 'agent_runner.dart';
// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
// 拆分说明：AgentRunner 原为单一 ChangeNotifier 子类，类内调用 notifyListeners()
// 合法；按功能拆为同库 part（扩展成员与类成员同库），调用点行为不变，
// 此处忽略"扩展内不得调用 protected 成员"的静态告警。


/// 运行态/取消/会话清理/停机
extension AgentRunnerLifecycle on AgentRunner {
  bool get running => _running;
  Set<String> get runningSessions => Set.unmodifiable(_runningSessions);
  bool isSessionRunning(String sessionId) =>
      _runningSessions.contains(sessionId);
  /// 本轮是否为失败重试原位重跑（流式空态占位文案区分「重试中」）。
  bool isRetryingSession(String sessionId) =>
      _retryingSessions.contains(sessionId);
  /// 正在运行的会话 id：UI 层用它锁切换/删除/新建，流式块只在该会话显示。
  /// UI 可丢（重建不影响），但对话逻辑以此为准，不随 active 切换而错位。
  /// R6-1：只读派生——此前独立字段多处手写，并行/异常路径易与
  /// _runningSessions 分叉。现派生首个在途会话，无写者。
  String? get runningSessionId =>
      _runningSessions.isEmpty ? null : _runningSessions.first;
  /// 请求取消。[keepQueue] 为 true 时保留排队追问（打断并追问场景），
  /// 由用户下一条消息触发的 run 在轮末继续消费。
  void requestCancel({bool keepQueue = false, String sessionId = ''}) {
    if (!keepQueue) {
      // 按会话分桶清理：空 sessionId（全局取消/关窗）才清默认桶+全部会话桶。
      // 此前无条件清空全部队列，并行会话 B 的排队追问被 A 的取消连带丢弃。
      if (sessionId.isEmpty) {
        pendingQueue.clear();
        _pendingQueuesBySession.clear();
        // T-ROUND-CFG：排队条目的轮配置快照同清，防残留错配后续队列。
        _queuedTurnConfigsBySession.clear();
        // R1-A5：全局取消同样清排队图片暂存。
        _pendingImagesBySession.clear();
        _pendingImageRefsBySession.clear();
      } else {
        _pendingQueuesBySession.remove(sessionId);
        _queuedTurnConfigsBySession.remove(sessionId);
        // R1-A5：按会话清排队图片暂存。
        _pendingImagesBySession.remove(sessionId);
        _pendingImageRefsBySession.remove(sessionId);
      }
    }
    // D1：子 Agent 排队不随 keepQueue 保留——取消即清空（全局/按会话）。
    if (sessionId.isEmpty) {
      _subagentQueueBySession.clear();
      _subagentQueuedRequests.clear();
    } else {
      _clearSubagentQueue(sessionId);
    }
    _gate.requestCancel(sessionId: sessionId);
    if (sessionId.isEmpty) {
      _cancelRequested = true;
      // A1-R2：全局取消把在途会话逐个登记进按会话取消表——此前全局
      // 分支只置 _cancelRequested/_client.abort，随后新会话 run() 入口
      // 三连清（resetGlobalAbort/_cancelRequested=false/releaseGlobalCancel）
      // 把在途轮的取消态整体抹掉：在途会话恢复发新模型请求（取消失效
      // 继续烧 token）。快照 _runningSessions 逐个并入 _cancelledRunSessions
      // 并按会话同步 Gate 取消标记，新会话入口只摘自己的标记，在途会话
      // 取消语义不再被并行新 run 复位。
      for (final s in List<String>.from(_runningSessions)) {
        _cancelledRunSessions.add(s);
        _gate.requestCancel(sessionId: s);
      }
      // Round4：全局取消同样中断主流——此前仅 per-session 调 _client.abort，
      // 全局关窗/取消时在途流式靠 isRunSessionCancelled 跳 break，
      // 服务端流挂到自然结束烧 token。现全局同样标记，中断全会话在途流。
      try {
        _client.abort();
      } catch (e) {
        // A10：中断底层失败必须留痕——此前无声吞掉，全局取消后流仍挂到
        // 自然结束烧 token 且无从排查。
        _warnLifecycle('全局取消中断在途流失败', e);
      }
      for (final runtime in List<SubagentRuntime>.from(_activeSubagents)) {
        try {
          runtime.requestCancel();
        } catch (e) {
          _warnLifecycle('子 Agent 广播取消失败', e);
        }
      }
      // A1-5：挂 catchError——cancelCommands 内部遍历进程表 terminate，
      // 任一进程组已退出时抛错即成未处理异步异常（Zone 报错/测试崩）。
      unawaited(_registry.cancelCommands().catchError((_) {}));
    } else {
      _cancelledRunSessions.add(sessionId);
      try {
        _client.abort(sessionId: sessionId);
      } catch (e) {
        // A10：同全局分支口径——会话级中断失败同样留痕。
        _warnLifecycle('会话级取消中断在途流失败（$sessionId）', e);
      }
      for (final runtime in List<SubagentRuntime>.from(_activeSubagents)) {
        if (runtime.ownerSessionId != sessionId) continue;
        try {
          runtime.requestCancel();
        } catch (e) {
          _warnLifecycle('子 Agent 广播取消失败（$sessionId）', e);
        }
      }
      awaitedSessionCancel(sessionId);
    }
    notifyListeners();
  }
  void awaitedSessionCancel(String sessionId) {
    // A1-5：同 requestCancel 总路径，挂 catchError 防未处理异步异常。
    unawaited(_registry.cancelSessionCommands(sessionId).catchError((_) {}));
  }
  /// R9：会话删除后清运行时残留——此前 ChatStore.deleteChat 只删会话与磁盘，
  /// Runner 侧排队桶/流式态/命令轨迹、Gate 侧审批队列/信任桶、Registry 侧
  /// 配额分账/后台任务均按旧会话 id 残留（id 永不复用，即常驻内存泄漏；
  /// 取消 keepQueue 的排队追问更永久滞留）。运行中会话拒绝删除，
  /// 此处同样守卫：在途直接返回防误清。
  Future<void> dropSessionState(String sessionId) async {
    if (sessionId.isEmpty) return;
    if (_runningSessions.contains(sessionId)) return;
    _pendingQueuesBySession.remove(sessionId);
    _queuedTurnConfigsBySession.remove(sessionId);
    // R1-A5：删会话级联清排队图片暂存，不跨会话泄漏。
    _pendingImagesBySession.remove(sessionId);
    _pendingImageRefsBySession.remove(sessionId);
    _streamContentBySession.remove(sessionId);
    _streamReasoningBySession.remove(sessionId);
    _streamPartsBySession.remove(sessionId);
    // E60：节流时间戳桶同摘（id 永不复用，残留即常驻泄漏）。
    _lastStreamNotifyAt.remove(sessionId);
    // A4：若补刷定时器归属本会话，取消并清空，避免删会话后定时器继续触发。
    if (_streamNotifyTimerFor == sessionId) {
      _streamNotifyTimer?.cancel();
      _streamNotifyTimer = null;
      _streamNotifyTimerFor = '';
    }
    _currentToolBySession.remove(sessionId);
    _turnCommandsBySession.remove(sessionId);
    // T1：活动计数桶同摘（id 永不复用，残留即常驻泄漏）。
    _toolActivityBySession.remove(sessionId);
    _readFilesBySession.remove(sessionId);
    _searchQueriesBySession.remove(sessionId);
    _changedFilesBySession.remove(sessionId);
    _rootPathBySession.remove(sessionId);
    // C-CTX-4：工具轨迹桶同摘（id 永不复用，残留即常驻泄漏）。
    _turnToolTraceBySession.remove(sessionId);
    // A1-1：会话 mode 桶同摘（id 永不复用，残留即常驻泄漏）。
    _modeBySession.remove(sessionId);
    // A1-5：上下文分解与会话费用两个按会话桶此前漏清——dropSessionState
    // 清了其余 20+ 桶唯独漏这两个，长期使用按删除会话数无界累积。
    _contextBreakdownBySession.remove(sessionId);
    _sessionCostBySession.remove(sessionId);
    _cancelledRunSessions.remove(sessionId);
    // R1-1：会话删除同步摘子 Agent 世代/登记桶，防 id 残留泄漏。
    _subagentGenBySession.remove(sessionId);
    _subagentsOfGen.remove(sessionId);
    // A2：token 计数/名额/预占桶同摘（id 永不复用，不清即常驻泄漏）。
    _subagentsThisTurn.remove(sessionId);
    _subagentPromptTokensThisTurn.remove(sessionId);
    _subagentCompletionTokensThisTurn.remove(sessionId);
    _subagentReservedTokens.remove(sessionId);
    // D1：删会话清空子 Agent 排队队列与请求快照。
    _subagentQueueBySession.remove(sessionId);
    _subagentQueuedRequests.removeWhere((_, r) => r.sessionId == sessionId);
    // A3：usage 校准桶同摘（id 永不复用，不清即常驻泄漏）。
    _usageCalibrationBySession.remove(sessionId);
    // A3：日费用轮首快照桶同摘。
    forgetDayCostState(sessionId);
    // A11：清本会话子代理嵌套报告——此前只清世代/指纹桶，报告列表
    // 按 sessionId 残留，删会话后内存泄漏且不会出现在任何 UI。
    _subagentReports.removeWhere((r) => r.sessionId == sessionId);
    // A4：异步子 Agent 结果池/在途/归属按会话摘除——此前无会话归属，
    // 删会话后未 poll 的结果对象与 pending id 常驻至进程退出。
    final asyncIds = _asyncSubagentSessions.entries
        .where((e) => e.value == sessionId)
        .map((e) => e.key)
        .toList();
    for (final id in asyncIds) {
      _asyncSubagentSessions.remove(id);
      _asyncSubagentResults.remove(id);
      _asyncSubagentPending.remove(id);
      _asyncSubagentConsumed.remove(id);
    }
    // B8：tombstone 集合有界（id 永不复用，长会话累积即常驻）。
    while (_asyncSubagentConsumed.length > 512) {
      _asyncSubagentConsumed.remove(_asyncSubagentConsumed.first);
    }
    // R1-11：指纹桶同摘。
    _toolCallFingerprints.remove(sessionId);
    // F4/F5：循环检测守卫与 Lead/Worker 路由状态同摘。
    _loopGuardsBySession.remove(sessionId);
    _leadWorkerBySession.remove(sessionId);
    // A7-R2：压缩三桶+压缩中标记+工具步计时+post-edit 两桶同摘——
    // 此前 dropSessionState 漏清这 7 个按会话 Map（id 永不复用，残留即
    // 常驻泄漏；下次同 id 场景不存在，纯属内存滞留）。
    _lastCompactionSummaryBySession.remove(sessionId);
    _lastTokensBeforeBySession.remove(sessionId);
    _lastTokensAfterBySession.remove(sessionId);
    _compactingBySession.remove(sessionId);
    _toolStepStartedAtBySession.remove(sessionId);
    _turnStartedAtBySession.remove(sessionId);
    _phaseStartedAtBySession.remove(sessionId);
    _streamRetryAttemptBySession.remove(sessionId);
    // B2：E4 auto-test 回灌计数桶同摘——该表是库级顶层 Map（post_edit
    // part，扩展不能声明实例字段），此前 dropSessionState 清 20+ 桶漏它：
    // 会话 id 永不复用，残留计数即常驻内存泄漏，且同 id 复用时会把新
    // 会话首轮回灌预算误判为已用尽（turnStartedAt 相同才会误判，仍属隐患）。
    // 与 resetAutoTestLoopStateForTest 的全清入口并存（互不替代）。
    _autoTestLoopFeedbackBySession.remove(sessionId);
    // B8：写串行等待提示桶同摘——此前全库无人摘，id 永不复用即常驻泄漏。
    _writeStallBySession.remove(sessionId);
    _pendingPostEditNotice.remove(sessionId);
    _postEditFailRounds.remove(sessionId);
    // R20-A3：E5-MODEL 活跃供应商快照桶与 G2-A 规划绑定桶同摘——id 永不
    // 复用，残留即常驻泄漏。
    _activeProvidersBySession.remove(sessionId);
    _planBindingBySession.remove(sessionId);
    // 轮次供应商/模型绑定快照桶同摘——残留快照即常驻泄漏，且审批门
    // LLM 风险评分可借幽灵快照对已删会话发起评分请求。
    _turnBindingBySession.remove(sessionId);
    try {
      _client.resetAbort(sessionId: sessionId);
    } catch (e) {
      // A10：删会话清理底层失败留痕——残留 abort 标记会让新对话被误当中断。
      _warnLifecycle('删会话复位中断标记失败（$sessionId）', e);
    }
    // R-ABORTMAP：同时清 _abortResetAt 时间戳桶，防删会话后残留泄漏。
    try {
      _client.forgetSession(sessionId);
    } catch (e) {
      _warnLifecycle('删会话遗忘客户端状态失败（$sessionId）', e);
    }
    // R10：cron 上下文随会话删除失效——_cronPending 任务无会话标签，
    // 全按 _cronContext.sessionId 执行；上下文会话已删时排队任务轮空后
    // 仍逐个空转（run 入口守卫才丢）。此处匹配即清上下文+排队，
    // 与其它会话无关（_cronContext 已指向新会话时不动）。
    // R2-01：分桶后只清本会话桶，他会话上下文保留。
    // R1-5：入队已带上下文快照，此处顺带摘除归属本会话的排队任务。
    try {
      _cronContexts.remove(sessionId);
      // A4：pending 记录的 context 可空——空上下文项按 job.sessionId 匹配。
      _cronPending.removeWhere(
        (e) =>
            e.context?.sessionId == sessionId ||
            (e.context == null && e.job.sessionId == sessionId),
      );
    } catch (e) {
      _warnLifecycle('删会话清理 cron 排队失败（$sessionId）', e);
    }
    try {
      _gate.endRun(sessionId: sessionId);
    } catch (e) {
      _warnLifecycle('删会话结束审批轮失败（$sessionId）', e);
    }
    try {
      await _registry.endSession(sessionId);
    } catch (e) {
      // A10：注册侧会话台账清理失败（终端/后台任务残留）必须可见，
      // 否则删会话后进程泄漏无迹可查。
      _warnLifecycle('删会话清理注册侧台账失败（$sessionId）', e);
    }
    notifyListeners();
  }
  /// A10：生命周期清理失败的告警出口——异常必须留痕但不阻断收尾流程
  /// （cancel/shutdown/drop 均需幂等走完剩余步骤）。日志自身失败静默，
  /// 不反噬调用点。
  void _warnLifecycle(String what, Object e) {
    try {
      AppLogger.instance.warn('agent', '$what：$e');
    } catch (_) {}
  }

  /// （测试可见）：按会话读轮次供应商/模型绑定快照——删会话回收断言用。
  @visibleForTesting
  ({AiProviderConfig provider, AiModelOption model})? turnBindingForTest(
    String sessionId,
  ) =>
      _turnBindingBySession[sessionId];
  Future<void> shutdown() async {
    // E60：流式补刷定时器一并收（停机后不再有补刷回调）。
    _streamNotifyTimer?.cancel();
    _streamNotifyTimer = null;
    _lastStreamNotifyAt.clear();
    _cronScheduler?.dispose();
    _cronScheduler = null;
    // B21：停机标志——子 Agent 进度节流的 100ms 延迟回调短路，不再对
    // 已销毁的 UI notifyListeners。
    _subagentShutdownFlag = true;
    requestCancel();
    // 命令进程先终止并等待（5s 超时兜底）：退出/面板卸载路径上 requestCancel
    // 内部的 cancelCommands 是 unawaited，引擎拆树快时信号可能来不及到达；
    // 这里再同步收口一次，避免常驻 shell / 后台命令成孤儿残留。二次 terminateAll
    // 幂等，已退出进程表为空即空跑。
    try {
      await _registry.cancelCommands().timeout(const Duration(seconds: 5));
    } catch (_) {}
    // 常驻终端 / 后台任务一并收口（terminateAll 不含这两类）。
    try {
      await _registry.cancelAllBackgroundTasks().timeout(
        const Duration(seconds: 5),
      );
    } catch (_) {}
    // 等子 Agent 退出再清资源：此前只发取消不等完成，句柄泄漏。
    // 轮询 3 秒，退完即走，卡住不阻塞窗口关闭。
    // use-after-dispose 防护：_registry.dispose 会关共享 processManager，
    // 在途孤儿子 Agent 仍 await runtime.run，此前无条件 dispose 即撞窗口。
    // 等不到退完就不 dispose registry，只关 client；命令进程已在上一步
    // terminateAll 收口，残留由进程退出回收。
    var drained = false;
    try {
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (_activeSubagents.isNotEmpty && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      drained = _activeSubagents.isEmpty;
    } catch (e) {
      // A10：排空轮询失败（定时器异常等）留痕； drained 保持 false，
      // 下方按保守策略不 dispose registry。
      _warnLifecycle('停机排空子 Agent 轮询失败', e);
    }
    if (drained) {
      await _registry.dispose();
    }
    // 先摘请求层重试回调：client 在途退避可能在 dispose 之后才回调，
    // 留着会打到已释放的 ChangeNotifier 并长期持有 runner 引用。
    _client.onRetryAttempt = null;
    _client.dispose();
    // R6-03：退出擦除内存主密钥缓存，防 dump 常驻泄漏。
    try {
      SecretVault.clearDeviceKeyCache();
    } catch (e) {
      // A10：擦除失败必须可见——密钥缓存在退出后仍驻留内存。
      _warnLifecycle('退出擦除内存密钥缓存失败', e);
    }
  }
  /// R1-5（测试可见）：是否处于在途运行态——排队触发需先确认 _running，
  /// 否则 fire 走即时路径、快照口径不被覆盖（合跑负载下偶发竞态）。
  @visibleForTesting
  bool get runningForTest => _running;
}
