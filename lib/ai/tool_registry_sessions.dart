part of 'tool_registry.dart';

/// 会话取消/结束/台账
extension ToolRegistrySessions on ToolRegistry {
  /// A4：按工作区摘除缓存——_workspaceTools/_browserTools 按 rootPath 缓存，
  /// _bindWorkspace 平时只做 LRU 有界逐出（R1-1）；项目关闭（窗口关闭/
  /// 关项目）后没有对应入口，缓存连同 CommandProcessManager/TerminalSessionStore/
  /// 后台任务表常驻至进程退出。关项目钩子显式调用本方法兜底。
  /// 键口径与 _bindWorkspace 一致（原串相等 + 规范化相等双判，防尾斜杠
  /// 之类等价路径漏摘）。
  Future<void> dropWorkspace(String rootPath) async {
    // R1-A8：'' 键为"未开项目"浏览器工具缓存——项目关闭时同样摘除释放
    // （CDP 连接/后台句柄），此前 isEmpty 早退使其常驻至进程退出。
    // 下次未开项目使用时按 putIfAbsent 重建，行为等价于切工作区。
    if (rootPath.isEmpty) {
      final browser = _browserTools.remove('');
      if (browser != null) {
        try {
          await browser.dispose();
        } catch (_) {}
      }
      return;
    }
    final norm = p.normalize(p.absolute(rootPath));
    bool hit(String key) =>
        key == rootPath || p.equals(p.normalize(p.absolute(key)), norm);
    for (final key in _workspaceTools.keys.where(hit).toList()) {
      final tools = _workspaceTools.remove(key);
      // R1-1：LRU 触点序列同摘——幽灵键会占据逐出配额，使后续绑定误逐
      // 仍在缓存中的工作区。
      _workspaceLru.remove(key);
      if (tools != null) {
        try {
          await tools.disposeBackgroundTasks();
        } catch (_) {}
      }
    }
    for (final key in _browserTools.keys.where(hit).toList()) {
      final browser = _browserTools.remove(key);
      _workspaceLru.remove(key);
      if (browser != null) {
        try {
          await browser.dispose();
        } catch (_) {}
      }
    }
  }

  Future<void> cancelCommands() => _processManager.terminateAll();

  /// 退出/全局取消兜底：清全部工作区工具的常驻终端与后台任务。
  /// terminateAll 只管前台命令句柄，常驻 shell / `_bgTasks` 在此收口，
  /// 避免退出后后台任务与终端进程成孤儿残留。
  Future<void> cancelAllBackgroundTasks() async {
    for (final tools in _workspaceTools.values) {
      try {
        await tools.disposeBackgroundTasks();
      } catch (_) {}
    }
  }
  Future<void> cancelSessionCommands(String sessionId) async {
    for (final tools in _workspaceTools.values) {
      await tools.disposeBackgroundTasks(sessionId: sessionId);
    }
    // R1-02：前台同样按会话杀——此前只清后台，前台孤儿常驻。
    try {
      await _processManager.terminateSession(sessionId);
    } catch (_) {}
  }
  /// A2-1：轮入口复位会话取消标记（AgentRunner.run 调用）——子 Agent 超时/
  /// 取消置位的 _cancelledSessions 标记不得跨轮污染，否则该会话 search_text
  /// 恒返空。对所有工作区工具实例统一摘除。
  void resetSessionCancel(String sessionId) {
    if (sessionId.isEmpty) return;
    for (final tools in _workspaceTools.values) {
      tools.resetSessionCancel(sessionId);
    }
  }
  Future<void> endSession(String sessionId) async {
    for (final tools in _workspaceTools.values) {
      await tools.disposeBackgroundTasks(sessionId: sessionId);
    }
    // S1-3：会话结束同步摘 read-before-write 台账——此前 dropReadBeforeWriteState
    // 全库零调用，_readKnownAt/_toolStepBySession 按会话键长会话累积残留。
    for (final tools in _workspaceTools.values) {
      tools.dropReadBeforeWriteState(sessionId);
    }
    // R8：会话结束清分账表——此前只清后台任务，_*BySession 按会话键
    // 长会话运行累积残留（beginTurn 只清当前轮，不清结束会话）。
    // 旧全局问答去重字段同样复位（空 sessionId 路径的兼容观测）。
    // R1-3（规则1#3）：skill 白名单随会话结束摘除——同 id 新会话不得
    // 继承旧 skill 的 allowed-tools 约束（见 clearSessionSkills）。
    clearSessionSkills(sessionId);
    if (sessionId.isEmpty) {
      _lastAskSignature = '';
      _lastAskAnswer = null;
      _lastAskAt = null;
      return;
    }
    {
      _terminalWritesBySession.remove(sessionId);
      _asksBySession.remove(sessionId);
      _runCommandsBySession.remove(sessionId);
      _browserWritesBySession.remove(sessionId);
      _computerOpsBySession.remove(sessionId);
      _fetchesBySession.remove(sessionId);
      // R1-2：MCP 只读轮内配额分账随会话结束清理。
      _mcpReadsBySession.remove(sessionId);
      _askDedupBySession.remove(sessionId);
      _untrustedBySession.remove(sessionId);
    }
    dropApprovalPolicy(sessionId);
  }

  /// #71 会话钉权限：开轮首次钉入当前全局九档（已存在则不覆盖——
  /// 沿用既有 `_modeBySession ??=` 语义，后续全局档改动不翻本会话）。
  void pinApprovalPolicy(String sessionId) {
    if (sessionId.isEmpty) return;
    if (_sessionApprovalPolicy.containsKey(sessionId)) return;
    _sessionApprovalPolicy[sessionId] = <String, ApprovalAction>{
      'createInside': approveCreateInside,
      'createOutside': approveCreateOutside,
      'delete': approveDelete,
      'command': approveCommand,
      'mcp': approveMcp,
      'browser': approveBrowser,
      'computer': approveComputer,
      'fetch': approveFetch,
      'readOutside': approveReadOutside,
    };
  }

  /// #71 会话档位解析：优先会话钉档，缺失回退全局档字段。
  ApprovalAction sessionApprovalPolicy(
    String sessionId,
    String key,
    ApprovalAction fallback,
  ) =>
      _sessionApprovalPolicy[sessionId]?[key] ?? fallback;

  /// #71 会话结束/删除摘除钉档，防 id 复用后残留继承。
  void dropApprovalPolicy(String sessionId) {
    if (sessionId.isEmpty) return;
    _sessionApprovalPolicy.remove(sessionId);
  }
  /// R-END-SESSION-NORMAL：只摘会话台账不动后台任务——用于正常完轮
  /// 收尾。常驻终端/后台任务按设计跨轮存活（取消轮走 [endSession]
  /// 连任务一起清），随轮清理即失去"常驻"语义；而 read-before-write
  /// 台账、提问/审批/浏览器写等分账表是轮的作用域，必须在每轮结束
  /// 收敛才不会按会话键无限累积。
  void endSessionLedger(String sessionId) {
    final hook = ToolRegistry.debugEndSessionLedgerForTest;
    if (hook != null) {
      hook(sessionId);
      return;
    }
    if (sessionId.isEmpty) {
      _lastAskSignature = '';
      _lastAskAnswer = null;
      _lastAskAt = null;
      return;
    }
    for (final tools in _workspaceTools.values) {
      tools.dropReadBeforeWriteState(sessionId);
    }
    _terminalWritesBySession.remove(sessionId);
    _asksBySession.remove(sessionId);
    _runCommandsBySession.remove(sessionId);
    _browserWritesBySession.remove(sessionId);
    _computerOpsBySession.remove(sessionId);
    _fetchesBySession.remove(sessionId);
    // R1-2：MCP 只读轮内配额分账随会话台账清理一并摘除，不跨会话累积。
    _mcpReadsBySession.remove(sessionId);
    _askDedupBySession.remove(sessionId);
    _untrustedBySession.remove(sessionId);
  }
}
