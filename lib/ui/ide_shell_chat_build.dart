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
              padding: EdgeInsets.zero,
              constraints: _kHeaderActionConstraints,
              style: headerActionStyle,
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
      if (chats.sessions.isNotEmpty)
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              height: _SessionTabChip.stripHeight,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                itemCount: chats.sessions.length,
                separatorBuilder: (_, _) => const SizedBox(width: 4),
                itemBuilder: (context, index) {
                  final s = chats.sessions[index];
                  final selected = s.id == chats.active?.id;
                  // R5-01：运行期间只锁在途对话本身，其它对话可切换/并行发送；
                  // 同文件写由 AgentTools 文件锁串行，不再互盖。
                  final locked = runner.isSessionRunning(s.id);
                  // U3.4：chip 包 _HoverBuilder 提供 hover 反馈。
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
                          // 完整标题 + 操作提示：标签条内文字截断到 18 rune，
                          // 完整名靠 tooltip 兜底（标题过长时不丢信息）。
                          message: '${_chatTitle(s)}\n右键可删除对话',
                          waitDuration: const Duration(milliseconds: 600),
                          child: _SessionTabChip(
                            label: _chatLabel(s),
                            selected: selected,
                            hover: hover,
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
            // 标签条分隔线：独立 1px 线，标签指示线正好压在其上方。
            Container(height: 1, color: colors.border),
          ],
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
            _QuestionCard(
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
                            onTap: () =>
                                _fillComposerDraft('帮我讲解这个项目的整体结构和核心模块职责'),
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
                            onTap: () =>
                                _fillComposerDraft('给核心模块补充单元测试，覆盖主要边界情况'),
                          ),
                          _ChatStarterChip(
                            icon: Icons.fact_check_rounded,
                            label: t.chatStarterReview,
                            colors: colors,
                            onTap: () =>
                                _fillComposerDraft('审查最近改动，指出可能的问题和改进建议'),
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
                                    // 历史记录里的 thought（子 Agent 过程摘要）
                                    // 此前被丢成空串，运行中卡只能显示"启动中…"；
                                    // 有则作为动态行回看。
                                    step: r.thought,
                                    output: r.output,
                                    running: !r.done,
                                    status: r.status,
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
                            userEditedFiles: m.userEditedFiles,
                            imageRefs: m.images,
                            // T1：工具活动摘要行数据源（assistant 气泡渲染）。
                            toolCounts: m.toolCounts,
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
                                    current.messages[index - 1].role == 'user'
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

/// 发送/停止键的当前角色（纯函数，测试可见）：本会话在途→停止；
/// 否则有项目→发送；都无→禁用。
/// 与按钮渲染同源，避免图标/回调/颜色三处各判一次而漂移。
enum ComposerSendAction { stop, send, disabled }

ComposerSendAction composerSendActionForTest({
  required bool sessionRunning,
  required bool hasProject,
}) => sessionRunning
    ? ComposerSendAction.stop
    : (hasProject ? ComposerSendAction.send : ComposerSendAction.disabled);

/// 发送/停止键的悬浮说明（纯函数，测试可见）：窄面板会隐藏 hint 行，
/// 按钮自身要说明点下去会发生什么。
String composerSendTooltipForTest({
  required bool sessionRunning,
  required bool hasProject,
}) {
  if (sessionRunning) return '停止本轮（排队中的追问保留）';
  if (!hasProject) return '先打开项目再对话';
  return '发送（运行中则排队或打断）';
}

/// 回到底部入口的显示阈值：「下一条」跳转与审批卡滚底都用 600px 判断
/// 用户是否在底部附近，这里同口径——超过即视为已上翻历史。
const double jumpToBottomThreshold = 600;

/// 是否显示「回到底部」：内容可滚（maxScrollExtent>0）且距底超过阈值。
bool showJumpToBottomForTest(double maxScrollExtent, double pixels) =>
    maxScrollExtent > 0 && (maxScrollExtent - pixels) > jumpToBottomThreshold;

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
    for (final m in sampleEvenlyForTest(users, cap))
      (id: m.id, text: m.text),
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
                    // 限高滚动（D1）：无界 Wrap 在矮视口下持续吃高挤爆
                    // 聊天区。附件区封顶 120px，超限内部滚动（新增在尾部，
                    // 滚动到底可见最新附件）。
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 120),
                      child: SingleChildScrollView(
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (var i = 0; i < _attachments.length; i++)
                              _ComposerAttachmentChip(
                                attachment: _attachments[i],
                                sizeLabel: _attachments[i].sizeBytes == null
                                    ? null
                                    : _formatBytes(_attachments[i].sizeBytes!),
                                onRemove: () => panelSetState(
                                  () => _attachments.removeAt(i),
                                ),
                              ),
                          ],
                        ),
                      ),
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
                        // R5-01：⌘+Enter 只看是否打开项目；会话在途时不再整体
                        // 丢弃，由 _sendMessage 内部按 chat.queueMode 排队/打断
                        // （T-QUEUE）——排队是 Trae 默认交互。此前门禁用
                        // canCompose（含 !activeLocked），运行中快捷键不可达。
                        if (hasProject) {
                          _sendMessage();
                        }
                      },
                      // D4：Cmd/Ctrl+Alt+A 切换 auto-approve 总开关（Roo Code
                      // 口径）。直接翻转持久化开关；composer 上的开关按钮与
                      // 红色风险提示经 SettingsStore 通知自监听重建。
                      SingleActivator(
                        LogicalKeyboardKey.keyA,
                        alt: true,
                        meta: _isMac,
                        control: !_isMac,
                      ): () {
                        final store = SettingsStore.instance;
                        unawaited(
                          store.setAutoApproveEnabled(
                            !store.autoApproveEnabled,
                          ),
                        );
                      },
                    },
                    child: Focus(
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
                          // 起始单行、随内容增高（与浮窗 composer 一致）。
                          // minLines:2 会给单行输入常驻一个空行，视觉上像末尾
                          // 多一个换行、并把按钮行与文字撑出过大间距。
                          maxLines: 3,
                          minLines: 1,
                          style: TextStyle(
                            color: hasProject
                                ? colors.textPrimary
                                : colors.textMuted,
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
                            // D4：auto-approve 总开关置于输入框尾侧（composer
                            // 旁）。不放下方已拥挤的操作行——最窄 236px 面板下
                            // 该行 Spacer 已收缩为 0，再加固定按钮会溢出。
                            suffixIconConstraints: const BoxConstraints(
                              minWidth: 34,
                              minHeight: 34,
                            ),
                            suffixIcon: const _AutoApproveToggle(),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  // D4：auto-approve 总开关开启时的红色风险提示（Roo Code
                  // 口径）；关闭总开关后返回零高，不占输入区空间。
                  const _AutoApproveWarning(),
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
                                  color: Colors.transparent,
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
                                    child: Container(
                                      width: 34,
                                      height: 34,
                                      decoration: BoxDecoration(
                                        color: enhanceEnabled
                                            ? colors.accentSoft
                                            : colors.panelHover,
                                        borderRadius: BorderRadius.circular(10),
                                      ),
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
                          // 对话设置弹窗：模式/模型/模板收进一个弹窗，输入行只留
                          // 一个设置按钮。模板入口从输入行独立 chip 收回本弹窗
                          // （2026-12-03），不再占用操作行横向空间。
                          _ComposerSettingsChip(
                            runner: runner,
                            provider: provider,
                            model: model,
                            enabled: canCompose,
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
                          // 发送/停止键固定操作行最右：Spacer 吸收剩余宽度，与
                          // 左侧增强/设置/语音辅助按钮分组（窄面板 Spacer 可收缩
                          // 为 0，不挤压按钮、不 RenderFlex 溢出）。
                          const Spacer(),
                          const SizedBox(width: 6),
                          // R5-01：发送/停止键只看当前对话是否在途；在途显示停止，
                          // 空闲对话可并行发送；无选中对话时退化为全局 running。
                          Opacity(
                            opacity:
                                (canCompose ||
                                    runner.isSessionRunning(
                                      current?.id ?? '',
                                    ) ||
                                    runner.running)
                                ? 1
                                : 0.38,
                            // 窄面板会隐藏 hint 行，按钮自身必须有说明：
                            // 在途说明按 queueMode 会排队或打断，空闲说明发送。
                            child: Tooltip(
                              message: composerSendTooltipForTest(
                                sessionRunning:
                                    current != null &&
                                    runner.isSessionRunning(current.id),
                                hasProject: hasProject,
                              ),
                              child: Material(
                                color:
                                    (current != null &&
                                        runner.isSessionRunning(current.id))
                                    ? colors.panelHover
                                    : (canCompose
                                          ? colors.accent
                                          : colors.panelHover),
                                borderRadius: BorderRadius.circular(10),
                                child: InkWell(
                                  // 在途会话优先走停止键；空闲且已打开项目才发送——
                                  // 运行中点发送键由 _sendMessage 按 chat.queueMode
                                  // 排队/打断（T-QUEUE）。门禁含 !activeLocked 时该
                                  // 分支不可达，排队/打断 UI 成为死代码。
                                  onTap:
                                      (current != null &&
                                          runner.isSessionRunning(current.id))
                                      // keepQueue：停止只停当前轮，排队追问保留在
                                      // 排队条（可逐条取消或清空），不再静默丢弃。
                                      ? () => runner.requestCancel(
                                          sessionId: current.id,
                                          keepQueue: true,
                                        )
                                      : (hasProject ? _sendMessage : null),
                                  borderRadius: BorderRadius.circular(10),
                                  child: SizedBox(
                                    width: 34,
                                    height: 34,
                                    child: Icon(
                                      (current != null &&
                                              runner.isSessionRunning(
                                                current.id,
                                              ))
                                          ? Icons.stop_rounded
                                          : Icons.arrow_upward_rounded,
                                      size: 18,
                                      color:
                                          (current != null &&
                                              runner.isSessionRunning(
                                                current.id,
                                              ))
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
    this.interactionTail,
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

  /// 待处理交互卡（审批/提问）：随消息列表滚动，不固定挤压聊天区。
  final Widget? interactionTail;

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
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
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
