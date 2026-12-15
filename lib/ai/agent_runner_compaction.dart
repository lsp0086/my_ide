part of 'agent_runner.dart';
// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
// 拆分说明：AgentRunner 原为单一 ChangeNotifier 子类，类内调用 notifyListeners()
// 合法；按功能拆为同库 part（扩展成员与类成员同库），调用点行为不变，
// 此处忽略"扩展内不得调用 protected 成员"的静态告警。

// ── E2 上下文压缩输出预留 + 压缩事件落账 ──────────────────────────────────
// Roo Code 智能压缩默认预留 30% 窗口（20% 输出 + 10% 缓冲），口径见
// https://roocodeinc.github.io/Roo-Code/features/intelligent-context-condensing ：
// 压缩预算=压缩后上下文 + 输出预留 ≤ 模型窗口——压缩请求自身作为输入进
// 上下文、摘要与后续回复还要占输出，若按 100% 窗口做历史预算，压缩生成
// 阶段即把窗口吃满、后续一次响应都装不下。
// 预留比例做成常量/默认值（不新增设置 UI）：默认值与生产口径一致，需要
// 覆盖时由调用方读 prefs 后在 loadSettings 内写入本变量；压缩触发阈值
// （compactTriggerRatio）保持既有口径不变，本预留只约束"压缩后上下文 +
// 预留输出"的上界，不改变何时触发。
// 接线范围：手动入口 compactNow 与轮首自动入口 _maybeCompactContext
// （agent_runner_turn_request.dart）均已接入预留校验与事件落账。

/// E2：输出预留比例（默认 20%——给压缩后的当轮回复留输出空间）。
double compactionOutputReserveRatio = 0.2;

/// E2：缓冲预留比例（默认 10%——压缩请求自身输入 + 摘要生成的余量）。
double compactionBufferReserveRatio = 0.1;

/// E2（测试可见）：一次响应的最低预算 token——预留后至少还要给一次完整
/// 响应留下这么多空间，否则压缩完成也发不出有效回复。
const int compactionMinResponseTokens = 1000;

/// E2（测试可见）：压缩输出预留 token 数 = 窗口 × (输出比例 + 缓冲比例)。
/// 窗口非正返回 0（调用方按无窗口语义跳过预留校验）。
int compactionOutputReserveTokens(int contextLimit) {
  if (contextLimit <= 0) return 0;
  final ratio = compactionOutputReserveRatio + compactionBufferReserveRatio;
  return (contextLimit * ratio).round();
}

/// E2（测试可见）：压缩后上下文 + 输出预留是否仍装得进窗口。
bool compactionPostBudgetFitsForTest({
  required int tokensAfter,
  required int contextLimit,
}) {
  if (contextLimit <= 0) return false;
  return tokensAfter + compactionOutputReserveTokens(contextLimit) <=
      contextLimit;
}

/// E2（测试可见）：预留后是否仍够一次响应的最低预算（窗口 - 预留 ≥
/// [compactionMinResponseTokens]）。
bool compactionReserveLeavesResponseBudgetForTest(int contextLimit) {
  if (contextLimit <= 0) return false;
  return contextLimit - compactionOutputReserveTokens(contextLimit) >=
      compactionMinResponseTokens;
}

/// E2：压缩事件落账（既有日志通道，与轮首压缩失败 warn 同 tag 口径）——
/// 记录触发前后 token 数、压缩条数与输出预留，供"压不动/预留不足"事后
/// 回查。落账失败不得阻断压缩主流程（调用方已 try 包裹处同样兜底）。
void _logCompactionEvent({
  required String level,
  required String message,
}) {
  try {
    if (level == 'warn') {
      AppLogger.instance.warn('compact', message);
    } else {
      AppLogger.instance.info('compact', message);
    }
  } catch (_) {}
}


/// 上下文压缩与token账
extension AgentRunnerCompaction on AgentRunner {
  /// D1-M4：按会话分桶——任一会话压缩中为 true（便捷全局判断），
  /// 单会话 UI 一律用 [compactingOf(sessionId)]，并行 A/B 互不干扰。
  bool get compacting => _compactingBySession.containsValue(true);
  /// D1-M4：本会话是否压缩中（UI 并行会话各看各的状态）。
  bool compactingOf(String sessionId) =>
      _compactingBySession[sessionId] == true;
  String? get lastCompactionSummary => _lastCompactionSummary;
  int? get lastTokensBefore => _lastTokensBefore;
  int? get lastTokensAfter => _lastTokensAfter;
  // A11：分桶读数——并行会话各读各桶（全局镜像仅保留最近一次压缩）。
  int? lastTokensBeforeOf(String sessionId) =>
      _lastTokensBeforeBySession[sessionId];
  int? lastTokensAfterOf(String sessionId) =>
      _lastTokensAfterBySession[sessionId];
  // A3：全局 usageCalibration getter 已删——并行会话各读各的桶
  // （AgentRunner.usageCalibrationOf），单份全局值是污染源。
  /// G2-1（对齐 Cline v3.31 manual compact / OpenHands v1.13 usage meter）：
  /// 手动立即压缩入口——复用自动压缩管线（ContextCompactor.compact 生成
  /// LLM 摘要 → saveCompaction 落盘 → 下轮以【历史摘要】system 注入并按
  /// untilMessageId 边界替换旧历史），不受阈值限制，但会话在跑时拒绝
  /// （与运行中遍历/在途压缩互斥）。返回人类可读结果文本（成功含摘要
  /// 长度与压缩前后条数，失败返回原因）。
  Future<String> compactNow({
    required String sessionId,
    required AiProviderConfig provider,
    required AiModelOption model,
    String? rootPath,
  }) async {
    final session = _chats.sessionById(sessionId);
    if (session == null) return '压缩失败：会话不存在';
    // A11：双入口并发闸——compactNow 与轮首 _maybeCompactContext 共用
    // _compactingBySession 分桶；已在压缩即拒绝，防两次全量摘要并发跑
    // 模型、互覆 saveCompaction（摘要与 untilMessageId 边界错乱）。
    if (_compactingBySession[sessionId] == true) {
      return '会话正在压缩中，请稍后再试';
    }
    if (_runningSessions.contains(sessionId) ||
        _chats.isSessionLocked(sessionId)) {
      return '会话正在运行中，请等本轮结束后再压缩';
    }
    if (session.messages.isEmpty) return '会话暂无历史，无需压缩';
    final compactor = ContextCompactor(client: _client)
      ..triggerRatio = compactTriggerRatio
      ..keepRecent = compactKeepRecent
      ..summaryModelKey = agentSummaryModel
      // B9：自定义摘要指令（空=默认要求块）。
      ..summaryInstruction = agentCompactPrompt
      // R-SUMMARY-MODEL：摘要模型解析需要本会话已配置 provider 集合（按会话
      // 分桶，并行 run() 不互踩）；无集合时回落主模型（行为与旧版一致）。
      ..summaryProviders = _activeProvidersOf(sessionId).isEmpty
          ? null
          : _activeProvidersOf(sessionId);
    // D1-M4：压缩态按会话分桶写入——并行会话压缩互不覆盖，
    // UI 经 compactingOf(sessionId) 只显示本会话数字。
    _compactingBySession[sessionId] = true;
    notifyListeners();
    try {
      final result = await compactor.compact(
        history: List<ChatMessage>.from(session.messages),
        provider: provider,
        model: model,
        previousSummary: session.compactionSummary,
        previousUntilMessageId: session.compactionUntilMessageId,
        sessionId: sessionId,
      );
      // A6：反涨保护先于空摘要判定——F2 触发 reductionFailed 时 summary
      // 回落 previousSummary（可能为空），只判 summary.isEmpty 会把
      // "压缩反涨"误报成"模型无返回"；只判 droppedCount==0 又会误报成
      // "历史较少"。两条歧路都以反涨错误优先。轮首路径 _maybeCompactContext
      // 已正确 warn，本入口同口径补齐。
      //
      // E2：每条终止路径都先落账压缩事件（触发前后 token 数、压缩条数、
      // 输出预留），再返回可读文案——落账只写日志不改变返回值语义。
      final contextLimit = compactor.contextLimitOf(model);
      final reserve = compactionOutputReserveTokens(contextLimit);
      // E2：压缩条数（dropped）与前后 token 取本次压缩结果字段。
      final eventTokens =
          'token ${result.tokensBefore}→${result.tokensAfter}，'
          '压缩 ${result.droppedCount} 条';
      if (result.reductionFailed) {
        _logCompactionEvent(
          level: 'warn',
          message: '上下文压缩终止：token $eventTokens '
              '未下降（窗口 $contextLimit）',
        );
        return result.reductionError ?? '压缩后 token 未下降，已保留原历史';
      }
      if (result.summary.isEmpty) {
        _logCompactionEvent(
          level: 'warn',
          message: '上下文压缩失败：摘要为空（$eventTokens，窗口 $contextLimit）',
        );
        return '压缩失败：摘要生成失败（模型无返回），可稍后重试';
      }
      if (result.droppedCount == 0) {
        _logCompactionEvent(
          level: 'warn',
          message: '上下文压缩无可压缩内容：$eventTokens'
              '（保留最近 $compactKeepRecent 条，窗口 $contextLimit）',
        );
        return '历史较少（保留最近 $compactKeepRecent 条），暂无可压缩内容';
      }
      // G2-2 同口径：手动压缩摘要同样携带当前待办状态（读盘失败静默跳过）。
      var finalSummary = result.summary;
      try {
        final todosBlock = await buildTodosStatusBlock(rootPath, sessionId: sessionId);
        if (todosBlock != null && todosBlock.isNotEmpty) {
          finalSummary = '$finalSummary\n\n$todosBlock';
        }
      } catch (_) {}
      await _chats.saveCompaction(
        sessionId: sessionId,
        summary: finalSummary,
        droppedCount: result.droppedCount,
        untilMessageId: result.untilMessageId,
        // runner 侧写压缩：带 internal 旁路（与会话锁口径一致）。
        internal: true,
      );
      _lastCompactionSummary = finalSummary;
      _lastTokensBefore = result.tokensBefore;
      _lastTokensAfter = result.tokensAfter;
      // A11：手动入口同步分桶（与轮首入口同口径）。
      _lastTokensBeforeBySession[sessionId] = result.tokensBefore;
      _lastTokensAfterBySession[sessionId] = result.tokensAfter;
      _lastCompactionSummaryBySession[sessionId] = finalSummary;
      // E2：压缩事件落账（既有 compact 日志通道，与轮首压缩失败 warn 同 tag）。
      _logCompactionEvent(
        level: 'info',
        message: '上下文压缩完成（手动入口）：token ${result.tokensBefore}'
            '→${result.tokensAfter}，压缩 ${result.droppedCount} 条，'
            '窗口 $contextLimit，输出预留 $reserve',
      );
      // E2：输出预留校验——压缩后上下文 + 预留 > 窗口时只告警不阻断
      // （历史已压不动，强退会把用户手动入口变成不可用）；文案提示用户
      // 缩短历史或换更大窗口模型。
      String? reserveNote;
      if (contextLimit > 0 &&
          !compactionPostBudgetFitsForTest(
            tokensAfter: result.tokensAfter,
            contextLimit: contextLimit,
          )) {
        reserveNote = '（注意：压缩后上下文 + 输出预留 $reserve 已超窗口 '
            '$contextLimit，后续响应仍可能因过长失败，建议缩短历史或换更大窗口模型）';
        _logCompactionEvent(
          level: 'warn',
          message: '上下文压缩后仍超输出预留：token ${result.tokensAfter} + '
              '预留 $reserve > 窗口 $contextLimit（压缩 ${result.droppedCount} 条）',
        );
      }
      // E5 compaction 点位：手动压缩完成后同样触发（负载=压缩前后 token
      // 概数）。fire-and-forget：手动压缩面板操作不阻塞在 hook 审批/执行上；
      // 失败吞掉只记 warn（helper 内部），不阻断压缩结果返回。
      unawaited(_runCompactionHookPoint(
        rootPath: rootPath,
        sessionId: sessionId,
        tokensBefore: result.tokensBefore,
        tokensAfter: result.tokensAfter,
      ));
      return '压缩完成：丢弃 ${result.droppedCount} 条历史，'
          '摘要 ${finalSummary.length} 字，'
          '上下文估算 ${result.tokensBefore}→${result.tokensAfter} tokens'
          '${reserveNote ?? ''}';
    } catch (e) {
      _logCompactionEvent(level: 'warn', message: '上下文压缩异常：$e');
      return '压缩失败：$e';
    } finally {
      // D1-M4：只清本会话桶——并行会话各自的压缩态互不清。
      // A7-R2：改 remove 不留 `[sid]=false` 残键——按会话 Map 只增不删
      // 即常驻泄漏，且 compactingOf 语义不变（缺键==false）。
      _compactingBySession.remove(sessionId);
      notifyListeners();
    }
  }
}
