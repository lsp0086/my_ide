part of 'approval_gate.dart';

/// 取消与队列泵域：请求取消内部实现、按会话队列长度、审批队列泵出。
extension _ApprovalGateCancelExt on ApprovalGate {
  void _requestCancelInner({String sessionId = '', bool localOnly = false}) {
    // R11R1：per-session 取消不再置全局 _cancelRequested（与 AgentRunner
    // isRunSessionCancelled 同口径：Runner 侧按会话隔离 runtime/命令，
    // 此前 Gate 侧任一会话取消即全局 true，他会话审批/只读批连带误停）。
    // 空 sessionId=全局兜底（关窗/shutdown），才置全局广播。
    // R2-04：localOnly只清排队不置取消标记——单工具超时熔断用，
    // 写串行取消判定不再被误标"用户中断"。
    if (!localOnly) {
      if (sessionId.isEmpty) {
        _cancelRequested = true;
      } else {
        _cancelledSessions.add(sessionId);
      }
    }
    final onlySession = sessionId.isNotEmpty;
    for (final q in _approvalQueue.where(
      (e) => !onlySession || e.sessionId == sessionId,
    )) {
      if (!q.completer.isCompleted) q.completer.complete(false);
    }
    _approvalQueue.removeWhere((e) => !onlySession || e.sessionId == sessionId);
    for (final q in _questionQueue.where(
      (e) => !onlySession || e.sessionId == sessionId,
    )) {
      if (!q.completer.isCompleted) q.completer.complete(null);
    }
    _questionQueue.removeWhere((e) => !onlySession || e.sessionId == sessionId);
    if (_approvalCompleter != null &&
        !_approvalCompleter!.isCompleted &&
        (!onlySession || _pendingApprovalSessionId == sessionId)) {
      final completer = _approvalCompleter;
      _approvalCompleter = null;
      _pendingApproval = null;
      _pendingApprovalSessionId = '';
      _pendingApprovalEntryId = '';
      completer?.complete(false);
      _pumpApprovalQueue();
    }
    if (_questionCompleter != null &&
        !_questionCompleter!.isCompleted &&
        (!onlySession || _pendingQuestionSessionId == sessionId)) {
      final completer = _questionCompleter;
      // A3（2026-12-22）：结算即撤队首提问超时 Timer——此前仅 endRun/
      // resolveQuestion 撤销，取消路径结算后 Timer 空转最长
      // effectiveApprovalTimeout()（可配 1h）且 _pendingQuestionEntry
      // 残留 stale 引用。
      _pendingQuestionEntry?.timeoutTimer?.cancel();
      _pendingQuestionEntry = null;
      _questionCompleter = null;
      _pendingQuestion = null;
      _pendingQuestionSessionId = '';
      completer?.complete(null);
      _pumpQuestionQueue();
    }
    notifyApprovalChanged();
  }

  int _sessionQueueLen<T>(List<T> queue, String sessionId) {
    if (queue.isEmpty) return 0;
    if (sessionId.isEmpty) return queue.length;
    if (queue is List<_QueuedApproval>) {
      return (queue as List<_QueuedApproval>)
          .where((e) => e.sessionId == sessionId)
          .length;
    }
    if (queue is List<_QueuedQuestion>) {
      return (queue as List<_QueuedQuestion>)
          .where((e) => e.sessionId == sessionId)
          .length;
    }
    return 0;
  }

  void _pumpApprovalQueue() {
    if (_approvalCompleter != null) return;
    if (_approvalQueue.isEmpty) {
      _pendingApproval = null;
      _pendingApprovalSessionId = '';
      _pendingApprovalEntryId = '';
      // P2-#10：队首真身随展示态摘除（无展示项即无在跑倒计时）。
      _approvalHeadEntry = null;
      notifyApprovalChanged();
      return;
    }
    final next = _approvalQueue.removeAt(0);
    _pendingApproval = next.approval;
    _approvalCompleter = next.completer;
    _pendingApprovalSessionId = next.sessionId;
    _pendingApprovalEntryId = next.entryId;
    // P2-#10：上屏即登记真身——超时计时、分组卡成员快照都以它为准，
    // 避免"副本展示、倒计时在别处"导致分组卡片与实际决议错位。
    _approvalHeadEntry = next;
    notifyApprovalChanged();
    // P2-#10：新队首上屏，按其展示集（队首 + G5 分组卡成员）起算超时。
    _refreshApprovalTimeoutTimers();
  }

  /// P2-#10：按当前展示集维护超时计时——展示集 = 队首 + 分组卡中紧随的
  /// 同会话连续只读段（与 _approvalGroupEntries 同口径，二者共用同一批
  /// 真身对象，天然一致）。
  /// - 启：展示集内未计时的项，从上屏这一刻起算 effectiveApprovalTimeout；
  /// - 停：离开展示集（分组断裂等）或已结算的项撤销计时，下次上屏重算
  ///   （保证"用户看不见的条目永不因超时被提前拒绝"）。
  /// 幂等：已武装的项不重启（展示不中断则倒计时不中断）。
  void _refreshApprovalTimeoutTimers() {
    final keep = <_QueuedApproval>{};
    final head = _approvalHeadEntry;
    if (head != null && !head.completer.isCompleted) {
      keep.add(head);
      // 分组卡成员与队首同屏展示，一并上屏起算（G5 连续同会话只读段）。
      if (ApprovalGate.isReadonlyApprovalKindForTimeout(head.approval.kind)) {
        for (final q in _approvalQueue) {
          if (q.sessionId != head.sessionId) break;
          if (!ApprovalGate.isReadonlyApprovalKindForTimeout(q.approval.kind)) {
            break;
          }
          keep.add(q);
        }
      }
    }
    // 停：排队中但已不在展示集的项（分组断裂/被后续写类挤出同屏视图）
    // 撤销计时——它回到"未上屏"状态，下次成为展示项时重新起算。
    for (final q in _approvalQueue) {
      if (keep.contains(q)) continue;
      final t = q.timeoutTimer;
      if (t != null) {
        t.cancel();
        q.timeoutTimer = null;
      }
    }
    // 启：展示集内尚未计时的项上屏起算（队首真身不在 _approvalQueue，
    // 不会误入上方停机扫描）。
    for (final e in keep) {
      if (e.timeoutTimer == null) _armApprovalTimeout(e);
    }
  }

  /// P2-#10：给单条展示项武装超时 Timer。结算即撤（completer 完成时
  /// whenComplete cancel）——resolve/drop/cancel/endRun/beginRun 任何
  /// 路径都会 complete completer，不遗留 Timer（testWidgets pending-timer
  /// 不变量要求，与 I4 本地通知计时同一撤销口径）。
  void _armApprovalTimeout(_QueuedApproval entry) {
    final completer = entry.completer;
    if (completer.isCompleted) return;
    final timer = Timer(ApprovalGate.effectiveApprovalTimeout(), () {
      entry.timeoutTimer = null;
      _onApprovalTimeout(entry);
    });
    entry.timeoutTimer = timer;
    unawaited(
      completer.future
          .whenComplete(timer.cancel)
          .catchError((Object _) => false),
    );
  }

  /// P2-#10：单条展示项超时结算——决议口径与改版前逐字一致
  /// （G-R2-13 只读白名单且开超时继续 → 放行；否则置 _timedOutSessions
  /// 会话标记并按拒绝结算；A9/G-R2-13 遥测经 entry.timedOut 区分），
  /// 只是计时起点从入队改上屏。
  void _onApprovalTimeout(_QueuedApproval entry) {
    final completer = entry.completer;
    if (completer.isCompleted) return;
    entry.timedOut = true;
    // G-R2-13：只读类审批超时策略——开关开启且 kind 属只读白名单时，
    // 超时放行（继续执行）而非拒绝；写类/命令类恒超时拒绝（fail-closed）。
    // 敏感路径读（~/.ssh 等）恒不在放行之列：超时继续不得 fail-open。
    final timeoutContinue =
        ApprovalGate._approvalTimeoutContinue() &&
        ApprovalGate.isReadonlyApprovalKindForTimeout(entry.approval.kind) &&
        !ApprovalGate.isSensitiveReadApprovalForTimeout(entry.approval);
    if (timeoutContinue) {
      // 超时放行不置会话级 _timedOutSessions：该标记语义是"上次 false
      // 源于超时"，放行返回 true 无此语义，残留会把同会话后续"用户拒绝"
      // 误判为超时；遥测经 entry.timedOut 记 timeout_continue。
      if (identical(_approvalCompleter, completer)) {
        resolveApproval(true);
      } else {
        _approvalQueue.remove(entry);
        completer.complete(true);
        notifyApprovalChanged();
      }
      _refreshApprovalTimeoutTimers();
      return;
    }
    _bumpCount(_timedOutSessions, entry.sessionId);
    if (identical(_approvalCompleter, completer)) {
      resolveApproval(false);
    } else {
      _approvalQueue.remove(entry);
      completer.complete(false);
      notifyApprovalChanged();
    }
    _refreshApprovalTimeoutTimers();
  }
}
