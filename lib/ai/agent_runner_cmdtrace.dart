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

  /// 本轮读取过的文件路径（去重保序快照，流式摘要行/落盘共用）。
  List<String> readFilesOf(String sessionId) =>
      _readFilesBySession[sessionId] ?? const [];

  /// 本轮搜索过的关键词（去重保序快照，摘要行展开/落盘共用）。
  List<String> searchQueriesOf(String sessionId) =>
      _searchQueriesBySession[sessionId] ?? const [];

  /// 本轮已更改的文件路径（去重保序快照）——对话流最底部的「已更改 xxx」
  /// 行用它；空表示本轮还没改过文件。
  List<String> changedFilesOf(String sessionId) =>
      _changedFilesBySession[sessionId] ?? const [];

  /// 收录工具结果里的 touchedFiles（写/编辑/新建/删除/移动），去重保序。
  /// 用户在对话流最底部要看到逐条「已更改 xxx」，所以这里只收真正落过
  /// 文件的调用（result.ok 且 touchedFiles 非空）。
  void _recordChangedFiles(String sessionId, AgentToolResult result) {
    if (sessionId.isEmpty || !result.ok || result.touchedFiles.isEmpty) {
      return;
    }
    final bucket = _changedFilesBySession.putIfAbsent(sessionId, () => []);
    for (final raw in result.touchedFiles) {
      final shown = _changedPathForDisplay(sessionId, raw);
      if (shown == null || shown.isEmpty) continue;
      if (!bucket.contains(shown)) bucket.add(shown);
    }
  }

  /// 已更改路径的展示口径：工作区内绝对路径收敛为相对路径，其余原样
  /// （区外路径已被审批/敏感判定拦过，展示时保留全路径便于定位）。
  String? _changedPathForDisplay(String sessionId, String raw) {
    var path = raw.replaceAll('\\', '/').trim();
    if (path.isEmpty) return null;
    while (path.startsWith('./')) {
      path = path.substring(2);
    }
    final root = _rootPathBySession[sessionId];
    if (root != null && root.isNotEmpty) {
      final rootSlash = root.replaceAll('\\', '/').replaceAll(RegExp(r'/$'), '');
      if (path == rootSlash) return null;
      if (path.startsWith('$rootSlash/')) {
        path = path.substring(rootSlash.length + 1);
      }
    }
    return path.isEmpty ? null : path;
  }

  /// 从搜索类工具入参提取关键词键（query/keyword/pattern/text）。
  static String? _searchQueryFromArgs(Map<String, dynamic> args) {
    const keys = ['query', 'keyword', 'keywords', 'pattern', 'text'];
    for (final k in keys) {
      final v = args[k];
      if (v is String && v.trim().isNotEmpty) return v.trim();
    }
    return null;
  }

  /// 收录搜索关键词（去重保序）；仅 searches 分类工具调用。
  void _recordSearchQuery(String sessionId, Map<String, dynamic> args) {
    if (sessionId.isEmpty) return;
    final raw = _searchQueryFromArgs(args);
    if (raw == null || raw.isEmpty) return;
    // 关键词可能带换行（多行正则），压成单行方便逐行展示。
    final q = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (q.isEmpty) return;
    final bucket = _searchQueriesBySession.putIfAbsent(sessionId, () => []);
    if (!bucket.contains(q)) bucket.add(q);
  }

  /// 从读类工具入参提取文件路径键（path/file_path/filePath/uri）；
  /// 绝对路径落在项目根内则归一为相对路径，空值/敏感路径不收录。
  static String? _readFilePathFromArgs(Map<String, dynamic> args) {
    const keys = ['path', 'file_path', 'filePath', 'uri', 'url'];
    for (final k in keys) {
      final v = args[k];
      if (v is String && v.trim().isNotEmpty) return v.trim();
    }
    return null;
  }

  /// T1：按工具名归类计数；被拒绝的调用不会到达 _pushCommandTrace
  /// （拒绝分支在调用点提前 continue），失败结果照常计数（执行过即算）。
  void _countToolActivity(String sessionId, String toolName) {
    if (sessionId.isEmpty) return;
    final cat = toolActivityCategory(toolName);
    if (cat == null) return;
    final bucket = _toolActivityBySession.putIfAbsent(sessionId, () => {});
    bucket[cat] = (bucket[cat] ?? 0) + 1;
  }

  /// 读文件命中路径 → 绝对路径（相对路径按会话工作区根拼接）。
  String? _absoluteReadPath(String sessionId, Map<String, dynamic> args) {
    final raw = _readFilePathFromArgs(args);
    if (raw == null || raw.isEmpty) return null;
    // 只处理本地文件路径；uri/url 形态（file:// 等）不驱动编辑器。
    if (raw.contains('://')) return null;
    final path = raw.replaceAll('\\', '/');
    if (path.startsWith('/') || RegExp(r'^[A-Za-z]:/').hasMatch(path)) {
      return path;
    }
    final root = _rootPathBySession[sessionId];
    if (root == null || root.isEmpty) return null;
    var rel = path;
    while (rel.startsWith('./')) {
      rel = rel.substring(2);
    }
    return rel.isEmpty ? null : '$root/$rel';
  }

  /// 收录读类工具命中的文件路径（去重保序）；仅 reads 分类工具调用。
  void _recordReadFile(String sessionId, Map<String, dynamic> args) {
    if (sessionId.isEmpty) return;
    final raw = _readFilePathFromArgs(args);
    if (raw == null || raw.isEmpty) return;
    // 归一斜杠并剥多余 ./ 前缀；绝对路径（区外读取已被审批/敏感判定拦过）
    // 原样保留用于展示。
    var rel = raw.replaceAll('\\', '/');
    while (rel.startsWith('./')) {
      rel = rel.substring(2);
    }
    if (rel.isEmpty || rel == '.') return;
    final bucket = _readFilesBySession.putIfAbsent(sessionId, () => []);
    if (!bucket.contains(rel)) bucket.add(rel);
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
    // 有序片段表：命令记录确实追加后，同步记一个 command 片段引用新记录下标；
    // 不传（恢复/兜底路径）则不落片段，UI 回退旧三段。
    List<ChatMessagePart>? parts,
    // C-CTX-7：本步正文叙述（见 _recordToolTrace）。
    String? stepText,
  }) {
    final recorded = _recordCommandTrace(out, toolName, args, result);
    if (recorded && parts != null) {
      parts.add(ChatMessagePart.command(out.length - 1));
    }
    // C-CTX-4：全工具轨迹（含不产出命令卡的文件读/搜索/编辑）——跨轮历史
    // 重建的唯一真源。口令：沿 pi（session entry 里 tool call + result 属于
    // 历史）与 DeepSeek harness（accepted tool calls and results are logged
    // and sent on later steps）口径，my_ide 之前只回放命令卡。
    _recordToolTrace(sessionId, toolName, args, result, stepText: stepText);
    // T1：全工具统一钩子处计数（与命令轨迹同点，漏计面最小）。
    _countToolActivity(sessionId, toolName);
    // 收录读类工具命中的文件路径（reads 分类才收，搜索/命令/编辑不入清单）。
    if (toolActivityCategory(toolName) == 'reads') {
      _recordReadFile(sessionId, args);
    }
    // 搜索类记录关键词（摘要行「搜索 N 次」展开后逐行给出搜了什么）。
    if (toolActivityCategory(toolName) == 'searches') {
      _recordSearchQuery(sessionId, args);
    }
    // 读文件跟随打开：只有真正读单个文件的 read_file 触发；list_files
    // 之类的目录/元信息工具不弹编辑器。
    if (toolName == 'read_file' && result.ok) {
      final abs = _absoluteReadPath(sessionId, args);
      if (abs != null) {
        try {
          onFileRead?.call(abs);
        } catch (_) {}
      }
    }
    // 已更改文件：对话流最底部逐条「已更改 xxx」（写/编辑/新建/删除/移动）。
    _recordChangedFiles(sessionId, result);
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

  /// C-CTX-4：把一次工具调用收进本轮轨迹桶。单条结果截 1200 字、单轮最多
  /// 40 条，保证"下一轮知道做过什么"又不至于把预算吃满。
  ///
  /// 超出上限时**保头 + 保尾**（此前 removeAt(0) 只丢最旧）：本轮开头那几条
  /// 往往是"读规则/建上下文/定方案"的根，丢了模型会以为没做过而重做一遍，
  /// 对话越跑越偏；尾部是最近进展，也不能丢。因此固定保留前 [headKeep] 条，
  /// 淘汰中间最旧的一条。
  void _recordToolTrace(
    String sessionId,
    String toolName,
    Map<String, dynamic> args,
    AgentToolResult result, {
    int outputMax = 1200,
    int maxEntries = 40,
    int headKeep = 6,
    // C-CTX-7：本步正文（模型发起本批调用前说的话），随轨迹落盘并在
    // 历史回放时还原成 assistant.tool_calls.content。
    String? stepText,
    int stepTextMax = 500,
  }) {
    final brief = _stepArgsBrief(args);
    final head = brief.isEmpty ? toolName : '$toolName($brief)';
    var output = result.output.trim();
    if (output.length > outputMax) {
      output = '${output.substring(0, outputMax)}…';
    }
    final entry = CommandRecord(
      command: head,
      output: output,
      ok: result.ok,
      // C-CTX-6：真实入参随轨迹落盘（脱敏+限长）。历史回放靠它还原
      // assistant.tool_calls.arguments；此前只存人类可读摘要，回放时
      // 现编 `{"args":"<摘要>"}`——与工具 schema 不同构，模型跨轮学到
      // 的就是错的调用约定（重做已做过的工具、参数写错、答偏）。
      args: sanitizeToolArgs(args),
      // C-CTX-7：本步叙述（截断保可读，脱敏在 toJson 里再做一层）。
      stepText: _stepNarrationSlice(stepText, stepTextMax),
    );
    final bucket = _turnToolTraceBySession.putIfAbsent(
      sessionId,
      () => <CommandRecord>[],
    );
    bucket.add(entry);
    if (bucket.length > maxEntries) {
      // 保头（前 headKeep 条）+ 保尾，淘汰中间最旧的一条；headKeep 大于
      // 上限时退化为丢最旧，不至于越界。
      final dropAt = headKeep < bucket.length ? headKeep : 0;
      bucket.removeAt(dropAt);
    }
  }

  /// C-CTX-7：本步正文切给轨迹用——去首尾空白，空即 null；超长按
  /// [max] 截断并显式标注（模型读到截断标记就知道当时还说了更多）。
  static String? _stepNarrationSlice(String? text, int max) {
    final t = (text ?? '').trim();
    if (t.isEmpty) return null;
    final runes = t.runes.toList();
    if (runes.length <= max) return t;
    return '${String.fromCharCodes(runes.take(max))}…（后续叙述已截断）';
  }

  /// C-CTX-6：工具真实入参 → 可回放的 JSON（脱敏 + 限长）。
  ///
  /// 空参返回 null；序列化后超 [maxTotal] 同样返回 null——write_file 这类
  /// 带整文件内容的调用不适合进历史（预算必爆），此时该条降级为文本轨迹，
  /// 宁可少一条结构化回放，也不给模型一个伪造参数。
  static Map<String, dynamic>? sanitizeToolArgs(
    Map<String, dynamic> args, {
    int maxPerValue = 600,
    int maxTotal = 6000,
  }) {
    if (args.isEmpty) return null;
    Object? walk(Object? v, int depth) {
      if (v == null || v is num || v is bool) return v;
      if (v is String) {
        final red = AppLogger.redactSensitiveText(v);
        final runes = red.runes.toList();
        // 截断要显式说明"原文更长"：只写省略号时模型会把 600 字的
        // write_file 入参当成"我当初就写了这么点"，接着写就截断文件。
        return runes.length <= maxPerValue
            ? red
            : '${String.fromCharCodes(runes.take(maxPerValue))}…（入参过长已截断）';
      }
      if (depth >= 3) return '…';
      if (v is List) return [for (final e in v.take(50)) walk(e, depth + 1)];
      if (v is Map) {
        return {
          for (final e in v.entries.take(50))
            '${e.key}': walk(e.value, depth + 1),
        };
      }
      return '$v';
    }

    final out = <String, dynamic>{};
    for (final e in args.entries) {
      out[e.key] = walk(e.value, 0);
    }
    final encoded = jsonEncode(out);
    if (encoded.length > maxTotal) return null;
    return out;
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

  /// C-CTX-2：命令输出压成单行、截到 [max] 个 rune（不切坏中文/emoji）。
  /// 只用于"历史回放"，不是完整输出——完整输出仍在 ChatMessage.commands 里
  /// 供界面展开查看。
  static String _historyCommandOutput(String raw, {int max = 240}) {
    final oneLine = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (oneLine.isEmpty) return '';
    final runes = oneLine.runes.toList();
    if (runes.length <= max) return oneLine;
    return '${String.fromCharCodes(runes.take(max))}…';
  }

  /// C-CTX-2：命令本身过长（多行 heredoc）时压成单行前 200 rune。
  static String _truncate200(String s) {
    final oneLine = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    final runes = oneLine.runes.toList();
    if (runes.length <= 200) return oneLine;
    return '${String.fromCharCodes(runes.take(200))}…';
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

  /// C-CTX-5：历史里的工具调用按**原生** assistant.tool_calls + tool 结果消息
  /// 回放（pi：session entry 转成 user/assistant/tool-result 消息；DeepSeek
  /// harness：accepted tool calls and results are sent on later steps）。
  ///
  /// 只回放"当前工具表里仍然存在"的工具名：历史里的工具可能已被改名/移除，
  /// 部分网关对未知 tool_use 会直接 400；这些降级项继续走文本轨迹块，
  /// 保证信息不丢且协议合法。
  ///
  /// C-CTX-6：入参也必须"真实可考"——只有记录里带结构化 [CommandRecord.args]
  /// 才回放成 tool_calls；旧会话/超大入参（args==null）同样降级为文本轨迹块。
  /// 此前从 `tool(摘要)` 里截出人类可读串再包成 `{"args": 摘要}`：与真实
  /// schema（如 `{"path": string}`）不同构，模型读历史会学到错误的调用约定，
  /// 表现为重做已完成的工具、参数写错、答非所问。
  static String historyTextForPrompt(ChatMessage m) => _historyText(m);

  @visibleForTesting
  static List<Map<String, dynamic>> historyAssistantEntriesForTest(
    ChatMessage m,
    Set<String> liveToolNames,
  ) {
    if (m.toolTrace.isEmpty) {
      return [
        {'role': 'assistant', 'content': _historyText(m)},
      ];
    }
    final entries = <Map<String, dynamic>>[];
    final leftover = <CommandRecord>[];
    var seq = 0;
    // C-CTX-7：本步正文只挂在该步第一条调用上（同一步多个工具共享同一段
    // 叙述，逐条重复会变成"同一句话说了三遍"）；与上一条相同也不重复挂。
    String? lastNarration;
    for (final t in m.toolTrace) {
      final name = _traceToolName(t.command);
      if (name.isEmpty || t.args == null || !liveToolNames.contains(name)) {
        leftover.add(t);
        continue;
      }
      seq++;
      final id = 'hist_${m.id}_$seq';
      // 每条调用独立成 assistant(tool_calls) -> tool result 对。此前把最终
      // 答复文本挂在第一批 tool_calls 上，再平铺所有 tool 结果，模型看到的
      // 顺序是“已完成结论 + 调用 + 结果”，容易把上一轮自报完成当成当前
      // 事实；顺序回放为真实的调用/结果后，终答统一放到所有工具结果之后。
      final say = t.stepText;
      final attach = say != null && say.isNotEmpty && say != lastNarration;
      if (attach) lastNarration = say;
      entries.add({
        'role': 'assistant',
        'content': attach ? say : null,
        'tool_calls': [
          {
            'id': id,
            'type': 'function',
            'function': {
              'name': name,
              'arguments': jsonEncode(t.args),
            },
          },
        ],
      });
      // C-CTX-6：失败结果必须带失败标——此前只写输出文本，`（无输出）` 时
      // 成功/失败完全不可辨，模型会以为自己那次调用成功了。
      final body = t.output.isEmpty ? '（无输出）' : t.output;
      entries.add({
        'role': 'tool',
        'tool_call_id': id,
        'name': name,
        'content': t.ok ? body : '【失败】$body',
      });
    }
    if (seq == 0) {
      return [
        {'role': 'assistant', 'content': _historyText(m)},
      ];
    }
    final head = _historyText(m, includeToolTrace: false).trimRight();
    final finalContent = leftover.isEmpty
        ? head
        : '$head${_toolTraceHistoryBlock(leftover)}';
    if (finalContent.trim().isNotEmpty) {
      entries.add({'role': 'assistant', 'content': finalContent});
    }
    return entries;
  }

  /// C-CTX-6：`tool(摘要)` 里的摘要**不再**被当成参数回放（见上方
  /// historyAssistantEntriesForTest 注释）。工具名解析仍需它。
  static String _traceToolName(String command) {
    final text = command.trim();
    if (text.isEmpty) return '';
    final idx = text.indexOf('(');
    final name = idx <= 0 ? text : text.substring(0, idx);
    return name.trim();
  }

  /// C-CTX-4：把落盘的全工具轨迹渲染成历史文本块。
  /// 单条：`n. tool(args) → ok/退N：<结果开头>`；结果压成单行（保留换行会
  /// 让历史膨胀且更容易被模型当成指令块）。
  static String _toolTraceHistoryBlock(List<CommandRecord> trace) {
    const perItemMax = 700;
    const totalMax = 5200;
    const maxItems = 18;
    final picks = trace.length <= maxItems
        ? trace
        : trace.sublist(trace.length - maxItems);
    final items = <String>[];
    var used = 0;
    var index = 0;
    for (final t in picks) {
      index++;
      final out = _historyCommandOutput(t.output, max: perItemMax);
      final status = t.ok ? 'ok' : '失败';
      final item = StringBuffer('$index. ${_truncate200(t.command)} → $status');
      if (out.isNotEmpty) item.write('：$out');
      final text = item.toString();
      if (used + text.length > totalMax) {
        items.add('…（其余工具调用略）');
        break;
      }
      used += text.length;
      items.add(text);
    }
    final head = trace.length > picks.length
        ? '【本轮工具记录（共 ${trace.length} 次，仅列最近 ${picks.length} 次）】'
        : '【本轮工具记录】';
    return '\n$head\n${items.join('\n')}';
  }

  /// 历史 assistant 文本：正文 + 操作文件 + 命令轨迹 + 版本ID + 子Agent摘要，
  /// 避免压缩/截断后丢失“做过什么工具操作”的轨迹。只做文本拼接，不改变落盘结构。
  static String _historyText(ChatMessage m, {bool includeToolTrace = true}) {
    // 模型可能把本函数注入历史的【本轮…】轨迹块复述进可见正文并落盘；发模型前
    // 先非破坏性剥除复述块，避免把模型自己的回声再当历史注入、逐轮累积或照抄
    // 陈旧版本号。结构化 files/commands/version 仍在下方按当前记录重新追加。
    // C-CTX-1：优先用未剥离代码块的原文（rawText）——落盘正文把 ``` 块换成了
    // 「代码已写入文件」占位，若拿 text 建历史，模型跨轮就看不见自己写过的代码。
    final stored = (m.rawText != null && m.rawText!.trim().isNotEmpty)
        ? m.rawText!
        : m.text;
    final baseText = stripEchoedTurnTrace(stored);
    if (m.files.isEmpty &&
        m.commands.isEmpty &&
        m.toolTrace.isEmpty &&
        m.subAgents.isEmpty &&
        m.afterVersionId == null &&
        m.beforeVersionId == null) {
      return baseText;
    }
    final buf = StringBuffer(baseText);
    // C-CTX-4（pi / DeepSeek harness 口径）：工具调用与结果属于会话历史，
    // 后续每一步都要带上。此前跨轮只有"最近 3 条命令各 240 字"，文件读写、
    // 搜索、编辑全被丢掉，模型下一轮只能重跑同样的工具——这就是"跨轮失忆"。
    // 现在按落盘的 toolTrace 逐条回放（单条 700 字、最多 18 条、整块 5200 字），
    // 与 _budgetHistory 的计费口径一致（那里按全量 command+output 计）。
    if (includeToolTrace && m.toolTrace.isNotEmpty) {
      buf.write(_toolTraceHistoryBlock(m.toolTrace));
    }
    if (m.files.isNotEmpty) {
      buf.write('\n\n【本轮操作文件】${m.files.take(10).join(', ')}');
      if (m.files.length > 10) buf.write(' 等共 ${m.files.length} 个');
    }
    if (m.commands.isNotEmpty && m.toolTrace.isEmpty) {
      // C-CTX-2：命令要带结果（退出码 + 输出开头）。此前只拼命令字符串，
      // 输出整段丢弃，模型下一轮完全不知道自己上次跑出了什么，只能重跑一遍
      // 同样的 analyze/build/grep——这正是"跨轮像失忆"。取最近 3 条（最相关），
      // 每条输出去空白后截 240 字符，整段封顶 1200 字符控预算；单行拼接，
      // 保持 stripEchoedTurnTrace 的整行剥除口径不变。
      final picks = m.commands.length <= 3
          ? m.commands
          : m.commands.sublist(m.commands.length - 3);
      final items = <String>[];
      var used = 0;
      for (final c in picks) {
        final code = c.ok ? 'ok' : '退 ${c.exitCode ?? '?'}';
        final out = _historyCommandOutput(c.output);
        var item = '\$ ${_truncate200(c.command)} → $code';
        if (out.isNotEmpty) item = '$item：$out';
        if (used + item.length > 1200) {
          items.add('…（其余命令略）');
          break;
        }
        used += item.length;
        items.add(item);
      }
      buf.write('\n【本轮执行命令】${items.join('；')}');
      if (m.commands.length > picks.length) {
        buf.write(' 等共 ${m.commands.length} 条');
      }
    }
    // C-CTX-3：读过哪些文件同样是对模型有用的状态（避免重复整读）。
    if (m.readFiles.isNotEmpty) {
      buf.write('\n【本轮读取文件】${m.readFiles.take(12).join(', ')}');
      if (m.readFiles.length > 12) {
        buf.write(' 等共 ${m.readFiles.length} 个');
      }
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
