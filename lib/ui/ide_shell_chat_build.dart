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
    return [
      _PanelHeader(
        title: t.aiAssistant,
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              tooltip: t.exportMd,
              visualDensity: VisualDensity.compact,
              onPressed:
                  !hasProject ||
                      current == null ||
                      runner.isSessionRunning(current.id)
                  ? null
                  : () => _pickExportFormat(current),
              icon: Icon(
                Icons.ios_share_rounded,
                size: 16,
                color: hasProject
                    ? colors.textMuted
                    : colors.textMuted.withValues(alpha: 0.35),
              ),
            ),
            // G2-1：手动压缩入口——复用 runner 压缩管线，不受阈值
            // 限制；会话在跑/压缩中/未选模型时禁用。
            // B10：当前会话累计成本角标（与 H5 上限同源）。
            _SessionCostChip(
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
                color:
                    hasProject && current != null
                    ? colors.textMuted
                    : colors.textMuted.withValues(alpha: 0.35),
              ),
            ),
            IconButton(
              key: _chatListKey,
              tooltip: t.chatList,
              visualDensity: VisualDensity.compact,
              onPressed: !hasProject || chats.sessions.isEmpty
                  ? null
                  : () => _pickChat(chats),
              icon: Icon(
                Icons.forum_rounded,
                size: 16,
                color: hasProject && chats.sessions.isNotEmpty
                    ? colors.textMuted
                    : colors.textMuted.withValues(alpha: 0.35),
              ),
            ),
            IconButton(
              tooltip: hasProject ? t.newChat : t.noProjectOpen,
              visualDensity: VisualDensity.compact,
              onPressed: canCompose ? () => chats.newChat() : null,
              icon: Icon(
                Icons.add_comment_rounded,
                size: 16,
                color: canCompose
                    ? colors.textMuted
                    : colors.textMuted.withValues(alpha: 0.35),
              ),
            ),
            IconButton(
              tooltip: t.floatChat,
              visualDensity: VisualDensity.compact,
              onPressed: () =>
                  _openFloatChat(context, settings, provider, model),
              icon: Icon(
                Icons.picture_in_picture_alt_rounded,
                size: 16,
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
            '已压缩记忆${runner.lastTokensBefore != null ? ' ${runner.lastTokensBefore}→${runner.lastTokensAfter} tokens' : ''} · 丢弃 ${current.compactedDropped} 条',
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
      if (chats.sessions.isNotEmpty)
        Container(
          height: 40,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: colors.border)),
          ),
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: chats.sessions.length,
            separatorBuilder: (_, _) => const SizedBox(width: 6),
            itemBuilder: (context, index) {
              final s = chats.sessions[index];
              final selected = s.id == chats.active?.id;
              // R5-01：运行期间只锁在途对话本身，其它对话可切换/并行发送；
              // 同文件写由 AgentTools 文件锁串行，不再互盖。
              final locked = runner.isSessionRunning(s.id);
              // U3.4：chip 包 _HoverBuilder 提供 hover 反馈——底色提亮一档
              //（panelElevated→panelHover），自绘块不再悬停无响应。
              // D9：激活的会话 chip 滚入可视区（横向列表切换会话后高亮项
              // 可能落在视口外）。
              return _ChipEnsureVisible(
                selected: selected,
                child: _HoverBuilder(
                builder: (context, hover) => GestureDetector(
                  onTap: () {
                    if (locked) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('对话进行中，完成后才能切换对话')),
                      );
                      return;
                    }
                    chats.select(s.id);
                  },
                  onSecondaryTapDown: (details) {
                    if (locked) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('对话进行中，完成后才能删除对话')),
                      );
                      return;
                    }
                    _showChatContextMenu(
                      context: context,
                      globalPosition: details.globalPosition,
                      session: s,
                    );
                  },
                  child: Tooltip(
                    message: '右键可删除对话',
                    waitDuration: const Duration(milliseconds: 600),
                    child: Container(
                      alignment: Alignment.center,
                      margin: const EdgeInsets.symmetric(vertical: 7),
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      decoration: BoxDecoration(
                        color: selected
                            ? colors.accentSoft
                            : (hover ? colors.panelHover : colors.panelElevated),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: selected ? colors.accent : colors.borderStrong,
                        ),
                      ),
                      child: Text(
                        // 长标题截到 16 rune（与对话列表同口径），
                        // 再加 ellipsis 兜底，避免单个会话挤出其它会话。
                        _chatLabel(s),
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: selected
                              ? colors.textPrimary
                              : colors.textSecondary,
                          fontSize: 12,
                          fontWeight: selected
                              ? FontWeight.w600
                              : FontWeight.w400,
                        ),
                      ),
                    ),
                  ),
                ),
                ),
              );
            },
          ),
        ),
    ];
  }
}

/// D9：激活项滚入可视区——横向滚动列表（会话 chips）中 selected 变化时
/// 经 Scrollable.ensureVisible 把高亮项带回视口；首挂即选中（新建会话
/// 追加到列表尾部）同样滚入。
class _ChipEnsureVisible extends StatefulWidget {
  const _ChipEnsureVisible({required this.selected, required this.child});

  final bool selected;
  final Widget child;

  @override
  State<_ChipEnsureVisible> createState() => _ChipEnsureVisibleState();
}

class _ChipEnsureVisibleState extends State<_ChipEnsureVisible> {
  void _scheduleEnsureVisible() {
    if (!widget.selected) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !context.mounted) return;
      Scrollable.ensureVisible(
        context,
        duration: const Duration(milliseconds: 160),
        curve: Curves.easeOutCubic,
        alignment: 0.5,
      );
    });
  }

  @override
  void initState() {
    super.initState();
    _scheduleEnsureVisible();
  }

  @override
  void didUpdateWidget(covariant _ChipEnsureVisible oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selected && !oldWidget.selected) {
      _scheduleEnsureVisible();
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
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
  List<Widget> _chatMessagesArea({
    required BuildContext context,
    required IdeColors colors,
    required AppStrings t,
    required ChatStore chats,
    required AgentRunner runner,
    required ChatSession? current,
    required AiModelOption? model,
    required bool hasProject,
    String? locateMessageId,
  }) {
    return [
      Expanded(
        child: !hasProject
            // D13：统一空态组件（与文件树/搜索同规格，原手写三段 Column 收敛）。
            ? EmptyState(
                icon: Icons.folder_off_rounded,
                title: t.noProjectOpen,
                detail: t.chatsStoredInProject,
                padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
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
            : current == null
            // D13：统一空态组件。
            ? EmptyState(
                icon: Icons.forum_rounded,
                title: t.emptyChat,
                // UI-1：prompt starters——空态下给出 4 个快捷任务（对标
                // Zed 空态 New Thread menu：https://zed.dev/docs/ai/agent-panel
                // 与 AI UX 八状态 Empty 节 3-6 个 starter tasks：
                // https://aiuxplayground.com/guides/ai-feature-launch-states）。
                // 点击只回填输入框并聚焦，不自动发送（发送路径
                // _sendMessage 对无会话会自动 newChat，用户可改完再发）。
                action: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      t.chatStartersTitle,
                      style: TextStyle(
                        color: colors.textMuted,
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    const SizedBox(height: 10),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 320),
                      child: Wrap(
                        alignment: WrapAlignment.center,
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          _ChatStarterChip(
                            icon: Icons.account_tree_rounded,
                            label: t.chatStarterExplain,
                            colors: colors,
                            onTap: () => _fillComposerDraft(
                              '帮我讲解这个项目的整体结构和核心模块职责',
                            ),
                          ),
                          _ChatStarterChip(
                            icon: Icons.bug_report_rounded,
                            label: t.chatStarterBugs,
                            colors: colors,
                            onTap: () => _fillComposerDraft(
                              '审查这个项目，找出可能的 bug 风险和并发安全隐患，按严重度列出',
                            ),
                          ),
                          _ChatStarterChip(
                            icon: Icons.science_rounded,
                            label: t.chatStarterTests,
                            colors: colors,
                            onTap: () => _fillComposerDraft(
                              '给核心模块补充单元测试，覆盖主要边界情况',
                            ),
                          ),
                          _ChatStarterChip(
                            icon: Icons.fact_check_rounded,
                            label: t.chatStarterReview,
                            colors: colors,
                            onTap: () => _fillComposerDraft(
                              '审查最近改动，指出可能的问题和改进建议',
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    FilledButton.icon(
                      // 空态新建会话：无项目或运行中一律禁用
                      // （此前判 current != null 恒假，禁用失效）。
                      onPressed: !hasProject || runner.running
                          ? null
                          : () => chats.newChat(),
                      icon: const Icon(Icons.add_rounded, size: 16),
                      label: Text(t.newChat),
                    ),
                  ],
                ),
              )
            : ChatHistoryShardList(
                // H17：长会话分片渲染——首帧只构建最近窗口内的气泡，顶部
                // 「加载更早」按步长扩窗；短会话不分片，行为与全量一致。
                messageCount: current.messages.length,
                resetKey: current.id,
                // F2：检索命中定位——目标消息在窗口外时先扩窗再滚动。
                locateIndex: locateMessageId == null
                    ? null
                    : current.messages.indexWhere((m) => m.id == locateMessageId),
                // F4：主聊天自动滚底控制器（新消息到达时滚底）。
                controller: _chatScrollCtl,
                // D2：流式尾块独立子树——槽位常驻（不可见时零高），内容经
                // 槽内 AnimatedBuilder(runner) 消费流式 delta，不再随面板
                // 整体重建；气泡列表仅随 chats/结构态重建。
                streamingTail: _StreamingTailSlot(
                  runner: runner,
                  sessionId: current.id,
                ),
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
                    child: _ChatBubble(
                      key: ValueKey(m.id),
                    isUser: m.role == 'user',
                    text: m.text,
                    thinking: m.thinking,
                    thinkingCollapsed: m.thinkingCollapsed,
                    subAgents: m.subAgents
                        .map(
                          (r) => (
                            task: r.task,
                            step: '',
                            output: r.output,
                            running: !r.done,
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
                          ),
                        )
                        .toList(),
                    userEditedFiles: m.userEditedFiles,
                    imageRefs: m.images,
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
                        m.files.where((e) => !e.endsWith('.DS_Store')).length ==
                            1,
                    promptTokens: m.promptTokens,
                    completionTokens: m.completionTokens,
                    contextUsed: m.contextUsed,
                    contextLimit: m.contextLimit,
                    durationMs: m.durationMs,
                    stopReason: m.stopReason,
                    // 每轮助手消息都显示 tokens / 上下文 / 回撤
                    showFooterMeta: isAssistant,
                    onRevert:
                        isAssistant &&
                            !runner.isSessionRunning(current.id) &&
                            // 中断轮不随对话回退：仅版本面板可恢复。
                            !m.isInterrupted
                        ? () => _revertChatMessage(current.id, m.id)
                        : null,
                    // B1-7：仅截断对话入口（保留文件改动）——
                    // 同回撤守卫：运行中/中断轮不可截断。
                    onTruncateHere:
                        isAssistant &&
                            !runner.isSessionRunning(current.id) &&
                            !m.isInterrupted
                        ? () => _truncateChatMessage(current.id, m.id)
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
                            _executePlanWithAgent(sessionId: current.id),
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
                                    .where((e) => !e.endsWith('.DS_Store'))
                                    .length ==
                                1,
                          )
                        : null,
                    // H11 Working Set Keep：保留=确认本轮该文件改动（标记
                    // 持久化），与逐文件 Undo 配对；仅带版本节点的助手轮展示。
                    onKeepFile:
                        isAssistant && m.afterVersionId != null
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
                            _resumeChatFromInterruption(sessionId: current.id),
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
                    ),
                  );
                },
              ),
      ),
      if (runner.approvals.pendingApproval != null)
        // G5-R2：连续同类只读审批 ≥2 时渲染组卡（全部允许/全部
        // 拒绝）；组判定由 Gate._approvalGroupEntries 收敛
        //（只读白名单、写类插入断组），组大小 1 退化普通单卡。
        if (runner.approvals.pendingApprovalGroupSize >= 2)
          ApprovalGroupCard(
            approvals: runner.approvals.pendingApprovalGroup,
            onDecision: (allow) => allow
                ? runner.approvals.allowApprovalGroup()
                : runner.approvals.denyApprovalGroup(),
          )
        else
          _ApprovalCard(
            approval: runner.approvals.pendingApproval!,
            // R-INTERRUPT-ID：决议带上队首审批的 interruptId，
            // resolveApprovalWithId 按 id 配对恢复（多中断映射口径），
            // 迟到决议不再误恢复后续另一条审批。
            onDecision: (approved) => runner.approvals.resolveApprovalWithId(
              approved,
              runner.approvals.pendingApproval?.interruptId,
            ),
            onTrustRun: runner.approvals.pendingApproval!.trustKey == null
                ? null
                : runner.approvals.trustCurrentAndApprove,
            // A3：永久信任——写入持久白名单跨轮生效（trustKey 为空
            // 时方法内部等同普通通过，同样不展示入口）。
            onTrustPermanently:
                runner.approvals.pendingApproval!.trustKey == null
                ? null
                : () =>
                      unawaited(runner.approvals.trustPermanentlyAndApprove()),
            // G-R2-5：仅命令类审批提供"永久允许（入库规则）"——
            // trustKey 落库为持久 AutoApprovalRule（auto 档），
            // 文件/写类审批不渲染该入口（onPersistRule=null）。
            onPersistRule:
                (runner.approvals.pendingApproval!.kind == 'command' ||
                        runner.approvals.pendingApproval!.kind ==
                            'terminal-command') &&
                    runner.approvals.pendingApproval!.trustKey != null
                ? () {
                    final approval = runner.approvals.pendingApproval;
                    if (approval != null) {
                      unawaited(
                        _persistApprovalRuleAndApprove(runner, approval),
                      );
                    }
                  }
                : null,
          ),
      if (runner.approvals.pendingQuestion != null)
        // MCMD：接管命令提问（request_manual_command）——渲染一行一对话
        // 接管卡（$ 命令 + 三态按钮）；普通提问走原 _QuestionCard。
        // 分支只看 manualCommand 字段，不沾染既有提问语义。
        if (runner.approvals.pendingQuestion!.isManualCommand)
          _ManualCommandCard(
            question: runner.approvals.pendingQuestion!,
            onAnswer: runner.approvals.resolveQuestion,
            onCopy: () {
              final cmd = runner.approvals.pendingQuestion?.manualCommand;
              if (cmd != null && cmd.trim().isNotEmpty) {
                Clipboard.setData(ClipboardData(text: cmd));
              }
            },
          )
        else
          _QuestionCard(
            question: runner.approvals.pendingQuestion!,
            onAnswer: runner.approvals.resolveQuestion,
          ),
      // G2-1：输入区上方轻量上下文用量条（OpenHands usage meter），
      // 值随当前会话消息与所选模型 contextLength 实时变化。
      if (hasProject && current != null)
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 4, 14, 4),
          child: _contextUsageBar(current, model, colors),
        ),
    ];
  }
}

/// UI-1：prompt starters 支撑件——草稿回填（不自动发送；光标落位 + 聚焦，
/// 与 _editResendFrom/计划执行回填同口径）与快捷任务 chip。
extension _AiPanelStarterExt on _AiPanelState {
  /// 把快捷任务文本回填输入框并聚焦。仅置控制器不发消息：
  /// 用户可改完再发（_sendMessage 对无会话会自动 newChat）。
  void _fillComposerDraft(String text) {
    _controller.text = text;
    _controller.selection = TextSelection.collapsed(offset: text.length);
    _focusNode.requestFocus();
  }
}

class _ChatStarterChip extends StatefulWidget {
  const _ChatStarterChip({
    required this.icon,
    required this.label,
    required this.colors,
    required this.onTap,
  });

  final IconData icon;
  final String label;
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
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          decoration: BoxDecoration(
            color: _hover ? colors.accentSoft : colors.panelHover,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: _hover ? colors.accent : colors.borderStrong,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                widget.icon,
                size: 14,
                color: _hover ? colors.accent : colors.textSecondary,
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  widget.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: _hover ? colors.accent : colors.textSecondary,
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ],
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
          _QueuedMessagesStrip(
            runner: runner,
            sessionId: current?.id ?? '',
          ),
          CompositedTransformTarget(
      link: _noProjectTipLink,
        child: Container(
          key: _composerKey,
          decoration: BoxDecoration(
            color: colors.inputFill,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: _draggingComposer ? colors.accent : colors.borderStrong,
            ),
          ),
          padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // TASK-LIST：每次对话任务清单（Agent 经 todo_write 维护，
              // 只读展示；空清单不占位）。
              _ConversationTaskCard(
                sessionId: current?.id ?? '',
                rootPath: rootPath ?? '',
              ),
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
                            child: InkWell(
                              onTap: () =>
                                  panelSetState(() => _images.removeAt(i)),
                              child: Container(
                                decoration: BoxDecoration(
                                  color: colors.panel,
                                  shape: BoxShape.circle,
                                  border: Border.all(color: colors.border),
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
                        ],
                      );
                    },
                  ),
                ),
                const SizedBox(height: 8),
              ],
              if (_attachments.isNotEmpty) ...[
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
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
              CallbackShortcuts(
                bindings: {
                  SingleActivator(
                    LogicalKeyboardKey.enter,
                    meta: _isMac,
                    control: !_isMac,
                  ): () {
                    // R5-01：⌘+Enter 只看当前对话是否可输入；在途对话按
                    // chat.queueMode 设置排队/打断（T-QUEUE），不再整体
                    // 丢弃——排队是 Trae 默认交互。
                    if (canCompose) {
                      _sendMessage();
                    }
                  },
                },
                child: Focus(
                  onKeyEvent: (node, event) {
                    if (event is! KeyDownEvent) {
                      return KeyEventResult.ignored;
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
                    if (isPaste && canCompose) {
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
                    maxLines: 3,
                    minLines: 2,
                    style: TextStyle(
                      color: hasProject ? colors.textPrimary : colors.textMuted,
                      fontSize: 13,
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
                        fontSize: 13,
                      ),
                    ),
                  ),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              // 操作行自适应：窄面板（AI 面板最窄约 236px）时模板 chip 收为
              // 纯图标、hint 让位（信息性文案），保证「增强/模板/设置/语音/
              // 发送」永远不 RenderFlex 溢出（E1 同款窄面板口径）。
              LayoutBuilder(
                builder: (context, constraints) {
                  final narrow = constraints.maxWidth < 420;
                  return Row(
                    children: [
                  // B12：Prompt 一键增强（Cline Enhance Prompt 口径）——
                  // 草稿+AGENTS.md 摘要发当前模型改写替换草稿，可一键撤销；
                  // 空草稿/增强中禁用；不带任何工具（纯文本改写）。
                  // ListenableBuilder 跟随输入框文本实时刷新启用态。
                  ListenableBuilder(
                    listenable: _controller,
                    builder: (context, _) {
                      final enhanceEnabled =
                          canCompose &&
                          !_enhancing &&
                          _controller.text.trim().isNotEmpty &&
                          provider != null &&
                          model != null;
                      return Opacity(
                        opacity: enhanceEnabled ? 1 : 0.38,
                        child: Material(
                          color: colors.panelHover,
                          borderRadius: BorderRadius.circular(10),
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
                            child: SizedBox(
                              width: 34,
                              height: 34,
                              child: _enhancing
                                  ? Padding(
                                      padding: const EdgeInsets.all(9),
                                      child: CircularProgressIndicator(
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
                      );
                    },
                  ),
                  // B12：撤销增强——增强成功后短暂入口，一键还原原草稿。
                  if (_undoDraft != null) ...[
                    const SizedBox(width: 6),
                    _ComposerUndoChip(onUndo: _undoEnhancePrompt),
                  ],
                  const SizedBox(width: 6),
                  // B12：模板快捷 chip（README 口径正名）——模板入口从
                  // 三合一弹窗提到输入区，一行直达；弹窗只留模式/模型。
                  _ComposerTemplateChip(
                    enabled: canCompose,
                    compact: narrow,
                    onPick: (tpl) {
                      final cur = _controller.text;
                      _controller.text = tpl.render(cur);
                      _controller.selection = TextSelection.collapsed(
                        offset: _controller.text.length,
                      );
                      _focusNode.requestFocus();
                    },
                  ),
                  const SizedBox(width: 8),
                  // 对话设置二合一：模式/模型收进一个弹窗，右下角只留一个
                  // 按钮，避免一排拥挤（模板已提为独立 chip，见上）。
                  _ComposerSettingsChip(
                    runner: runner,
                    provider: provider,
                    model: model,
                    enabled: canCompose,
                    compact: narrow,
                    sessionId: current?.id ?? '',
                    onOpenSettings: widget.onOpenSettings,
                  ),
                  const SizedBox(width: 8),
                  // hint 为信息性文案：窄宽时让位，保按钮行不溢出。
                  if (!narrow) ...[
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
                    const Spacer(),
                  ],
                  // 规则2 #1：语音听写入口（whisper CLI 转写）。
                  // 2026-12-01 状态反馈补齐：录音中显示计时 + 明确取消钮
                  // （丢弃不转写），转写中显示"转写中…"；未打开项目/运行中
                  // 不可用，转写中禁用切换（防并发转写）。
                  if (_voiceDictation.recording) ...[
                    Text(
                      _formatVoiceElapsed(_voiceElapsed!),
                      style: TextStyle(
                        color: colors.statusError,
                        fontSize: 11,
                        fontFeatures: const [],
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
                      style: TextStyle(color: colors.textMuted, fontSize: 11),
                    ),
                    const SizedBox(width: 4),
                  ],
                  Tooltip(
                    message: _voiceDictation.recording
                        ? '停止并转写'
                        : (_voiceDictation.transcribing
                            ? '正在转写…'
                            : '语音听写（本机 whisper CLI）'),
                    waitDuration: const Duration(milliseconds: 500),
                    child: Opacity(
                      opacity: _voiceDictation.recording ? 1 : 0.72,
                      child: Material(
                        color: _voiceDictation.recording
                            ? colors.statusError
                            : colors.panelHover,
                        borderRadius: BorderRadius.circular(10),
                        child: InkWell(
                          onTap:
                              (canCompose &&
                                  hasProject &&
                                  !_voiceDictation.transcribing)
                              ? _toggleVoiceInput
                              : null,
                          borderRadius: BorderRadius.circular(10),
                          child: SizedBox(
                            width: 34,
                            height: 34,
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
                  const SizedBox(width: 6),
                  // R5-01：发送/停止键只看当前对话是否在途；在途显示停止，
                  // 空闲对话可并行发送；无选中对话时退化为全局 running。
                  Opacity(
                    opacity:
                        (canCompose ||
                            runner.isSessionRunning(current?.id ?? '') ||
                            runner.running)
                        ? 1
                        : 0.38,
                    child: Material(
                      color:
                          (current != null &&
                              runner.isSessionRunning(current.id))
                          ? colors.panelHover
                          : (canCompose ? colors.accent : colors.panelHover),
                      borderRadius: BorderRadius.circular(10),
                      child: InkWell(
                        onTap:
                            (current != null &&
                                runner.isSessionRunning(current.id))
                            ? () => runner.requestCancel(sessionId: current.id)
                            : (canCompose ? _sendMessage : null),
                        borderRadius: BorderRadius.circular(10),
                        child: SizedBox(
                          width: 34,
                          height: 34,
                          child: Icon(
                            (current != null &&
                                    runner.isSessionRunning(current.id))
                                ? Icons.stop_rounded
                                : Icons.arrow_upward_rounded,
                            size: 18,
                            color:
                                (current != null &&
                                    runner.isSessionRunning(current.id))
                                ? colors.textPrimary
                                : (canCompose
                                      ? colors.sendIcon
                                      : colors.textMuted),
                          ),
                        ),
                      ),
                    ),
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

class ChatHistoryShardList extends StatefulWidget {
  const ChatHistoryShardList({
    super.key,
    required this.messageCount,
    required this.resetKey,
    this.controller,
    this.streamingTail,
    this.locateIndex,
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

  /// 按会话内绝对消息下标构建条目；分片保证只有窗口内下标会到达，
  /// 且末条消息始终在窗口内（尾对齐）。
  final IndexedWidgetBuilder itemBuilder;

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
    final beforePixels =
        ctl != null && ctl.hasClients ? ctl.position.pixels : null;
    final beforeExtent =
        ctl != null && ctl.hasClients ? ctl.position.maxScrollExtent : null;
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
    final tailCount = widget.streamingTail != null ? 1 : 0;
    return ListView.separated(
      controller: widget.controller,
      padding: const EdgeInsets.fromLTRB(14, 14, 14, 8),
      itemCount: headerCount + visible + tailCount,
      separatorBuilder: (context, itemIndex) =>
          tailCount > 0 && itemIndex == headerCount + visible - 1
          ? const SizedBox.shrink()
          : const SizedBox(height: 12),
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
        if (local >= visible) return widget.streamingTail!;
        final abs = start + local;
        // 外层按绝对下标 key，内层气泡仍挂 per-message key（F3 语义不变）。
        return KeyedSubtree(
          key: ValueKey('chat-shard-$abs'),
          child: widget.itemBuilder(context, abs),
        );
      },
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
class _SessionCostChip extends StatefulWidget {
  const _SessionCostChip({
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
  State<_SessionCostChip> createState() => _SessionCostChipState();
}

class _SessionCostChipState extends State<_SessionCostChip> {
  Future<double>? _costFuture;
  String? _cachedKey;

  String _keyOf() =>
      '${widget.sessionId ?? ''}|${widget.provider?.id ?? ''}|${widget.model?.id ?? ''}';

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
      _costFuture = widget.runner
          .sessionCostOf(sid, provider: widget.provider!, model: widget.model!);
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

/// U3.4：hover 状态构建器——GestureDetector+Container 自绘块（会话 chip
/// 等）原本无悬停反馈，包 MouseRegion 后把 hover 态交给 builder 取色；
/// 统一 click 光标。
class _HoverBuilder extends StatefulWidget {
  const _HoverBuilder({required this.builder});

  final Widget Function(BuildContext context, bool hover) builder;

  @override
  State<_HoverBuilder> createState() => _HoverBuilderState();
}

class _HoverBuilderState extends State<_HoverBuilder> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: widget.builder(context, _hover),
    );
  }
}

/// B12：撤销增强 chip——增强成功后在输入区旁提供一键还原原草稿入口。
class _ComposerUndoChip extends StatelessWidget {
  const _ComposerUndoChip({required this.onUndo});

  final VoidCallback onUndo;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Material(
      color: colors.panelHover,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onUndo,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
          child: Row(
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
  }
}

/// B12：输入区「模板」chip——模板快捷口径的正名实现（README：
/// "composer『模板』chip，内置+项目 .my_ide/prompts/*.md，{{input}} 占位"）。
/// 2026-12-01 定档：模板入口从三合一弹窗提到输入区独立 chip（一行快捷
/// 形态），弹窗只留模式/模型。点击打开 内置+项目 模板菜单，选中即渲染
/// 插入当前输入（与 IDE shell 聊天区一致口径）。
class _ComposerTemplateChip extends StatefulWidget {
  const _ComposerTemplateChip({
    required this.enabled,
    required this.onPick,
    this.compact = false,
  });

  final bool enabled;
  final ValueChanged<PromptTemplate> onPick;

  /// 窄宽面板（<420）收为纯图标 34x34（与增强键同规格），省出约 30px
  /// 防操作行溢出；宽面板显示「模板」文案。
  final bool compact;

  @override
  State<_ComposerTemplateChip> createState() => _ComposerTemplateChipState();
}

class _ComposerTemplateChipState extends State<_ComposerTemplateChip> {
  final _key = GlobalKey();

  Future<void> _open() async {
    if (!widget.enabled) return;
    final root = WorkspaceScope.of(context).rootPath;
    final project = await PromptTemplateStore.loadProject(root);
    if (!mounted) return;
    final all = [...PromptTemplateStore.builtins, ...project];
    final picked = await _showSoftMenu<PromptTemplate>(
      context: context,
      anchorKey: _key,
      width: 240,
      builder: (ctx, pick) {
        // 与模型菜单同口径：项目模板条数无上限，超长时滚动（防溢出）。
        return ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 320),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final t in all)
                  _SoftMenuItem(
                    icon: t.source == '项目'
                        ? Icons.description_rounded
                        : Icons.auto_awesome_rounded,
                    title: t.name,
                    subtitle: t.source == '项目' ? '项目模板' : '内置模板',
                    onTap: () => pick(t),
                  ),
              ],
            ),
          ),
        );
      },
    );
    if (picked == null || !mounted) return;
    widget.onPick(picked);
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Tooltip(
      message: widget.compact
          ? '模板（内置 + 项目 .my_ide/prompts）'
          : '插入 Prompt 模板（内置 + 项目 .my_ide/prompts）',
      waitDuration: const Duration(milliseconds: 500),
      child: Opacity(
        opacity: widget.enabled ? 1 : 0.4,
        child: Material(
          key: _key,
          color: colors.panelHover,
          borderRadius: BorderRadius.circular(10),
          child: InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: widget.enabled ? _open : null,
            child: widget.compact
                ? SizedBox(
                    width: 34,
                    height: 34,
                    child: Icon(
                      Icons.library_books_rounded,
                      size: 16,
                      color: colors.textMuted,
                    ),
                  )
                : Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 7,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.library_books_rounded,
                          size: 14,
                          color: colors.textMuted,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          '模板',
                          style: TextStyle(
                            color: colors.textMuted,
                            fontSize: 11,
                          ),
                        ),
                      ],
                    ),
                  ),
          ),
        ),
      ),
    );
  }
}
