part of 'ide_shell.dart';

/// 语音录音计时展示：mm:ss（>=1h 加 h 段，与系统录音机一致）。
String _formatVoiceElapsed(Duration d) {
  final total = d.inSeconds;
  final h = total ~/ 3600;
  final m = (total % 3600) ~/ 60;
  final s = total % 60;
  final ss = s.toString().padLeft(2, '0');
  if (h > 0) return '$h:${m.toString().padLeft(2, '0')}:$ss';
  return '$m:$ss';
}

/// build() 内大区段抽取：面板头（导出/压缩/会话列表按钮 + 压缩态/保存错误条 +
/// 会话 chips 行）、消息区（空态/消息列表/审批卡/问题卡/上下文用量条）、
/// 输入区（图片/附件预览、输入框、发送/停止键）。均为 [build] 的纯展示拆分，
/// 行为与抽取前逐字节一致。

extension _AiPanelBuildHeaderExt on _AiPanelState {
  /// D3：头部操作统一 28px 真宽——与文件树 headerAction 同口径
  /// （M3 IconButton.constraints 只是下限：48 - compact 密度 8 = 40 实宽）。
  /// 6 个按钮 × 40px + 头部 padding 28 在最窄 280px 面板（可用 252px）
  /// 溢出，费用角标会被挤出屏；28px 口径下标题+角标+按钮同排不 RenderFlex
  /// 溢出。padding zero + tightFor/minimumSize/maximumSize + shrinkWrap
  /// 一起才拿到真 28px。
  static const _kHeaderActionConstraints = BoxConstraints.tightFor(
    width: 28,
    height: 28,
  );

  List<Widget> _chatHeaderArea({
    required BuildContext context,
    required IdeColors colors,
    required AppStrings t,
    required ChatStore chats,
    required AgentRunner runner,
    required WorkspaceController workspace,
    required ChatSession? current,
    required SettingsStore settings,
    required AiProviderConfig? provider,
    required AiModelOption? model,
    required bool hasProject,
    required bool canCompose,
  }) {
    final headerActionStyle = ButtonStyle(
      minimumSize: WidgetStateProperty.all(const Size(28, 28)),
      maximumSize: WidgetStateProperty.all(const Size(28, 28)),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      backgroundColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.hovered)) return colors.panelHover;
        return Colors.transparent;
      }),
    );
    return [
      _PanelHeader(
        title: t.aiAssistant,
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              tooltip: t.exportMd,
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: _kHeaderActionConstraints,
              style: headerActionStyle,
              onPressed:
                  !hasProject ||
                      current == null ||
                      runner.isSessionRunning(current.id)
                  ? null
                  : () => _pickExportFormat(current),
              icon: Icon(
                Icons.ios_share_rounded,
                size: 16,
                semanticLabel: t.exportMd,
                color: hasProject
                    ? colors.textMuted
                    : colors.textMuted.withValues(alpha: 0.35),
              ),
            ),
            // G2-1：手动压缩入口——复用 runner 压缩管线，不受阈值
            // 限制；会话在跑/压缩中/未选模型时禁用。
            // B10：当前会话累计成本角标（与 H5 上限同源）。
            SessionCostChip(
              runner: runner,
              sessionId: current?.id,
              provider: provider,
              model: model,
              colors: colors,
            ),
            IconButton(
              // D1-M4：只显示当前会话的压缩态，并行 A/B
              // 互不干扰（此前进桶后未按会话过滤会互串）。
              tooltip: current != null && runner.compactingOf(current.id)
                  ? t.compacting
                  : t.compactNow,
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: _kHeaderActionConstraints,
              style: headerActionStyle,
              onPressed:
                  !hasProject ||
                      current == null ||
                      runner.isSessionRunning(current.id) ||
                      // 上方 current==null 已短路，此处无需再判空。
                      runner.compactingOf(current.id) ||
                      provider == null ||
                      model == null
                  ? null
                  : () => unawaited(
                      _compactNow(
                        runner: runner,
                        current: current,
                        provider: provider,
                        model: model,
                        rootPath: workspace.rootPath,
                      ),
                    ),
              icon: Icon(
                Icons.compress_rounded,
                size: 16,
                semanticLabel:
                    current != null && runner.compactingOf(current.id)
                    ? t.compacting
                    : t.compactNow,
                color:
                    hasProject &&
                        current != null &&
                        !runner.compactingOf(current.id)
                    ? colors.textMuted
                    : colors.textMuted.withValues(alpha: 0.35),
              ),
            ),
            // B9：回退最近一次压缩——恢复压缩前快照（摘要/边界），一次性；
            // 会话运行中禁用（与 runner 读历史竞态）。
            IconButton(
              tooltip: t.undoLastCompaction,
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: _kHeaderActionConstraints,
              style: headerActionStyle,
              onPressed:
                  !hasProject ||
                      current == null ||
                      chats.isSessionLocked(current.id)
                  ? null
                  : () => unawaited(
                      _undoCompaction(chats: chats, current: current),
                    ),
              icon: Icon(
                Icons.undo_rounded,
                size: 16,
                semanticLabel: t.undoLastCompaction,
                color: hasProject && current != null
                    ? colors.textMuted
                    : colors.textMuted.withValues(alpha: 0.35),
              ),
            ),
            IconButton(
              key: _chatListKey,
              tooltip: t.chatList,
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: _kHeaderActionConstraints,
              style: headerActionStyle,
              onPressed: !hasProject || chats.sessions.isEmpty
                  ? null
                  : () => _pickChat(chats),
              icon: Icon(
                Icons.forum_rounded,
                size: 16,
                semanticLabel: t.chatList,
                color: hasProject && chats.sessions.isNotEmpty
                    ? colors.textMuted
                    : colors.textMuted.withValues(alpha: 0.35),
              ),
            ),
            IconButton(
              tooltip: hasProject ? t.newChat : t.noProjectOpen,
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: _kHeaderActionConstraints,
              style: headerActionStyle,
              onPressed: hasProject ? _startNewChat : null,
              icon: Icon(
                Icons.add_comment_rounded,
                size: 16,
                semanticLabel: hasProject ? t.newChat : t.noProjectOpen,
                color: canCompose
                    ? colors.textMuted
                    : colors.textMuted.withValues(alpha: 0.35),
              ),
            ),
            IconButton(
              tooltip: t.floatChat,
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: _kHeaderActionConstraints,
              style: headerActionStyle,
              onPressed: () =>
                  _openFloatChat(context, settings, provider, model),
              icon: Icon(
                Icons.picture_in_picture_alt_rounded,
                size: 16,
                semanticLabel: t.floatChat,
                color: colors.textMuted,
              ),
            ),
          ],
        ),
      ),
      // FD10：压缩态并入面板头按钮表达（tooltip '正在压缩上下文…'+禁用态+
      // 图标变淡），不再常驻占行；压缩完成信息保留一行，可自然被后续消息顶走。
      if (current != null && (current.compactionSummary?.isNotEmpty ?? false))
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: colors.border)),
          ),
          child: Text(
            '已压缩记忆${runner.lastTokensBeforeOf(current.id) != null ? ' ${runner.lastTokensBeforeOf(current.id)}→${runner.lastTokensAfterOf(current.id)} tokens' : ''} · 丢弃 ${current.compactedDropped} 条',
            style: TextStyle(color: colors.textMuted, fontSize: 11.5),
          ),
        ),
      if (chats.lastSaveError != null)
        Container(
          width: double.infinity,
          // 语义色：亮暗主题各自适配，暗红横条不再突兀。
          color: colors.dangerStrong,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Text(
            chats.lastSaveError!,
            style: TextStyle(
              // F9：配对前景色，不再依赖 dangerStrong 恒深底。
              color: colors.onDanger,
              fontSize: 12,
            ),
          ),
        ),
    ];
  }
}

/// F2：检索命中消息定位高亮——located 时滚入可视区并给 accent 描边，
/// 定位标记清除/切会话后 child 自然回到无描边态（无状态、零常驻开销）。
class _ChatLocateHighlight extends StatefulWidget {
  const _ChatLocateHighlight({required this.locating, required this.child});

  final bool locating;
  final Widget child;

  @override
  State<_ChatLocateHighlight> createState() => _ChatLocateHighlightState();
}

class _ChatLocateHighlightState extends State<_ChatLocateHighlight> {
  @override
  void initState() {
    super.initState();
    _scheduleEnsureVisible();
  }

  @override
  void didUpdateWidget(covariant _ChatLocateHighlight oldWidget) {
    super.didUpdateWidget(oldWidget);
    // B9：同消息二次定位（locating true->false->true 经置空帧）时既有
    // State 不重走 initState——跃迁沿重新 ensureVisible，保证二次定位
    // 真滚动而非只描边。
    if (!oldWidget.locating && widget.locating) _scheduleEnsureVisible();
  }

  void _scheduleEnsureVisible() {
    if (!widget.locating) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !context.mounted) return;
      Scrollable.ensureVisible(
        context,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOutCubic,
        alignment: 0.3,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.locating) return widget.child;
    final colors = IdeColors.of(context);
    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: colors.accent, width: 1.5),
      ),
      child: widget.child,
    );
  }
}

extension _AiPanelBuildMessagesExt on _AiPanelState {
  /// 待处理交互卡（审批/提问）——作为消息列表尾部随滚动，避免固定占高
  /// 把聊天区/任务卡挤出可视区。无线程时返回 null。
  Widget? _pendingInteractionTail({required AgentRunner runner}) {
    final approvals = runner.approvals;
    final approval = approvals.pendingApproval;
    final question = approvals.pendingQuestion;
    if (approval == null && question == null) return null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (approval != null)
          if (approvals.pendingApprovalGroupSize >= 2)
            ApprovalGroupCard(
              approvals: approvals.pendingApprovalGroup,
              onDecision: (allow) => allow
                  ? approvals.allowApprovalGroup()
                  : approvals.denyApprovalGroup(),
            )
          else
            _ApprovalCard(
              approval: approval,
              // R-INTERRUPT-ID：决议带上队首审批的 interruptId，
              // resolveApprovalWithId 按 id 配对恢复（多中断映射口径），
              // 迟到决议不再误恢复后续另一条审批。
              onDecision: (approved) => approvals.resolveApprovalWithId(
                approved,
                approval.interruptId,
              ),
              onTrustRun: approval.trustKey == null
                  ? null
                  : approvals.trustCurrentAndApprove,
              // A3：永久信任——写入持久白名单跨轮生效（trustKey 为空
              // 时方法内部等同普通通过，同样不展示入口）。
              onTrustPermanently: approval.trustKey == null
                  ? null
                  : () => unawaited(approvals.trustPermanentlyAndApprove()),
              // G-R2-5：仅命令类审批提供"永久允许（入库规则）"——
              // trustKey 落库为持久 AutoApprovalRule（auto 档），
              // 文件/写类审批不渲染该入口（onPersistRule=null）。
              onPersistRule:
                  (approval.kind == 'command' ||
                          approval.kind == 'terminal-command') &&
                      approval.trustKey != null
                  ? () => unawaited(
                      _persistApprovalRuleAndApprove(runner, approval),
                    )
                  : null,
            ),
        if (question != null)
          if (question.isManualCommand)
            _ManualCommandCard(
              question: question,
              onAnswer: approvals.resolveQuestion,
              onCopy: () {
                final cmd = question.manualCommand;
                if (cmd != null && cmd.trim().isNotEmpty) {
                  Clipboard.setData(ClipboardData(text: cmd));
                }
              },
              // 与命令块同一入口：打开底部终端并预填，不自动执行。
              onOpenTerminal: _openCommandInTerminal,
            )
          else
            QuestionCard(
              question: question,
              onAnswer: approvals.resolveQuestion,
            ),
      ],
    );
  }

  List<Widget> _chatMessagesArea({
    required BuildContext context,
    required IdeColors colors,
    required AppStrings t,
    required ChatStore chats,
    required AgentRunner runner,
    required ChatSession? current,
    required bool hasProject,
    String? locateMessageId,
  }) {
    // 用户消息导航器数据源（右侧圆点轨道）：<3 条提问不弹层。
    final userDots = current == null
        ? const <({String id, String text})>[]
        : userMessageDotsForTest(current.messages);
    return [
      Expanded(
        child: !hasProject
            // D13：统一空态组件（与文件树/搜索同规格，原手写三段 Column 收敛）。
            ? EmptyState(
                icon: Icons.folder_off_rounded,
                title: t.noProjectOpen,
                detail: t.chatsStoredInProject,
                padding: const EdgeInsets.symmetric(
                  horizontal: 24,
                  vertical: 24,
                ),
                action: Material(
                  color: colors.accentSoft,
                  borderRadius: BorderRadius.circular(10),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: () => context
                        .findAncestorStateOfType<_IdeShellState>()
                        ?._pickAndOpenFolderGuarded(),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: colors.accent.withValues(alpha: 0.35),
                        ),
                      ),
                      child: Text(
                        t.openProject,
                        style: TextStyle(
                          color: colors.accent,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ),
              )
            : chats.loadingSessions
            // 启动/切项目时先上骨架：loadForProject 要读盘 + 解析 JSON，
            // 这段时间若按"没有 current"直接渲染空态，用户看到的就是
            // 一段纯空白（甚至以为界面卡死）。
            ? _ChatLoadingView(colors: colors, t: t)
            // 启动时会自动开一个空的“新对话”会话，此时 messages 为空；
            // 单看 current == null 会把它当“有内容”而画出纯白消息区
            //（用户看到的就是 AI 面板一片空白）。空会话同样走空态。
            : (current == null || (current.messages.isEmpty && !runner.running))
            ? _ChatEmptyView(
                colors: colors,
                t: t,
                hasProject: hasProject,
                running: runner.running,
                // 有 current = 已经建好会话但还没发消息：走草稿态
                //（不再显示首页欢迎卡），点「新对话」后界面才有明确变化。
                fresh: current == null,
                onNewChat: _startNewChat,
                // 点击只回填输入框并聚焦，不自动发送（无会话时发送路径
                // _sendMessage 会自建会话，用户可改完再发）。
                starters: [
                  (
                    icon: Icons.account_tree_rounded,
                    label: t.chatStarterExplain,
                    hint: t.chatStarterExplainHint,
                    onTap: () => _fillComposerDraft('帮我讲解这个项目的整体结构和核心模块职责'),
                  ),
                  (
                    icon: Icons.bug_report_rounded,
                    label: t.chatStarterBugs,
                    hint: t.chatStarterBugsHint,
                    onTap: () =>
                        _fillComposerDraft('审查这个项目，找出可能的 bug 风险和并发安全隐患，按严重度列出'),
                  ),
                  (
                    icon: Icons.science_rounded,
                    label: t.chatStarterTests,
                    hint: t.chatStarterTestsHint,
                    onTap: () => _fillComposerDraft('给核心模块补充单元测试，覆盖主要边界情况'),
                  ),
                  (
                    icon: Icons.fact_check_rounded,
                    label: t.chatStarterReview,
                    hint: t.chatStarterReviewHint,
                    onTap: () => _fillComposerDraft('审查最近改动，指出可能的问题和改进建议'),
                  ),
                ],
              )
            : Stack(
                children: [
                  Positioned.fill(
                    child: ChatHistoryShardList(
                      // H17：长会话分片渲染——首帧只构建最近窗口内的气泡，顶部
                      // 「加载更早」按步长扩窗；短会话不分片，行为与全量一致。
                      messageCount: current.messages.length,
                      resetKey: current.id,
                      // F2：检索命中定位——目标消息在窗口外时先扩窗再滚动。
                      locateIndex: locateMessageId == null
                          ? null
                          : current.messages.indexWhere(
                              (m) => m.id == locateMessageId,
                            ),
                      continuationAt: (i) =>
                          i >= 0 &&
                          i < current.messages.length &&
                          current.messages[i].retryContinuation,
                      // F4：主聊天自动滚底控制器（新消息到达时滚底）。
                      controller: _chatScrollCtl,
                      // D2：流式尾块独立子树——槽位常驻（不可见时零高），内容经
                      // 槽内 AnimatedBuilder(runner) 消费流式 delta，不再随面板
                      // 整体重建；气泡列表仅随 chats/结构态重建。
                      streamingTail: _StreamingTailSlot(
                        runner: runner,
                        sessionId: current.id,
                        tasks: _conversationTasks,
                        // 流式增长跟随：停在底部时贴底，上翻则不打断。
                        controller: _chatScrollCtl,
                      ),
                      // 审批/提问卡进滚动流末尾：不再固定挤压聊天区与任务卡。
                      interactionTail: _pendingInteractionTail(runner: runner),
                      itemBuilder: (context, index) {
                        // index 为会话内绝对消息下标（分片窗口的尾对齐保证含末条）。
                        final m = current.messages[index];
                        final isAssistant = m.role == 'assistant';
                        // R20-E6：滚底触发已移至 chats 监听（_onChatsChanged），
                        // 不再在 build 的 itemBuilder 内改写实例字段（build 副作用）
                        // 且不再依赖末条消息被构建。
                        // F3：per-message key——截断/回退删中间消息后
                        // 折叠态等有状态子树按位置复用会错挂。
                        // F2：检索命中定位消息——滚到可视区并临时高亮描边。
                        final locating =
                            locateMessageId != null && m.id == locateMessageId;
                        return _ChatLocateHighlight(
                          locating: locating,
                          child: ChatBubble(
                            key: ValueKey(m.id),
                            isUser: m.role == 'user',
                            text: m.text,
                            thinking: m.thinking,
                            thinkingCollapsed: m.thinkingCollapsed,
                            // 思考展开/收起回写消息并持久化（重建/切会话/重启保持）。
                            onThinkingCollapsedChanged: (collapsed) =>
                                unawaited(
                                  ChatScope.of(context).setThinkingCollapsed(
                                    sessionId: current.id,
                                    messageId: m.id,
                                    collapsed: collapsed,
                                  ),
                                ),
                            subAgents: m.subAgents
                                .map(
                                  (r) => (
                                    task: r.task,
                                    // 历史记录里没有逐步摘要（step 只在运行中
                                    // 实时推送），thought 是子 Agent 的推理累积，
                                    // 单独一路给卡片渲染，不再塞进 step。
                                    step: '',
                                    thought: r.thought,
                                    output: r.output,
                                    running: !r.done,
                                    status: r.status,
                                    steps: r.steps,
                                    durationMs: r.durationMs,
                                  ),
                                )
                                .toList(),
                            files: m.files,
                            keptFiles: m.keptFiles,
                            commands: m.commands
                                .map(
                                  (c) => (
                                    command: c.command,
                                    output: c.output,
                                    ok: c.ok,
                                    exitCode: c.exitCode,
                                    imageRefs: c.imageRefs,
                                    background: c.background,
                                  ),
                                )
                                .toList(),
                            parts: m.parts,
                            userEditedFiles: m.userEditedFiles,
                            imageRefs: m.images,
                            // T1：工具活动摘要行数据源（assistant 气泡渲染）。
                            toolCounts: m.toolCounts,
                            readFiles: m.readFiles,
                            searchQueries: m.searchQueries,
                            // T2：user 气泡卡外时间戳。
                            createdAt: m.createdAt,
                            versionId: m.afterVersionId,
                            sessionId: current.id,
                            messageId: m.id,
                            canRevertHunk:
                                isAssistant &&
                                !runner.isSessionRunning(current.id) &&
                                m.afterVersionId != null &&
                                // 中断轮不随对话回退：仅版本面板可恢复。
                                !m.isInterrupted,
                            isLastFileInTurn:
                                isAssistant &&
                                m.files
                                        .where((e) => !e.endsWith('.DS_Store'))
                                        .length ==
                                    1,
                            promptTokens: m.promptTokens,
                            completionTokens: m.completionTokens,
                            contextUsed: m.contextUsed,
                            contextLimit: m.contextLimit,
                            durationMs: m.durationMs,
                            stopReason: m.stopReason,
                            // 每轮助手消息都显示 tokens / 上下文 / 回撤
                            showFooterMeta: isAssistant,
                            // R-RETRY-HEAD：失败重试的接续产出不带「Agent」
                            // 归属头，正文直接接在上一条失败气泡下面。
                            showAssistantHeader: !m.retryContinuation,
                            onRevert:
                                isAssistant &&
                                    !runner.isSessionRunning(current.id) &&
                                    // 中断轮不随对话回退：仅版本面板可恢复。
                                    !m.isInterrupted
                                ? () => _revertChatMessage(current.id, m.id)
                                : null,
                            // B1-6：Plan→Act 一键延续——仅 plan 模式
                            // 正常完成的本条（最后一条）assistant
                            // 消息挂"切到 Agent 执行此方案"；辨识走
                            // planCompletedForExecute（模式+完成态），
                            // 点击回调 setMode(agent)+发送执行指令，
                            // 不重写历史。
                            onExecutePlan:
                                isAssistant &&
                                    index == current.messages.length - 1 &&
                                    planCompletedForExecute(
                                      // A1-1：按当前会话读 mode。
                                      mode: runner.modeOfSession(current.id),
                                      stopReason: m.stopReason,
                                      sessionRunning: runner.isSessionRunning(
                                        current.id,
                                      ),
                                    )
                                ? () => unawaited(
                                    _executePlanWithAgent(
                                      sessionId: current.id,
                                    ),
                                  )
                                : null,
                            onRevertFile:
                                isAssistant &&
                                    !runner.isSessionRunning(current.id) &&
                                    m.afterVersionId != null &&
                                    // 中断轮不随对话回退：仅版本面板可恢复。
                                    !m.isInterrupted
                                ? (path) => _revertSingleFileInMessage(
                                    sessionId: current.id,
                                    messageId: m.id,
                                    versionId: m.afterVersionId!,
                                    relativePath: path,
                                    isLastFileInTurn:
                                        m.files
                                            .where(
                                              (e) => !e.endsWith('.DS_Store'),
                                            )
                                            .length ==
                                        1,
                                  )
                                : null,
                            // H11 Working Set Keep：保留=确认本轮该文件改动（标记
                            // 持久化），与逐文件 Undo 配对；仅带版本节点的助手轮展示。
                            onKeepFile: isAssistant && m.afterVersionId != null
                                ? (path) => _keepWorkingSetFile(
                                    sessionId: current.id,
                                    messageId: m.id,
                                    relativePath: path,
                                  )
                                : null,
                            // 断点续跑：中断轮「继续」入口——运行中禁用；仅末条 assistant 且
                            // 会话挂有未收尾检查点时展示（见 _resumeChatFromInterruption）。
                            onResumeRun:
                                isAssistant &&
                                    m.isInterrupted &&
                                    index == current.messages.length - 1 &&
                                    !runner.isSessionRunning(current.id) &&
                                    runner.canResumeSession(current.id)
                                ? () => unawaited(
                                    _resumeChatFromInterruption(
                                      sessionId: current.id,
                                    ),
                                  )
                                : null,
                            // 失败重试：末条 assistant + 失败类 stopReason（成功/
                            // 中断/被拒除外）+ 会话空闲 + 前一条为 user（可重发）。
                            // 中断轮已有「继续」入口，不走重试。
                            onRetryTurn:
                                isAssistant &&
                                    !m.isInterrupted &&
                                    isRetryableStopReason(m.stopReason) &&
                                    index == current.messages.length - 1 &&
                                    !runner.isSessionRunning(current.id) &&
                                    index >= 1 &&
                                    // 向前跳过被保留的失败轮（contextExcluded）
                                    // 找本轮提问：连续重试时末条失败轮的前一条
                                    // 可能是上一轮失败轮，直接判 [index-1]
                                    // 会让第二次重试没有按钮。
                                    current.messages
                                            .sublist(0, index)
                                            .reversed
                                            .firstWhere(
                                              (x) => !x.contextExcluded,
                                              orElse: () => m,
                                            )
                                            .role ==
                                        'user'
                                ? () => unawaited(
                                    _retryFailedTurn(
                                      sessionId: current.id,
                                      messageId: m.id,
                                    ),
                                  )
                                : null,
                            // 失败详情复制：同失败判定，不要求末条/前一条
                            // （历史失败轮也可复制排查）。
                            onCopyFailure:
                                isAssistant &&
                                    !m.isInterrupted &&
                                    isRetryableStopReason(m.stopReason) &&
                                    !runner.isSessionRunning(current.id)
                                ? () => unawaited(
                                    _copyFailureDetails(
                                      sessionId: current.id,
                                      message: m,
                                    ),
                                  )
                                : null,
                            // R20-F2：编辑重发（user 气泡）——运行中禁用；
                            // 截断本条及之后对话、文本回填输入框（见 _editResendFrom）。
                            onEditResend:
                                m.role == 'user' &&
                                    !runner.isSessionRunning(current.id)
                                ? () => _editResendFrom(
                                    sessionId: current.id,
                                    messageId: m.id,
                                  )
                                : null,
                            // H13 命令块 Rerun：会话空闲时回灌对话发送链重跑该命令。
                            onRerunCommand:
                                isAssistant &&
                                    !runner.isSessionRunning(current.id)
                                ? (command) => unawaited(
                                    _rerunChatCommand(
                                      sessionId: current.id,
                                      command: command,
                                    ),
                                  )
                                : null,
                            // 「在终端打开」：打开底部终端并预填命令（不自动执行，
                            // 回车仍走终端同一策略门）。
                            onOpenCommandInTerminal: (command) =>
                                _openCommandInTerminal(command),
                          ),
                        );
                      },
                    ),
                  ),
                  // 上翻历史时浮出「回到底部」：自动滚底被抑制后的手动出口。
                  Positioned(
                    right: 18,
                    bottom: 12,
                    child: ChatJumpToBottomButton(
                      visible: _showJumpToBottom,
                      onTap: _jumpToChatBottom,
                    ),
                  ),
                  // 用户消息导航器（Trae user-message-navigator 圆点轨道）：
                  // 右侧圆点对应各条用户提问，点击跳转定位（复用检索命中的
                  // 扩窗+滚动+高亮），悬浮显示提问预览。提问不足 3 条隐藏。
                  if (userDots.length >= 3)
                    Positioned(
                      right: 12,
                      top: 0,
                      bottom: 0,
                      child: Center(
                        child: ChatMessageNavigator(
                          dots: userDots,
                          onJump: _locateChatMessage,
                        ),
                      ),
                    ),
                ],
              ),
      ),
    ];
  }
}

/// 发送/停止键的当前角色（纯函数，测试可见）：在途且 interrupt 模式→
/// 停止；在途但 queue 模式→排队发送（仍是 send 动作，只是入队）；否则有
/// 项目→发送；都无→禁用。与按钮渲染同源，避免图标/回调/颜色三处各判一次。
enum ComposerSendAction { stop, send, disabled }

ComposerSendAction composerSendActionForTest({
  required bool sessionRunning,
  required bool hasProject,
  required bool interruptMode,
}) => (sessionRunning && interruptMode)
    ? ComposerSendAction.stop
    : (hasProject ? ComposerSendAction.send : ComposerSendAction.disabled);

/// 发送/停止键的悬浮说明（纯函数，测试可见）：窄面板会隐藏 hint 行，
/// 按钮自身要说明点下去会发生什么。
String composerSendTooltipForTest({
  required bool sessionRunning,
  required bool hasProject,
  required bool interruptMode,
}) {
  if (sessionRunning && interruptMode) return '停止本轮（排队中的追问保留）';
  if (sessionRunning) return '排队发送（本轮结束后发出）';
  if (!hasProject) return '先打开项目再对话';
  return '发送（运行中则排队）';
}

/// 回到底部入口的显示阈值：「下一条」跳转与审批卡滚底都用 600px 判断
/// 用户是否在底部附近，这里同口径——超过即视为已上翻历史。
const double jumpToBottomThreshold = 600;

/// 是否显示「回到底部」：内容可滚（maxScrollExtent>0）且距底超过阈值。
bool showJumpToBottomForTest(double maxScrollExtent, double pixels) =>
    maxScrollExtent > 0 && (maxScrollExtent - pixels) > jumpToBottomThreshold;

/// 新消息到达时是否滚到底：用户自己刚发的（force）恒滚——否则上翻状态下
/// 新气泡落在视野外，界面停在旧内容，用户读到的是"发送没反应"；非自己
/// 触发的新消息沿用 600px 上翻保护，不打断阅读。
bool shouldScrollChatToBottomForTest(
  double maxScrollExtent,
  double pixels, {
  bool force = false,
}) => force || (maxScrollExtent - pixels) <= jumpToBottomThreshold;

/// 运行中进度行（详细版）的阶段文案：阶段名 + 阶段已用时长 + 本轮总时长
/// 与工具次数。阶段判定优先级与 AgentRunner 的写入点一一对应（重试 > 在途
/// 工具/子 Agent > 正文流 > 思考流 > 已活动等下一步 > 轮首等模型），UI 不
/// 自己推断"现在在干什么"——此前长任务只露「已思考 · N 行」，用户看到的是
/// 一个不动的行，无法区分"在等模型""在执行工具"还是"卡住了"。
String runProgressLabelForTest({
  required bool retrying,
  required String? tool,
  required int subAgentCount,
  required bool hasReasoning,
  required bool hasContent,
  required int toolCalls,
  required int phaseMs,
  required int turnMs,
  bool commandActivity = false,
  int retryAttempt = 0,
}) {
  final String phase;
  final toolText = (tool ?? '').trim();
  if (retrying) {
    // 带次数：流中断自动重试此前全程静默，用户只看到"卡住后突然失败"，
    // 以为根本没重试。第几次必须露出来。
    phase = retryAttempt > 0 ? '模型响应失败 · 第 $retryAttempt 次重试' : '模型响应失败 · 重试中';
  } else if (subAgentCount > 0 &&
      (toolText.isEmpty || toolText.startsWith('子 Agent'))) {
    // 子 Agent 卡另在主列表显示任务名，这里只报数量，避免两行说同一件事。
    phase = subAgentCount == 1
        ? '子 Agent 运行中'
        : '子 Agent 并行运行 $subAgentCount 个';
  } else if (toolText.isNotEmpty) {
    phase = '执行工具：${runProgressToolLabelForTest(toolText)}';
  } else if (hasContent) {
    phase = '正在输出回答';
  } else if (hasReasoning) {
    phase = '模型思考中';
  } else if (toolCalls > 0 || commandActivity) {
    // 命令也算"已有活动"：执行过命令后在等模型下一步，此前这条分支只看
    // 工具计数桶，纯 run_command 轮次会误报「正在请求模型」。
    phase = '正在等待模型下一步';
  } else {
    phase = '正在请求模型';
  }
  final buf = StringBuffer(phase);
  if (phaseMs > 0) buf.write(' · ${formatDuration(phaseMs)}');
  final tail = <String>[];
  if (turnMs > 0) tail.add('本轮 ${formatDuration(turnMs)}');
  if (toolCalls > 0) tail.add('工具 $toolCalls 次');
  if (tail.isNotEmpty) buf.write('（${tail.join(' · ')}）');
  return buf.toString();
}

/// 在途工具文案缩写：`xxx：yyy`（子 Agent/审查类）只留冒号前的类目，
/// 超长截断——进度行是单行省略样式，长任务名由子 Agent 卡承担。
String runProgressToolLabelForTest(String tool) {
  final cut = tool.indexOf('：');
  final base = cut > 0 ? tool.substring(0, cut) : tool;
  if (base.length <= 24) return base;
  return '${base.substring(0, 24)}…';
}

/// 聊天区的「回到底部」浮钮：用户上翻后自动滚底被抑制（不打断阅读），
/// 此前没有任何回到最新的入口，只能一直手滚。浮在列表右下角，点击平滑
/// 滚到底；自身按 ValueListenable 局部重建，滚动不牵动整个面板。
class ChatJumpToBottomButton extends StatelessWidget {
  const ChatJumpToBottomButton({
    super.key,
    required this.visible,
    required this.onTap,
  });

  final ValueNotifier<bool> visible;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return ValueListenableBuilder<bool>(
      valueListenable: visible,
      builder: (context, show, _) {
        return IgnorePointer(
          ignoring: !show,
          child: AnimatedOpacity(
            key: const ValueKey('chatJumpToBottom'),
            opacity: show ? 1 : 0,
            duration: const Duration(milliseconds: 160),
            curve: Curves.easeOutCubic,
            child: Material(
              color: colors.panelElevated,
              shape: CircleBorder(side: BorderSide(color: colors.border)),
              elevation: 4,
              shadowColor: colors.shadow,
              child: InkWell(
                customBorder: const CircleBorder(),
                onTap: onTap,
                child: Tooltip(
                  message: '回到底部',
                  child: Padding(
                    padding: const EdgeInsets.all(7),
                    child: Icon(
                      Icons.arrow_downward_rounded,
                      size: 15,
                      color: colors.textSecondary,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 均匀抽样（首尾必留）：超过 [cap] 条时等间隔取样，防长会话轨道溢出。
List<T> sampleEvenlyForTest<T>(List<T> items, int cap) {
  if (cap <= 0) return const [];
  if (items.length <= cap) return items;
  final out = <T>[];
  final step = (items.length - 1) / (cap - 1);
  var last = -1;
  for (var i = 0; i < cap; i++) {
    final idx = (step * i).round();
    if (idx == last) continue;
    last = idx;
    out.add(items[idx]);
  }
  return out;
}

/// 导航器圆点数据源：会话内的用户消息（封顶 40 条，均匀抽样）。
List<({String id, String text})> userMessageDotsForTest(
  List<ChatMessage> messages, {
  int cap = 40,
}) {
  final users = <ChatMessage>[
    for (final m in messages)
      if (m.role == 'user') m,
  ];
  return <({String id, String text})>[
    for (final m in sampleEvenlyForTest(users, cap)) (id: m.id, text: m.text),
  ];
}

/// 导航器圆点悬浮预览：提问单行化并截到 60 rune。
String navigatorDotPreviewForTest(String text) {
  final line = text.trim().replaceAll(RegExp(r'\s+'), ' ').trim();
  if (line.isEmpty) return '（空消息）';
  return line.runes.length <= 60 ? line : '${clipRunes(line, 60)}…';
}

/// 用户消息导航器（Trae user-message-navigator 圆点轨道）：圆点对应
/// 当前会话的用户提问，点击跳转定位，悬浮 Tooltip 显示提问预览。
/// 提问过多时按可用高度均匀抽样（[_slotHeight] 为单点占位高）。
class ChatMessageNavigator extends StatelessWidget {
  const ChatMessageNavigator({
    super.key,
    required this.dots,
    required this.onJump,
  });

  final List<({String id, String text})> dots;
  final ValueChanged<String> onJump;

  /// 单点占位高（5px 点 + 上下 3.5 padding）：高度封顶抽样依据。
  static const double _slotHeight = 12;

  /// 少于该数量不渲染（轨道太短没有导航价值）。
  static const int minDots = 3;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final capByHeight = (constraints.maxHeight / _slotHeight).floor();
        final visible = sampleEvenlyForTest(dots, capByHeight);
        if (visible.length < minDots) return const SizedBox.shrink();
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final d in visible)
              Tooltip(
                message: navigatorDotPreviewForTest(d.text),
                preferBelow: false,
                waitDuration: const Duration(milliseconds: 250),
                child: MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: GestureDetector(
                    onTap: () => onJump(d.id),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        vertical: 3.5,
                        horizontal: 4,
                      ),
                      child: Container(
                        key: ValueKey('navDot-${d.id}'),
                        width: 5,
                        height: 5,
                        decoration: BoxDecoration(
                          color: colors.textMuted.withValues(alpha: 0.5),
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// UI-1：prompt starters 支撑件——草稿回填（不自动发送；光标落位 + 聚焦，
/// 与 _editResendFrom/计划执行回填同口径）与快捷任务 chip。
extension _AiPanelStarterExt on _AiPanelState {
  /// 把快捷任务文本回填输入框并聚焦。仅置控制器不发消息：
  /// 用户可改完再发（_sendMessage 对无会话会自动 newChat）。
  /// 新建对话：先清空当前草稿并聚焦输入框，让点击有明确的"已经切到
  /// 另一个空白对话"的反馈；随后真正新建会话（不再因当前是空会话就
  /// 静默 return —— 那样点了看起来完全没反应）。
  void _startNewChat() {
    _controller.clear();
    _focusNode.requestFocus();
    unawaited(ChatScope.of(context).newChat());
  }

  void _fillComposerDraft(String text) {
    _controller.text = text;
    _controller.selection = TextSelection.collapsed(offset: text.length);
    _focusNode.requestFocus();
  }
}

/// 空态建议卡（替代原来的胶囊 chip）：左图标方块 + 主文案 + 一句说明，
/// 2×2 排布。胶囊在窄面板里横排会挤成一条条小药丸，识别度差；卡片式
/// 与 Trae / Cursor 的口径一致（左图标、右两行、整卡可点）。
class _ChatStarterChip extends StatefulWidget {
  const _ChatStarterChip({
    required this.icon,
    required this.label,
    required this.colors,
    required this.onTap,
    this.hint,
  });

  final IconData icon;
  final String label;
  final String? hint;
  final IdeColors colors;
  final VoidCallback onTap;

  @override
  State<_ChatStarterChip> createState() => _ChatStarterChipState();
}

class _ChatStarterChipState extends State<_ChatStarterChip> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final colors = widget.colors;
    final fg = _hover ? colors.accent : colors.textPrimary;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: Semantics(
        button: true,
        label: widget.hint == null
            ? widget.label
            : '${widget.label}，${widget.hint}',
        onTap: widget.onTap,
        child: GestureDetector(
          excludeFromSemantics: true,
          onTap: widget.onTap,
          child: Container(
            // 撑满父级：空态按单列整宽排布，窄面板也不截断主文案。
            padding: const EdgeInsets.fromLTRB(10, 8, 9, 8),
            decoration: BoxDecoration(
              color: _hover ? colors.accentSoft : colors.panelElevated,
              borderRadius: BorderRadius.circular(9),
              border: Border.all(
                color: _hover
                    ? colors.accent.withValues(alpha: 0.55)
                    : colors.border,
              ),
            ),
            child: Row(
              children: [
                Container(
                  width: 26,
                  height: 26,
                  decoration: BoxDecoration(
                    color: _hover
                        ? colors.accent.withValues(alpha: 0.16)
                        : colors.panelHover,
                    borderRadius: BorderRadius.circular(7),
                  ),
                  child: Icon(
                    widget.icon,
                    size: 14,
                    color: _hover ? colors.accent : colors.textSecondary,
                  ),
                ),
                const SizedBox(width: 9),
                // 主文案优先（3:2）：面板 300 宽时 hint 只占 ~80px，
                // 主文案不会被挤成「找出可能的 bug ...」。
                Expanded(
                  flex: 3,
                  child: Text(
                    widget.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: fg,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
                if (widget.hint != null) ...[
                  const SizedBox(width: 8),
                  Flexible(
                    flex: 2,
                    child: Text(
                      widget.hint!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.right,
                      style: TextStyle(color: colors.textMuted, fontSize: 10.5),
                    ),
                  ),
                ],
                const SizedBox(width: 6),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 14,
                  color: _hover ? colors.accent : colors.borderStrong,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

extension _AiPanelBuildComposerExt on _AiPanelState {
  Widget _composerArea({
    required BuildContext context,
    required IdeColors colors,
    required AppStrings t,
    required AgentRunner runner,
    required ChatSession? current,
    required AiProviderConfig? provider,
    required AiModelOption? model,
    required bool hasProject,
    required bool canCompose,
    required String? rootPath,
  }) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
      // T-QUEUE：排队条在输入框外上方（与输入框边框分离，视觉独立）；
      // LayerLink 目标保持 CompositedTransformTarget，提示气泡仍跟随。
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          QueuedMessagesStrip(runner: runner, sessionId: current?.id ?? ''),
          // 任务卡独立于输入边框，默认只占一行进度；展开后仍限高滚动。
          ConversationTaskCard(model: _conversationTasks),
          // @ 提及候选弹层（Trae @ 文件引用口径）：composer 上方弹出，
          // ↑↓/Enter/Tab/Esc 键盘处理见 _mentionKeyEvent。
          if (_mention case final _MentionUiState mention)
            ChatMentionPopup(
              candidates: mention.candidates,
              selected: mention.selected,
              onPick: (i) => _applyMentionCandidate(mention.candidates[i]),
            ),
          CompositedTransformTarget(
            link: _noProjectTipLink,
            child: Container(
              key: _composerKey,
              decoration: BoxDecoration(
                color: colors.inputFill,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: _draggingComposer
                      ? colors.accent
                      : colors.borderStrong,
                ),
              ),
              // 右侧 12（原 8）：发送按钮距面板右缘留出边界距离，不再贴边。
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_images.isNotEmpty) ...[
                    SizedBox(
                      height: 64,
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
                        itemCount: _images.length,
                        separatorBuilder: (_, _) => const SizedBox(width: 8),
                        itemBuilder: (context, i) {
                          final img = _images[i];
                          return Stack(
                            clipBehavior: Clip.none,
                            children: [
                              ClipRRect(
                                borderRadius: BorderRadius.circular(8),
                                child: Image.memory(
                                  img.bytes,
                                  width: 64,
                                  height: 64,
                                  fit: BoxFit.cover,
                                ),
                              ),
                              Positioned(
                                top: -6,
                                right: -6,
                                child: Semantics(
                                  label: '移除图片',
                                  button: true,
                                  child: InkWell(
                                    onTap: () => panelSetState(
                                      () => _images.removeAt(i),
                                    ),
                                    child: Container(
                                      decoration: BoxDecoration(
                                        color: colors.panel,
                                        shape: BoxShape.circle,
                                        border: Border.all(
                                          color: colors.border,
                                        ),
                                      ),
                                      padding: const EdgeInsets.all(2),
                                      child: Icon(
                                        Icons.close_rounded,
                                        size: 12,
                                        color: colors.textMuted,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          );
                        },
                      ),
                    ),
                    const SizedBox(height: 8),
                  ],
                  if (_attachments.isNotEmpty) ...[
                    // 横向一行（原来 Wrap 换行 + 120px 限高内滚）：多个附件/
                    // 选区时不再把输入区顶高，滚轮竖向即横向滚、可按住拖。
                    _ComposerChipStrip(
                      children: [
                        for (var i = 0; i < _attachments.length; i++)
                          _ComposerAttachmentChip(
                            attachment: _attachments[i],
                            sizeLabel: _attachments[i].sizeBytes == null
                                ? null
                                : _formatBytes(_attachments[i].sizeBytes!),
                            onRemove: () =>
                                panelSetState(() => _attachments.removeAt(i)),
                          ),
                      ],
                    ),
                    const SizedBox(height: 8),
                  ],
                  Focus(
                    onKeyEvent: (node, event) {
                      if (event is! KeyDownEvent) {
                        return KeyEventResult.ignored;
                      }
                      // @ 提及弹层打开时键盘先归弹层：↑↓ 选择、
                      // Enter/Tab 确认、Esc 关闭；Enter 被弹层消费
                      // 后不再落到 TextField 换行/⌘Enter 发送。
                      if (_mention != null) {
                        final result = _mentionKeyEvent(event.logicalKey);
                        if (result != KeyEventResult.ignored) {
                          return result;
                        }
                      }
                      // ⌘/Ctrl+Enter 发送：直接在 onKeyEvent 读修饰键判定，
                      // 不再挂外层 Shortcuts（此前 shortcuts 与本 onKeyEvent
                      // 双路径各触发一次发送，导致同一条消息被二次入队）。
                      final isSendEvent =
                          event.logicalKey == LogicalKeyboardKey.enter &&
                          (HardwareKeyboard.instance.isMetaPressed ||
                              HardwareKeyboard.instance.isControlPressed);
                      if (isSendEvent && hasProject) {
                        _primaryComposerAction();
                        return KeyEventResult.handled;
                      }
                      // F11：Cmd/Ctrl+V 不再整段拦截——文本粘贴
                      // 交还 TextField 原生通道（撤销栈/IME 粒度
                      // 完整）。仅当剪贴板"无文本"（大概率是图
                      // 片）时走图片附件兜底：原生粘贴对无文本
                      // 剪贴板无动作，图片路径并行异步处理。
                      final isPaste =
                          event.logicalKey == LogicalKeyboardKey.keyV &&
                          (HardwareKeyboard.instance.isMetaPressed ||
                              HardwareKeyboard.instance.isControlPressed);
                      // 粘图兜底只把图片灌进 _images 桶、不触发发送，与发送
                      // 能力无关：门禁只看 hasProject，运行中粘图同样入桶
                      // （此前被 canCompose 的 !activeLocked 挡死）。
                      if (isPaste && hasProject) {
                        _pastePathArmed = true;
                        _pastePathArmedAt = DateTime.now();
                        _pasteImageIfClipboardHasNoText();
                      }
                      return KeyEventResult.ignored;
                    },
                    child: Tooltip(
                      // D10：详细说明移入 tooltip——hint 精简为一句，
                      // 不再占满三行输入框；悬停输入框可查看完整用法。
                      message: t.composerHintDetail,
                      waitDuration: const Duration(milliseconds: 500),
                      child: TextField(
                        controller: _controller,
                        focusNode: _focusNode,
                        inputFormatters: [_pastePathFormatter],
                        // D3：会话运行中只禁发送不禁输入——输入框保持可打字/
                        // 可选择（复制草稿），发送键由 canCompose 单独禁用。
                        // 未打开项目时维持 readOnly 形态：onTap 在输入框上方
                        // 弹提示气泡，而不是死灰一片（disabled 吃掉手势）。
                        enableInteractiveSelection: hasProject,
                        readOnly: !hasProject,
                        showCursor: hasProject,
                        onTap: hasProject
                            ? null
                            : () {
                                _focusNode.unfocus();
                                _showNoProjectTip();
                              },
                        // 保留两行初始高度，避免输入框视觉上过于扁平；
                        // 输入变长后最多扩展到三行。
                        maxLines: 3,
                        minLines: 2,
                        style: TextStyle(
                          color: hasProject
                              ? colors.textPrimary
                              : colors.textMuted,
                          fontSize: 12,
                          height: 1.4,
                        ),
                        cursorColor: colors.accent,
                        decoration: InputDecoration(
                          isDense: true,
                          border: InputBorder.none,
                          hintText: hasProject
                              ? t.composerHint
                              : t.projectRequiredHint,
                          hintStyle: TextStyle(
                            color: colors.textMuted,
                            fontSize: 12,
                          ),
                          // 自动审批只作为状态入口展示；具体配置统一在
                          // Agent 设置中维护。
                          suffixIconConstraints: const BoxConstraints(
                            minWidth: 34,
                            minHeight: 34,
                          ),
                          suffixIcon: _AutoApproveStatus(
                            onTap: widget.onOpenSettings,
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  // 录音中显眼提示条：红点 + mm:ss 计时 + 操作说明——此前仅
                  // 麦克风旁小小计时，用户感知不到"正在录音"（反馈 #1）。
                  if (_voiceDictation.recording)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: colors.statusError.withValues(alpha: 0.10),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: colors.statusError.withValues(alpha: 0.35),
                          ),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.fiber_manual_record_rounded,
                              size: 10,
                              color: colors.statusError,
                            ),
                            const SizedBox(width: 6),
                            ValueListenableBuilder<int>(
                              valueListenable: _voiceElapsedTick,
                              builder: (context, _, _) => Text(
                                '录音中 ${_formatVoiceElapsed(_voiceElapsed!)}',
                                style: TextStyle(
                                  color: colors.statusError,
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            const Spacer(),
                            Text(
                              '再点麦克风停止并转写',
                              style: TextStyle(
                                color: colors.textMuted,
                                fontSize: 10.5,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  // 操作行自适应：窄面板（AI 面板最窄约 236px）时设置 chip 收为
                  // 纯图标、hint 让位（信息性文案），保证「增强/设置/语音/
                  // 发送」永远不 RenderFlex 溢出（E1 同款窄面板口径）。
                  LayoutBuilder(
                    builder: (context, constraints) {
                      final narrow = constraints.maxWidth < 420;
                      // T-QUEUE：在途区分两种交互——interrupt 模式点按钮是停止
                      // 当前轮；queue（默认）模式点按钮是把消息入队（仍走发送
                      // 链路），不打断正在进行的回合。此前在途一律映射为停止，
                      // 排队模式也被异常打断。
                      final inTransit =
                          current != null &&
                          runner.isSessionRunning(current.id);
                      final activeId = current?.id ?? '';
                      // 在途且输入区无待发送内容 → 停止键；有内容 → 发送/排队。
                      // 不再读 chat.queueMode 分流（Trae 口径）。判定放在下面
                      // 主按钮的 ListenableBuilder 里算——它要跟着输入框文本变。
                      return Row(
                        children: [
                          // B12：Prompt 一键增强（Cline Enhance Prompt 口径）——
                          // 草稿+AGENTS.md 摘要发当前模型改写替换草稿，可一键撤销；
                          // 空草稿/增强中禁用；不带任何工具（纯文本改写）。
                          // T-ROUND-CFG：执行中也允许——优化的是输入框里的草稿
                          // （排队/下一次发送的那条），与在途轮无关；改写请求走
                          // 独立 client 与独立 sessionId，不并入本轮对话。
                          // ListenableBuilder 跟随输入框文本实时刷新启用态。
                          ListenableBuilder(
                            listenable: _controller,
                            builder: (context, _) {
                              final enhanceEnabled =
                                  !_enhancing &&
                                  _controller.text.trim().isNotEmpty &&
                                  provider != null &&
                                  model != null;
                              return Opacity(
                                opacity: enhanceEnabled ? 1 : 0.38,
                                child: Material(
                                  color: Colors.transparent,
                                  borderRadius: BorderRadius.circular(10),
                                  child: Semantics(
                                    label: '优化提示词',
                                    button: true,
                                    child: InkWell(
                                      borderRadius: BorderRadius.circular(10),
                                      onTap: enhanceEnabled
                                          ? () => unawaited(
                                              _enhancePrompt(
                                                runner: runner,
                                                provider: provider,
                                                model: model,
                                                rootPath: rootPath,
                                              ),
                                            )
                                          : null,
                                      child: Container(
                                        width: 34,
                                        height: 34,
                                        decoration: BoxDecoration(
                                          color: enhanceEnabled
                                              ? colors.accentSoft
                                              : colors.panelHover,
                                          borderRadius: BorderRadius.circular(
                                            10,
                                          ),
                                        ),
                                        child: _enhancing
                                            ? Padding(
                                                padding: const EdgeInsets.all(
                                                  9,
                                                ),
                                                child:
                                                    CircularProgressIndicator(
                                                      strokeWidth: 2,
                                                      color: colors.accent,
                                                    ),
                                              )
                                            : Icon(
                                                Icons.auto_awesome_rounded,
                                                size: 17,
                                                color: enhanceEnabled
                                                    ? colors.accent
                                                    : colors.textMuted,
                                              ),
                                      ),
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                          // B12：撤销增强——增强成功后短暂入口，一键还原原草稿。
                          if (_undoDraft != null) ...[
                            const SizedBox(width: 6),
                            _ComposerUndoChip(
                              onUndo: _undoEnhancePrompt,
                              compact: narrow,
                            ),
                          ],
                          const SizedBox(width: 6),
                          // 对话设置弹窗：模式/模型/模板收进一个弹窗，输入行只留
                          // 一个设置按钮。模板入口从输入行独立 chip 收回本弹窗
                          // （2026-12-03），不再占用操作行横向空间。
                          // 执行中也保持可点：模式/模型只作用于排队下一轮，
                          // 在途轮用自己入轮时的配置（不再随 canCompose 禁用）。
                          _ComposerSettingsChip(
                            runner: runner,
                            provider: provider,
                            model: model,
                            compact: narrow,
                            sessionId: current?.id ?? '',
                            onOpenSettings: widget.onOpenSettings,
                            onPickTemplate: (tpl) {
                              final cur = _controller.text;
                              _controller.text = tpl.render(cur);
                              _controller.selection = TextSelection.collapsed(
                                offset: _controller.text.length,
                              );
                              _focusNode.requestFocus();
                            },
                          ),
                          const SizedBox(width: 8),
                          // hint 为信息性文案：窄宽时让位，保按钮行不溢出。
                          if (!narrow)
                            Flexible(
                              child: Text(
                                _sendHint,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: colors.textMuted,
                                  fontSize: 11,
                                ),
                              ),
                            ),
                          // 规则2 #1：语音听写入口（whisper CLI 转写）。
                          // 2026-12-01 状态反馈补齐：录音中显示计时 + 明确取消钮
                          // （丢弃不转写），转写中显示"转写中…"；未打开项目/运行中
                          // 不可用，转写中禁用切换（防并发转写）。
                          if (_voiceDictation.recording) ...[
                            ValueListenableBuilder<int>(
                              valueListenable: _voiceElapsedTick,
                              builder: (context, _, _) => Text(
                                _formatVoiceElapsed(_voiceElapsed!),
                                style: TextStyle(
                                  color: colors.statusError,
                                  fontSize: 11,
                                  fontFeatures: const [],
                                ),
                              ),
                            ),
                            const SizedBox(width: 2),
                            Tooltip(
                              message: '取消语音输入（不转写）',
                              waitDuration: const Duration(milliseconds: 500),
                              child: InkWell(
                                onTap: _cancelVoiceInput,
                                borderRadius: BorderRadius.circular(8),
                                child: Padding(
                                  padding: const EdgeInsets.all(3),
                                  child: Icon(
                                    Icons.close_rounded,
                                    size: 15,
                                    color: colors.statusError,
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 4),
                          ],
                          if (_voiceDictation.transcribing) ...[
                            SizedBox(
                              width: 12,
                              height: 12,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: colors.accent,
                              ),
                            ),
                            const SizedBox(width: 4),
                            Text(
                              '转写中…',
                              style: TextStyle(
                                color: colors.textMuted,
                                fontSize: 11,
                              ),
                            ),
                            const SizedBox(width: 4),
                          ],
                          Tooltip(
                            message: _voiceDictation.recording
                                ? '停止并转写'
                                : (_voiceDictation.transcribing
                                      ? '正在转写…'
                                      : (_whisperAvailable == false
                                            ? '本机未安装 whisper CLI，语音听写不可用'
                                            : '语音听写（本机 whisper CLI）')),
                            waitDuration: const Duration(milliseconds: 500),
                            child: Opacity(
                              // 本机未装 whisper：麦克风键置灰——入口保持可见但状态
                              // 诚实，点击给安装引导（见 _toggleVoiceInput 前置检查）。
                              opacity: _voiceDictation.recording
                                  ? 1
                                  : (_voiceDictation.transcribing
                                        ? 0.72
                                        : (_whisperAvailable == false
                                              ? 0.38
                                              : 0.72)),
                              child: Semantics(
                                button: true,
                                label: _voiceDictation.recording
                                    ? '停止录音'
                                    : '语音输入',
                                child: Material(
                                  color: Colors.transparent,
                                  borderRadius: BorderRadius.circular(10),
                                  child: InkWell(
                                    onTap:
                                        (canCompose &&
                                            hasProject &&
                                            !_voiceDictation.transcribing)
                                        ? _toggleVoiceInput
                                        : null,
                                    borderRadius: BorderRadius.circular(10),
                                    child: Container(
                                      width: 34,
                                      height: 34,
                                      decoration: BoxDecoration(
                                        color: _voiceDictation.recording
                                            ? colors.statusError
                                            : colors.panelHover,
                                        borderRadius: BorderRadius.circular(10),
                                      ),
                                      child: Icon(
                                        _voiceDictation.recording
                                            ? Icons.stop_rounded
                                            : Icons.mic_none_rounded,
                                        size: 18,
                                        color: _voiceDictation.recording
                                            ? colors.textPrimary
                                            : colors.textSecondary,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                          // 发送/停止键固定操作行最右：Spacer 吸收剩余宽度，与
                          // 左侧增强/设置/语音辅助按钮分组（窄面板 Spacer 可收缩
                          // 为 0，不挤压按钮、不 RenderFlex 溢出）。
                          const Spacer(),
                          const SizedBox(width: 6),
                          // R5-01：发送/停止键只看当前对话是否在途；在途显示停止，
                          // 空闲对话可并行发送；无选中对话时退化为全局 running。
                          // 必须跟随输入框文本重建：外层只跟 runner/面板状态走，
                          // 文本变化不会触发这段 build，真机上在途打完字按钮还停在
                          // "停止"，一点就中断本轮——排队追问永远排不上去。
                          ListenableBuilder(
                            listenable: _controller,
                            builder: (context, _) {
                              final stopNow = inTransit && !_composerHasContent;
                              return Opacity(
                                opacity:
                                    (canCompose || inTransit || runner.running)
                                    ? 1
                                    : 0.38,
                                // 窄面板会隐藏 hint 行，按钮自身必须有说明：
                                // interrupt 在途=停止；queue 在途=排队发送。
                                child: Tooltip(
                                  message: composerSendTooltipForTest(
                                    sessionRunning: inTransit,
                                    hasProject: hasProject,
                                    interruptMode: stopNow,
                                  ),
                                  child: Semantics(
                                    button: true,
                                    label: stopNow ? '停止本轮' : '发送',
                                    child: Material(
                                      color: stopNow
                                          ? colors.panelHover
                                          : (canCompose
                                                ? colors.accent
                                                : colors.panelHover),
                                      borderRadius: BorderRadius.circular(10),
                                      child: InkWell(
                                        // Trae 口径：在途且输入区为空 → 停止当前轮
                                        //（排队追问保留）；有内容 → 发送/按排队规则
                                        // 入队，不再按 queue/interrupt 模式分流。
                                        onTap: stopNow
                                            ? () => runner.requestCancel(
                                                sessionId: activeId,
                                                keepQueue: true,
                                              )
                                            : (hasProject
                                                  ? _primaryComposerAction
                                                  : null),
                                        borderRadius: BorderRadius.circular(10),
                                        child: SizedBox(
                                          width: 34,
                                          height: 34,
                                          child: Icon(
                                            stopNow
                                                ? Icons.stop_rounded
                                                : Icons.arrow_upward_rounded,
                                            size: 18,
                                            color: stopNow
                                                ? colors.textPrimary
                                                : (canCompose
                                                      ? colors.sendIcon
                                                      : colors.textMuted),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                        ],
                      );
                    },
                  ),
                ],
              ),
            ),
          ),
          // T-QUEUE：Column 收尾（排队条 + 原 CompositedTransformTarget 容器）。
        ],
      ),
    );
  }
}

/// H17 大会话分片恢复（VS Code 1.143 长聊天分片恢复同类能力）常量与列表。
/// 长会话（消息数 > [chatHistoryShardThreshold]）首帧只渲染最近
/// [chatHistoryShardInitialWindow] 条，列表顶部给「加载更早」入口，
/// 点按按 [chatHistoryShardStep] 扩窗；短会话不分片，渲染行为与全量
/// 列表一致。ListView 本就惰性构建可见项，分片进一步保证 itemBuilder
/// 对窗口之外的绝对下标不可达（首帧构建/Markdown 解析工作量有界）。
/// 公开（测试可见）：widget 测试直接构造，断言初始渲染条数有界。
const int chatHistoryShardThreshold = 200;
const int chatHistoryShardInitialWindow = 60;
const int chatHistoryShardStep = 120;

/// 取对话流选区宿主（`SelectionArea` 的 key → `SelectableRegionState`）。
/// SelectionArea 的 selectableRegion 读不到时是空断言（首帧前/已拆毁），
/// 这里统一兜成 null，快捷键与菜单都不至于崩。
SelectableRegionState? chatSelectionRegionOf(
  GlobalKey<SelectionAreaState> key,
) {
  final area = key.currentState;
  if (area == null) return null;
  try {
    return area.selectableRegion;
  } catch (_) {
    return null;
  }
}

/// 对话流当前是否有非空选区。SelectableRegion 把选区状态压进
/// textEditingValue（有选区时 selection 非 collapsed），这是它对外唯一能读到的
/// 选区信号。
bool chatSelectionIsNotEmpty(SelectableRegionState region) {
  // ignore: deprecated_member_use, SelectableRegion 只保留这个兼容入口读选区
  final sel = region.textEditingValue.selection;
  return sel.isValid && !sel.isCollapsed;
}

/// 把对话流当前选区复制进剪贴板——⌘C/Ctrl+C 与右键菜单「复制」共用这一个入口，
/// 保证快捷键和菜单复制的是同一段文字。
///
/// 返回是否真的发出复制：宿主没挂载/没有选区时返回 false（调用方可据此把按键
/// 让给别人；对话流的 ⌘C 绑定只在本子树有焦点时生效，不会截走输入框的复制）。
bool copyChatSelectionOf(GlobalKey<SelectionAreaState> key) {
  final region = chatSelectionRegionOf(key);
  if (region == null || !chatSelectionIsNotEmpty(region)) return false;
  final focusContext = FocusManager.instance.primaryFocus?.context;
  final focusedHere =
      focusContext != null &&
      focusContext.findAncestorStateOfType<SelectableRegionState>() == region;
  if (focusedHere) {
    // 与系统 ⌘C 走同一条 Action：只写剪贴板，不动选区（拖选高亮留在原地）。
    Actions.maybeInvoke(focusContext, CopySelectionTextIntent.copy);
    return true;
  }
  // 焦点不在选区上（例如右键后焦点在工具栏）：退回官方兼容入口直接复制，
  // 代价是它会顺手收起选区，但内容一定进剪贴板。
  // ignore: deprecated_member_use, deprecated 的是兼容壳，内部仍是官方复制实现
  region.copySelection(SelectionChangedCause.keyboard);
  return true;
}

class ChatHistoryShardList extends StatefulWidget {
  const ChatHistoryShardList({
    super.key,
    required this.messageCount,
    required this.resetKey,
    this.controller,
    this.streamingTail,
    this.interactionTail,
    this.locateIndex,
    // R-RETRY-HEAD：某条消息是否为"失败重试接续产出"——是则与上一条之间
    // 收窄间距（4px），读作同一轮的延续而不是两条独立消息。
    this.continuationAt,
    required this.itemBuilder,
  });

  /// 会话消息总数。
  final int messageCount;

  /// 会话标识：变化（切换会话/新建）时窗口重置回初始分片。
  final String? resetKey;

  /// F2：检索命中定位的本会话消息下标——目标在当前窗口外时先扩窗
  /// （全量可见一帧）再滚动高亮；null=无定位。
  final int? locateIndex;

  /// 自动滚底控制器透传（F4 主聊天滚底）。
  final ScrollController? controller;

  /// 运行中尾部流式块：非 null 时占列表末尾一格，不占消息下标。
  final Widget? streamingTail;

  /// 待处理交互卡（审批/提问）：随消息列表滚动，不固定挤压聊天区。
  final Widget? interactionTail;

  /// 按会话内绝对消息下标构建条目；分片保证只有窗口内下标会到达，
  /// 且末条消息始终在窗口内（尾对齐）。
  final IndexedWidgetBuilder itemBuilder;

  /// 消息绝对下标 → 是否重试接续（null=无接续收紧）。
  final bool Function(int messageIndex)? continuationAt;

  /// 窗口可见条数（测试可见）：短会话（≤阈值）全量；长会话取最近
  /// max(window, 初始窗口) 条，且不超过总数。
  static int visibleCountForTest({required int total, required int window}) {
    if (total <= chatHistoryShardThreshold) return total;
    final w = window < chatHistoryShardInitialWindow
        ? chatHistoryShardInitialWindow
        : window;
    return w > total ? total : w;
  }

  @override
  State<ChatHistoryShardList> createState() => _ChatHistoryShardListState();
}

class _ChatHistoryShardListState extends State<ChatHistoryShardList> {
  int _window = chatHistoryShardInitialWindow;
  String? _boundResetKey;

  /// 对话流选区的句柄：⌘C/Ctrl+C 与右键「复制」共用同一份选区。
  final GlobalKey<SelectionAreaState> _chatSelectionKey =
      GlobalKey<SelectionAreaState>();

  /// ⌘C / Ctrl+C：把对话流当前选区复制进剪贴板。
  ///
  /// 与右键菜单「复制」共用 [copyChatSelectionOf]，两处结果一致；只在本子树
  /// 获得焦点时生效，输入框/编辑器有自己的复制，不抢。
  void _copyChatSelectionByShortcut() => copyChatSelectionOf(_chatSelectionKey);

  /// 对话流右键菜单：复制/全选直连选区宿主，并在文案里标出对应快捷键。
  Widget _chatSelectionContextMenu(
    BuildContext context,
    SelectableRegionState region,
  ) {
    final isMac = Theme.of(context).platform == TargetPlatform.macOS;
    final hasSelection = chatSelectionIsNotEmpty(region);
    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: region.contextMenuAnchors,
      buttonItems: [
        if (hasSelection)
          ContextMenuButtonItem(
            label: isMac ? '复制  ⌘C' : '复制  Ctrl+C',
            onPressed: () {
              copyChatSelectionOf(_chatSelectionKey);
              region.hideToolbar(false);
            },
          ),
        ContextMenuButtonItem(
          label: isMac ? '全选  ⌘A' : '全选  Ctrl+A',
          onPressed: () {
            region.selectAll(SelectionChangedCause.toolbar);
            region.hideToolbar(false);
          },
        ),
      ],
    );
  }

  @override
  void initState() {
    super.initState();
    _boundResetKey = widget.resetKey;
  }

  @override
  void didUpdateWidget(covariant ChatHistoryShardList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.resetKey != _boundResetKey) {
      _boundResetKey = widget.resetKey;
      _window = chatHistoryShardInitialWindow;
    }
  }

  void _loadEarlier() {
    final start =
        widget.messageCount -
        ChatHistoryShardList.visibleCountForTest(
          total: widget.messageCount,
          window: _window,
        );
    if (start <= 0) return;
    // F4：锚点补偿——扩窗在列表顶部插入更早分片，pixels 不变会让视口
    // 内容整体下移，用户点「加载更早」后阅读位置跳走。记录插入前像素位
    // 与内容总长，插入后按总长增量回补，视口内容保持不动。
    final ctl = widget.controller;
    final beforePixels = ctl != null && ctl.hasClients
        ? ctl.position.pixels
        : null;
    final beforeExtent = ctl != null && ctl.hasClients
        ? ctl.position.maxScrollExtent
        : null;
    setState(() => _window += chatHistoryShardStep);
    if (ctl != null && beforePixels != null && beforeExtent != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !ctl.hasClients) return;
        final delta = ctl.position.maxScrollExtent - beforeExtent;
        if (delta <= 0) return;
        ctl.jumpTo(
          (beforePixels + delta).clamp(
            ctl.position.minScrollExtent,
            ctl.position.maxScrollExtent,
          ),
        );
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final total = widget.messageCount;
    var visible = ChatHistoryShardList.visibleCountForTest(
      total: total,
      window: _window,
    );
    // F2：定位目标在当前窗口外——本帧先全量可见（保证目标被构建，
    // 上层 _ChatLocateHighlight 才能 ensureVisible），下一帧再把窗口
    // 收敛到全量，避免反复扩窗抖动。
    final locate = widget.locateIndex;
    if (locate != null && locate >= 0 && locate < total - visible) {
      visible = total;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        setState(() => _window = total);
      });
    }
    final start = total - visible;
    final hasOlder = start > 0;
    final headerCount = hasOlder ? 1 : 0;
    // D2：尾块槽常驻——不可见时零高占位，因此分隔条在"最后一条消息与
    // 尾块槽之间"收敛（尾块可见时其自带上边距补齐原 12px 视觉）。
    final streamCount = widget.streamingTail != null ? 1 : 0;
    final tailCount = streamCount + (widget.interactionTail != null ? 1 : 0);
    // 外层一个 SelectionArea 管整个对话流的选区：跨消息、跨块（思考 / 正文 /
    // 代码块 / 命令输出 / 子 Agent 输出）一次拖选、⌘C 一次复制完。内部文字
    // 都经 [chatCopyableText] / MarkdownBody(selectable:false) 产出，会退化成
    // 普通 Text 注册进这个选区——每块各自 SelectableText 才是"拖过边界就断、
    // 选不中"的根因（与文件预览同一套机制，见 markdown_preview_selection_test）。
    return _buildList(
      context,
      colors,
      total: total,
      visible: visible,
      start: start,
      hasOlder: hasOlder,
      headerCount: headerCount,
      streamCount: streamCount,
      tailCount: tailCount,
    );
  }

  Widget _buildList(
    BuildContext context,
    IdeColors colors, {
    required int total,
    required int visible,
    required int start,
    required bool hasOlder,
    required int headerCount,
    required int streamCount,
    required int tailCount,
  }) {
    final Widget selectionArea = SelectionArea(
      key: _chatSelectionKey,
      contextMenuBuilder: _chatSelectionContextMenu,
      child: ListView.separated(
        controller: widget.controller,
        padding: const EdgeInsets.fromLTRB(14, 14, 14, 8),
        itemCount: headerCount + visible + tailCount,
        separatorBuilder: (context, itemIndex) {
          if (tailCount > 0 && itemIndex == headerCount + visible - 1) {
            return const SizedBox.shrink();
          }
          // 下一条是重试接续：间距收紧到 4px（视觉上接在原本对话后面）。
          final nextAbs = start + (itemIndex - headerCount) + 1;
          if (widget.continuationAt?.call(nextAbs) ?? false) {
            return const SizedBox(height: 4);
          }
          return const SizedBox(height: 12);
        },
        itemBuilder: (context, index) {
          if (hasOlder && index == 0) {
            // U3.3：加载更早入口改 accentSoft 容器条——与命令组折叠条
            //（commands 折叠口径）同款：accentSoft 0.55 底 + accent 0.35
            // 描边 + accent 11px w600 文字 + expand 图标，替代裸 TextButton.icon。
            return Center(
              child: InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: _loadEarlier,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: colors.accentSoft.withValues(alpha: 0.55),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: colors.accent.withValues(alpha: 0.35),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.expand_less_rounded,
                        size: 13,
                        color: colors.accent,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        '加载更早（还有 $start 条）',
                        style: TextStyle(
                          color: colors.accent,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          }
          final local = index - headerCount;
          if (local >= visible) {
            if (local == visible && widget.streamingTail != null) {
              return widget.streamingTail!;
            }
            return widget.interactionTail!;
          }
          final abs = start + local;
          // 外层按绝对下标 key，内层气泡仍挂 per-message key（F3 语义不变）。
          return KeyedSubtree(
            key: ValueKey('chat-shard-$abs'),
            child: widget.itemBuilder(context, abs),
          );
        },
      ),
    );
    // ⌘C / Ctrl+C 归对话流自己：焦点在本列表里时直接复制整列选区，
    // 不依赖输入框那条复制通道，也不受 SelectableRegion 焦点丢失影响。
    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.keyC, meta: true):
            _copyChatSelectionByShortcut,
        const SingleActivator(LogicalKeyboardKey.keyC, control: true):
            _copyChatSelectionByShortcut,
      },
      child: selectionArea,
    );
  }
}

/// B10：会话累计成本角标（Cline task cost 口径）——数据源与 H5 会话
/// 费用上限同源（runner.sessionCostOf → _sessionCostSnapshotOf），不做
/// 第二套估算。无会话/未选模型或成本为 0 时隐藏；轮末 runner
/// notifyListeners 重建刷新（成本按轮累计，轮粒度实时）。
/// A17：改 StatefulWidget 缓存 future——外层 AnimatedBuilder 监听 runner，
/// 流式期间每个 delta/step 都触发重建，此前每次 build 新建 future：
/// 旧快照丢失（snap.data 为 null）→ 角标流式期间反复消失/出现（闪烁）
/// 且重复发起异步成本计算。现按 (sessionId, provider, model) 缓存，
/// 键变化才重算。
///
/// 键里必须带成本桶的当前值：桶按轮累加，同一会话内 (sessionId, provider,
/// model) 不变，只按这三项缓存会让 future 永远停在首次快照上，角标不随轮次
/// 增长。累加值变化即换 key，重算一次（桶已就绪，重算是 O(1) 读缓存）。
class SessionCostChip extends StatefulWidget {
  const SessionCostChip({
    super.key,
    required this.runner,
    required this.sessionId,
    required this.provider,
    required this.model,
    required this.colors,
  });

  final AgentRunner runner;
  final String? sessionId;
  final AiProviderConfig? provider;
  final AiModelOption? model;
  final IdeColors colors;

  @override
  State<SessionCostChip> createState() => _SessionCostChipState();
}

class _SessionCostChipState extends State<SessionCostChip> {
  Future<double>? _costFuture;
  String? _cachedKey;

  /// 缓存键 = 会话/模型身份 + 成本桶当前累加值：桶每轮增长即换 key，
  /// 角标随之刷新；流式 delta 期间桶不变，仍复用同一 future（不闪烁）。
  String _keyOf() =>
      '${widget.sessionId ?? ''}|${widget.provider?.id ?? ''}'
      '|${widget.model?.id ?? ''}'
      '|${widget.runner.sessionCostValueOf(widget.sessionId ?? '')}';

  @override
  Widget build(BuildContext context) {
    final sid = widget.sessionId;
    if (sid == null ||
        sid.isEmpty ||
        widget.provider == null ||
        widget.model == null) {
      return const SizedBox.shrink();
    }
    final key = _keyOf();
    if (_costFuture == null || _cachedKey != key) {
      _cachedKey = key;
      _costFuture = widget.runner.sessionCostOf(
        sid,
        provider: widget.provider!,
        model: widget.model!,
      );
    }
    return FutureBuilder<double>(
      future: _costFuture,
      builder: (context, snap) {
        final v = snap.data;
        if (v == null || !v.isFinite || v <= 0) {
          return const SizedBox.shrink();
        }
        return Padding(
          padding: const EdgeInsets.only(right: 2),
          child: Text(
            '\$${v.toStringAsFixed(v < 0.01 ? 4 : 2)}',
            style: TextStyle(
              fontSize: 10.5,
              fontFeatures: const [FontFeature.tabularFigures()],
              color: widget.colors.textMuted,
            ),
          ),
        );
      },
    );
  }
}

/// B12：撤销增强 chip——增强成功后在输入区旁提供一键还原原草稿入口。
class _ComposerUndoChip extends StatelessWidget {
  const _ComposerUndoChip({required this.onUndo, this.compact = false});

  final VoidCallback onUndo;

  /// 窄 AI 面板（narrow，<420）收为纯图标 + Tooltip：图标+文字 chip 固定宽
  /// 约 84px，280 最小面板下会把发送键挤出右缘；图标态省掉标签与水平内边距，
  /// 语义由 Tooltip「撤销增强」保留，宽面板仍显示完整图标+文字。
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final chip = Material(
      color: colors.panelHover,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onUndo,
        child: Padding(
          padding: compact
              ? const EdgeInsets.all(7)
              : const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
          child: compact
              ? Icon(Icons.undo_rounded, size: 14, color: colors.textMuted)
              : Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.undo_rounded, size: 14, color: colors.textMuted),
                    const SizedBox(width: 4),
                    Text(
                      '撤销增强',
                      style: TextStyle(color: colors.textMuted, fontSize: 11),
                    ),
                  ],
                ),
        ),
      ),
    );
    if (!compact) return chip;
    return Tooltip(message: '撤销增强', child: chip);
  }
}
