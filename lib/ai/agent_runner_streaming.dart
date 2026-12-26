part of 'agent_runner.dart';
// 拆分说明：AgentRunner 原为单一 ChangeNotifier 子类，类内调用 notifyListeners()
// 合法；按功能拆为同库 part（扩展成员与类成员同库），调用点行为不变。
// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member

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

  /// 进度行时间源：与工具步计时同源（测试可注入 debugStepClockForTest）。
  DateTime _progressClock() =>
      AgentRunner.debugStepClockForTest?.call() ?? DateTime.now();

  /// 统一写「当前工具/在途状态」并重设阶段起点。
  /// 工具开始（非空）、工具收尾（null）、子 Agent 起止都走这里，
  /// 进度行的「阶段 · Ns」因此始终对应真实阶段切换，不在 UI 侧猜。
  void _setCurrentTool(String sessionId, String? value) {
    if (sessionId.isEmpty) return;
    _currentToolBySession[sessionId] = value;
    _phaseStartedAtBySession[sessionId] = _progressClock();
  }

  /// 流中断自动重试的当前次数（0=未在重试）：进度行显示「第 N 次重试」。
  int streamRetryAttemptOf(String sessionId) =>
      _streamRetryAttemptBySession[sessionId] ?? 0;

  /// 请求层（429/5xx 退避）重试可见性：client 在每次重试前回调 attempt
  /// （1 起），拿到 2xx 或彻底放弃回调 0。写进与流重试同一个计数桶，
  /// 进度行直接复用「第 N 次重试」——此前请求层退避全程静默，界面只有
  /// 「正在请求模型 · 28s」然后突然"请求失败"，观感就是没重试直接断了。
  void handleClientRetryAttempt(String sessionId, int attempt) {
    if (attempt <= 0) {
      final had = _streamRetryAttemptBySession.remove(sessionId);
      if (had != null) {
        try {
          notifyListeners();
        } catch (_) {}
      }
      return;
    }
    _streamRetryAttemptBySession[sessionId] = attempt;
    // 退避期间没有流事件驱动重建，这里主动通知：否则带 Retry-After 的
    // 30s 等待里进度行不会更新，可见性等于没做。
    // runner 已 dispose 时在途请求仍可能回调（ChangeNotifier 已释放，
    // notify 会抛）：这里静默兜住，不让退出期的迟到回调炸日志。
    try {
      notifyListeners();
    } catch (_) {}
  }

  /// 本轮起点（轮首等模型时刻）：进度行显示「本轮 Ms」用。
  DateTime? turnStartedAtOf(String sessionId) =>
      _turnStartedAtBySession[sessionId];

  /// 当前阶段起点：进度行显示「阶段 Ns」用；空则退回本轮起点。
  DateTime? phaseStartedAtOf(String sessionId) =>
      _phaseStartedAtBySession[sessionId];

  /// 流式有序片段快照（不可变副本），供尾块步间交织渲染；空则回退三块。
  List<ChatMessagePart> streamPartsOf(String sessionId) =>
      List.unmodifiable(_streamPartsBySession[sessionId] ?? const []);

  /// 增量文本归入同型末尾段，段类型切换时另开新段。
  void _appendStreamPart(String sessionId, String type, String delta) {
    if (delta.isEmpty) return;
    final list = _streamPartsBySession[sessionId] ??= <ChatMessagePart>[];
    if (list.isNotEmpty && list.last.type == type) {
      list[list.length - 1] = list.last.appendText(delta);
    } else {
      list.add(
        type == 'thinking'
            ? ChatMessagePart.thinking(delta)
            : ChatMessagePart.text(delta),
      );
    }
  }

  /// 命令段由 turn 侧 parts 桶在命令记录落盘后直接追加，这里不另设。

  /// 重试截断/轮首复位：清掉流式片段桶，下一段重新累积。
  void _resetStreamParts(String sessionId) {
    _streamPartsBySession.remove(sessionId);
  }
  // A11：兼容转发壳已删——审批状态唯一真相源是 ApprovalGate，
  // UI 与测试一律走 runner.approvals.pendingApproval/pendingQuestion。
}
