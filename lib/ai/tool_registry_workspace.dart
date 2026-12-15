part of 'tool_registry.dart';

/// 工作区绑定/进程管理/子Agent挑选/生命周期
extension ToolRegistryWorkspace on ToolRegistry {
  /// A6：补丁journal残留读取（生产消费端）——apply_patch 提交前写
  /// journal、成功清；进程被 kill 在提交序列中间即半落盘残留。
  /// 此前只有写/清/测试读取，重启无人提示，journal 闭环断裂。
  /// Runner 每轮开始读取并注入系统提示，人工核对不自动重放。
  Future<List<String>> readPatchJournalResidue(String? rootPath) async {
    if (rootPath == null || rootPath.isEmpty) return const [];
    final tools = _workspaceTools[rootPath];
    if (tools == null) return const [];
    try {
      return await tools.readPatchJournal();
    } catch (_) {
      return const [];
    }
  }
  void setWorkspace(String? rootPath) => _gate.setWorkspace(rootPath);

  /// B5：后台任务完成通知（取即清，一次性）——已结束未通知任务的摘要+新增
  /// 输出尾部。供轮首 _loadTurnInputs 注入（steer）；无工作区绑定或异常
  /// 返回 null（通知缺失不得阻断轮次）。
  String? takeBackgroundNotice(String? rootPath, String sessionId) {
    if (rootPath == null || rootPath.isEmpty) return null;
    final tools = _workspaceTools[rootPath];
    if (tools == null) return null;
    try {
      return tools.takeBackgroundNotice(sessionId: sessionId);
    } catch (_) {
      return null;
    }
  }
  /// 子 Agent 复用的进程管理器：子 Agent 的后台任务/终端挂同一管理器，
  /// 父循环取消/退出时统一终止，不再每 spawn 泄漏一套 CommandProcessManager。
  CommandProcessManager get sharedProcessManager => _processManager;
  /// T36：poll_task 命中异步子 Agent 派生池时取回结果。
  /// 返回 null = 该 id 不是异步派生（调用方继续走 bgTasks 旧路径）。
  /// 消费语义：结果池命中即移除并返回；在途池命中返回"仍在跑"提示。
  /// D2：args.resume=true 时把续跑位与工作区根透传给 Runner
  /// （读盘取回续跑快照需异步，且快照目录挂在 rootPath 下）。
  Future<AgentToolResult?> _pickAsyncSubagent(
    Map<String, dynamic> args,
    String sessionId,
    String rootPath,
  ) async {
    final pick = _onPickAsyncSubagent;
    if (pick == null) return null;
    final id = '${args['taskId'] ?? ''}'.trim();
    if (id.isEmpty) return null;
    // 是否异步派生由 Runner 池判定（此处不再用前缀猜）——调用方传自己的
    // spawnId 时不会带 async- 前缀，前缀猜测会漏。
    final result = await pick(id, sessionId, rootPath, args['resume'] == true);
    if (result == null) return null;
    return AgentToolResult(
      ok: result.ok,
      output: result.output,
      touchedFiles: result.touchedFiles,
      preview: result.preview,
      untrusted: result.untrusted,
      source: result.source,
      promptTokens: result.promptTokens,
      completionTokens: result.completionTokens,
    );
  }
  /// A6：供只读复核等内部路径复用同工作区的 AgentTools（_workspaceTools
  /// 缓存实例）——此前复核路径每次新建实例（工厂默认各带一个
  /// CommandProcessManager/TerminalSessionStore，用后即弃且从不 dispose），
  /// 长会话反复混批持续累积。复用后调用方不承担 dispose 责任（实例归
  /// registry 生命周期管理）。
  /// R1-1（规则1#1）：绑定即确保实例存在——此前本方法对未绑定过的根返回
  /// null（调用方要自行直建），LRU 逐出后同样 null；现统一走 _bindWorkspace
  /// 的"触点+建缺"语义，两个工作区交替调用拿到的恒是同一缓存实例。
  Future<AgentTools?> obtainWorkspaceTools(String rootPath) async {
    if (rootPath.isEmpty) return null;
    return _bindWorkspace(rootPath);
  }

  /// R1-1（规则1#1）：绑定工作区 = LRU 触点 + 确保缓存实例存在（失缺即建）。
  /// 此前本方法一次性 dispose 其它全部工作区的 AgentTools/浏览器工具：
  /// 双工作区并行会话交替执行时，A 的一次工具调用就会把 B 在途的后台任务/
  /// 终端杀掉（use-after-dispose，工具执行点 tool_registry_execute.dart
  /// 与 agent_runner_readonly_exec.dart 的每次调用都触发）。现改为 LRU
  /// 有界缓存：仅逐出最久未用的超限条目（非当前绑定项上限
  /// [_kWorkspaceLruOtherMax] 个），被绑定的当前工作区永不被逐出；
  /// dispose()/dropWorkspace() 全清口径不变。
  Future<AgentTools> _bindWorkspace(String rootPath) async {
    // 触点：命中/失缺都移到队尾（最新被绑定）。List 保序，remove+add
    // 即 LRU 的"最近使用"语义。
    _workspaceLru.remove(rootPath);
    _workspaceLru.add(rootPath);
    // 逐出超限的最久未用条目（dispose 释放其中的终端仓/后台任务/浏览器
    // 句柄）。队尾是当前绑定项，故上限 = 其它条目上限 + 1；removeAt(0)
    // 取的是队首最旧项，恒非当前绑定项。
    while (_workspaceLru.length > ToolRegistry._kWorkspaceLruOtherMax + 1) {
      final oldest = _workspaceLru.removeAt(0);
      await _workspaceTools.remove(oldest)?.disposeBackgroundTasks();
      await _browserTools.remove(oldest)?.dispose();
    }
    return _workspaceTools.putIfAbsent(
      rootPath,
      // 会话取消联动：search_text 运行中轮询 gate 取消态，取消即杀搜索 isolate。
      // R1-F1：写盘统一关口同样等restore——直调execute()不再绕过互斥。
      () =>
          AgentTools(rootPath: rootPath, processManager: _processManager)
            ..isSessionCancelled = _gate.isSessionCancelled
            ..restoreBusyCheck = _restoreBusyCheck
            ..restoreGenCheck = _restoreGenCheck,
    );
  }
  Future<void> dispose() async {
    for (final tools in _workspaceTools.values) {
      await tools.disposeBackgroundTasks();
    }
    _workspaceTools.clear();
    for (final tools in _browserTools.values) {
      await tools.dispose();
    }
    _browserTools.clear();
    // R1-1：LRU 触点序列同清——全清后残留键会占据逐出配额，使后续绑定
    // 误逐仍在缓存中的工作区。
    _workspaceLru.clear();
    await _processManager.dispose();
  }
}
