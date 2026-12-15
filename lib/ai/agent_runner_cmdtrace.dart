part of 'agent_runner.dart';
// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
// 拆分说明：AgentRunner 原为单一 ChangeNotifier 子类，类内调用 notifyListeners()
// 合法；按功能拆为同库 part（扩展成员与类成员同库），调用点行为不变，
// 此处忽略"扩展内不得调用 protected 成员"的静态告警。


/// T1：工具名 → 活动分类（Trae 摘要行口径）。未归类返回 null 不计数
/// （命令/文件编辑/子Agent 已有专属块，不在摘要行重复）。
String? toolActivityCategory(String name) {
  switch (name) {
    case 'read_file':
    case 'read_media':
    case 'list_files':
    case 'repo_map':
    case 'get_diagnostics':
    case 'lsp_definition':
    case 'lsp_references':
    case 'lsp_hover':
    case 'mcp_read_resource':
      return 'reads';
    case 'search_text':
    case 'semantic_search':
      return 'searches';
  }
  if (name.startsWith('computer_')) return 'computers';
  if (name.startsWith('browser_')) return 'browsers';
  return null;
}

/// 命令轨迹与历史文本
extension AgentRunnerCommandTrace on AgentRunner {
  /// B6：工具步计时键——`sessionId#toolCallId` 复合键；id 为空（历史
  /// 调用点）回落 `sessionId` 单键。并行只读批同会话 6 工具同步计时，
  /// 单键写入会互相覆写、remove 后其余工具 ms 恒 0。
  String _toolStepTimerKey(String sessionId, String? toolCallId) {
    final id = (toolCallId ?? '').trim();
    return id.isEmpty ? sessionId : '$sessionId#$id';
  }

  /// B6：按会话取最旧一条未消费计时键——不带 id 的调用点（历史入口）
  /// 的配对兜底：写入序与 trace 回写序一致（同批按 pending 序），
  /// FIFO 即正确配对。
  String? _oldestToolStepTimerKey(String sessionId) {
    for (final key in _toolStepStartedAtBySession.keys) {
      if (key == sessionId || key.startsWith('$sessionId#')) return key;
    }
    return null;
  }

  /// B6：摘除本条工具步的计时键——优先按复合键精确摘除，未命中再按本
  /// 会话最旧一条兜底（带 id 写入 + 历史无 id 回写并存时不失配）。
  DateTime? _takeToolStepStartedAt(String sessionId, String? toolCallId) {
    final exact = _toolStepTimerKey(sessionId, toolCallId);
    final hit = _toolStepStartedAtBySession.remove(exact);
    if (hit != null) return hit;
    final oldest = _oldestToolStepTimerKey(sessionId);
    return oldest == null ? null : _toolStepStartedAtBySession.remove(oldest);
  }

  List<CommandRecord> turnCommandsOf(String sessionId) => sessionId.isEmpty
      ? _turnCommands
      : (_turnCommandsBySession[sessionId] ?? const []);

  /// T1：本轮工具活动计数（只读快照，流式摘要行/落盘共用）。
  Map<String, int> toolActivityOf(String sessionId) =>
      _toolActivityBySession[sessionId] ?? const {};

  /// T1：按工具名归类计数；被拒绝的调用不会到达 _pushCommandTrace
  /// （拒绝分支在调用点提前 continue），失败结果照常计数（执行过即算）。
  void _countToolActivity(String sessionId, String toolName) {
    if (sessionId.isEmpty) return;
    final cat = toolActivityCategory(toolName);
    if (cat == null) return;
    final bucket = _toolActivityBySession.putIfAbsent(sessionId, () => {});
    bucket[cat] = (bucket[cat] ?? 0) + 1;
  }
  void _pushCommandTrace(
    List<CommandRecord> out,
    String toolName,
    Map<String, dynamic> args,
    AgentToolResult result, {
    String sessionId = '',
    // B6：tool_call id 透传——与 _executeToolWithGuards 写入的复合键配对
    // 摘除；历史调用点（turn/resume 两域）不带 id，按本会话最旧一条配对。
    String? toolCallId,
  }) {
    _recordCommandTrace(out, toolName, args, result);
    // T1：全工具统一钩子处计数（与命令轨迹同点，漏计面最小）。
    _countToolActivity(sessionId, toolName);
    // 手机端 WS step 事件：不分工具类型（file 类不进 CommandRecord 也要
    // 上报），ms 取本步执行入口登记的差值（无登记回落 0）。
    if (sessionId.isNotEmpty) {
      final startedAt = _takeToolStepStartedAt(sessionId, toolCallId);
      // A1-STEP：WS 回调（对端断连/dispose 后写失败）抛错不得把本步
      // 工具执行折叠为失败——结果已产出，吞掉回调异常继续回写。
      try {
        onToolStep?.call(
          sessionId,
          tool: toolName,
          args: _stepArgsBrief(args),
          status: result.ok ? 'ok' : 'failed',
          ms: startedAt == null
              ? 0
              : (AgentRunner.debugStepClockForTest?.call() ?? DateTime.now())
                  .difference(startedAt)
                  .inMilliseconds,
        );
      } catch (_) {}
    }
    // R11R8：流式镜像只写本会话桶——此前全局 _turnCommands 无条件被
    // 他会话覆盖，A 流式块里出现 B 的命令；全局兜底仅空 session 保留。
    if (sessionId.isEmpty) {
      _turnCommands = List.unmodifiable(out);
    } else {
      _turnCommandsBySession[sessionId] = List.unmodifiable(out);
    }
    // A1-NOTIFY：命令轨迹回写处的通知同样走安全入口——UI 监听器抛错
    // （dispose 后回调等）不得把工具结果回写折叠成异常（与 turn 域
    // _notifyListenersSafe 同口径）。
    _notifyListenersSafe();
  }

  /// 工具步骤摘要参数：优先取常见语义键的命令/路径/查询，回落第一个非空
  /// 字符串值；rune 安全截断 + 脱敏（与 CommandRecord 同口径）。
  static String _stepArgsBrief(Map<String, dynamic> args) {
    const preferred = [
      'command',
      'cmd',
      'path',
      'file_path',
      'filePath',
      'url',
      'selector',
      'query',
      'q',
      'pattern',
      'task',
      'prompt',
      'text',
    ];
    for (final k in preferred) {
      final v = args[k];
      if (v is String && v.trim().isNotEmpty) {
        return AppLogger.redactSensitiveText(_truncate80(v.trim()));
      }
    }
    for (final v in args.values) {
      if (v is String && v.trim().isNotEmpty) {
        return AppLogger.redactSensitiveText(_truncate80(v.trim()));
      }
    }
    return '';
  }

  /// rune 安全截断（中文/emoji 不切乱码，与 clipRunes 同口径本地实现）。
  static String _truncate80(String s) {
    final runes = s.runes.toList();
    if (runes.length <= 80) return s;
    return '${String.fromCharCodes(runes.take(80))}…';
  }

  /// 测试钩子：穿过 _pushCommandTrace 触发 onToolStep（含事件发射路径）。
  @visibleForTesting
  void pushCommandTraceForTest(
    List<CommandRecord> out,
    String toolName,
    Map<String, dynamic> args,
    AgentToolResult result, {
    String sessionId = '',
  }) => _pushCommandTrace(out, toolName, args, result, sessionId: sessionId);
  /// 历史 assistant 文本：正文 + 操作文件 + 命令轨迹 + 版本ID + 子Agent摘要，
  /// 避免压缩/截断后丢失“做过什么工具操作”的轨迹。只做文本拼接，不改变落盘结构。
  String _historyText(ChatMessage m) {
    // 模型可能把本函数注入历史的【本轮…】轨迹块复述进可见正文并落盘；发模型前
    // 先非破坏性剥除复述块，避免把模型自己的回声再当历史注入、逐轮累积或照抄
    // 陈旧版本号。结构化 files/commands/version 仍在下方按当前记录重新追加。
    final baseText = stripEchoedTurnTrace(m.text);
    if (m.files.isEmpty &&
        m.commands.isEmpty &&
        m.subAgents.isEmpty &&
        m.afterVersionId == null &&
        m.beforeVersionId == null) {
      return baseText;
    }
    final buf = StringBuffer(baseText);
    if (m.files.isNotEmpty) {
      buf.write('\n\n【本轮操作文件】${m.files.take(10).join(', ')}');
      if (m.files.length > 10) buf.write(' 等共 ${m.files.length} 个');
    }
    if (m.commands.isNotEmpty) {
      buf.write(
        '\n【本轮执行命令】${m.commands.take(5).map((c) => c.command).join('；')}',
      );
      if (m.commands.length > 5) buf.write(' 等共 ${m.commands.length} 条');
    }
    // 探针/预算口径对齐：_budgetHistory 已计 subAgents，此处不拼会使探针系统性
    // 低估（3×20k），压缩触发偏晚致步中 400。
    if (m.subAgents.isNotEmpty) {
      buf.write(
        '\n【子Agent】${m.subAgents.take(3).map((s) => s.output.length > 200 ? '${s.task}：${s.output.substring(0, 200)}…' : '${s.task}：${s.output}').join('；')}',
      );
      if (m.subAgents.length > 3) buf.write(' 等共 ${m.subAgents.length} 个');
    }
    final vid = m.afterVersionId ?? m.beforeVersionId;
    if (vid != null) buf.write('\n【版本】$vid');
    return buf.toString();
  }
}
