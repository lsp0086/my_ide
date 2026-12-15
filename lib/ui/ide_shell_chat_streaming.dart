part of 'ide_shell.dart';

/// 流式思考/尾文本/流式块

class _StreamingThinking extends StatefulWidget {
  const _StreamingThinking({required this.text, this.collapsed = false});

  final String text;

  /// 正文已开始流式：思考收成一行摘要（Trae 口径：答起来后
  /// 推理退为弱化旁注），不再与正文同时占大块版面。
  final bool collapsed;

  @override
  State<_StreamingThinking> createState() => _StreamingThinkingState();
}

class _StreamingThinkingState extends State<_StreamingThinking> {
  /// 用户手动点开摘要回看推理：摘要化之后此前完全不可逆，长推理
  /// 一旦被正文顶掉就看不到了。正文再次开始时复位（跟随流式节奏）。
  bool _manualExpand = false;
  final ScrollController _scroll = ScrollController();

  @override
  void didUpdateWidget(covariant _StreamingThinking oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.collapsed != widget.collapsed) _manualExpand = false;
    // 手动展开回看时推理仍在流式增长：停在底部才继续跟随（与流式尾块
    // 同口径），用户上翻读旧推理时不把视口拽回去。
    if (_manualExpand && widget.text != oldWidget.text && _atTail()) {
      _scrollToTail();
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  /// 是否停在底部：尚不可滚动（首帧/内容未超高）视为停在底部。
  bool _atTail() {
    if (!_scroll.hasClients) return true;
    final pos = _scroll.position;
    if (pos.maxScrollExtent <= 0) return true;
    return shouldFollowStreamForTest(pos.maxScrollExtent, pos.pixels);
  }

  void _scrollToTail() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  void _toggle() {
    setState(() => _manualExpand = !_manualExpand);
    if (_manualExpand) _scrollToTail();
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    // 连续空行先折叠（模型步间换行累积），否则普通 Text 逐行渲染
    // 流式尾段会拉出大段空白；与完成后 MarkdownBody 口径对齐。
    final compact = AgentRunner.compactBlankLines(widget.text);
    final lines = compact.split('\n');
    // 手动展开回看：与 ThinkingBlock 展开口径一致，全文可见
    // （容器限高 220 滚动，长推理不撑屏）。
    final summaryOnly = widget.collapsed && !_manualExpand;
    // T3：折叠/思考中态=透明单行（Trae「ⓘ 思考 ›」口径，无卡片面/无尾部
    // 预览/无渐隐）；手动展开态=panelHover 卡（与 ThinkingBlock 展开同款）。
    final header = InkWell(
      onTap: widget.collapsed ? _toggle : null,
      borderRadius: BorderRadius.circular(6),
      child: Row(
        children: [
          // T4：活跃思考（正文未开始）用转动进度环替代静态 info 图标，
          // 对齐 Trae「思考中」spinner；折叠摘要/手动回看仍用 info+chevron。
          if (widget.collapsed)
            Icon(
              Icons.info_outline_rounded,
              size: 13,
              color: colors.textMuted,
            )
          else
            SizedBox(
              width: 13,
              height: 13,
              child: CircularProgressIndicator(
                strokeWidth: 1.6,
                color: colors.textMuted,
              ),
            ),
          const SizedBox(width: 4),
          Expanded(
            child: Text(
              widget.collapsed ? '已思考 · ${lines.length} 行' : '思考中',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: colors.textMuted,
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          // 摘要态给展开入口：推理内容还能回看；思考中不可展开无箭头。
          if (widget.collapsed)
            Icon(
              _manualExpand
                  ? Icons.expand_less_rounded
                  : Icons.expand_more_rounded,
              size: 15,
              color: colors.textMuted,
            ),
        ],
      ),
    );
    if (summaryOnly) {
      return Padding(
        key: const ValueKey('streamingThinkingBlock'),
        padding: const EdgeInsets.only(bottom: 8),
        child: header,
      );
    }
    if (widget.collapsed) {
      // 手动展开回看：panelHover 卡 + 全文（容器限高 220 滚动）。
      return Container(
        key: const ValueKey('streamingThinkingBlock'),
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: colors.panelHover,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            header,
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 220),
                child: Scrollbar(
                  controller: _scroll,
                  thumbVisibility: true,
                  child: SingleChildScrollView(
                    controller: _scroll,
                    padding: const EdgeInsets.only(right: 6),
                    child: SizedBox(
                      width: double.infinity,
                      child: SelectableText(
                        compact,
                        style: TextStyle(
                          color: colors.textSecondary,
                          fontSize: 12,
                          height: 1.45,
                          fontStyle: FontStyle.italic,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    }
    // 思考中（正文未开始）：透明单行「ⓘ 思考中」——Trae 流式期同样只露
    // 一行提示，推理全文通过「已思考」摘要回看。
    return Padding(
      key: const ValueKey('streamingThinkingBlock'),
      padding: const EdgeInsets.only(bottom: 8),
      child: header,
    );
  }
}

/// 运行中流式正文：与最终气泡同口径的 Markdown 全量渲染（流式期间
/// 反引号/列表/粗体即时呈现，不再"答完才变样"；尾部截断与顶部
/// 渐暗遮罩随移除，避免流式期与完成态口径不一致）。
class _StreamingTailText extends StatefulWidget {
  const _StreamingTailText({required this.text});

  final String text;

  @override
  State<_StreamingTailText> createState() => _StreamingTailTextState();
}

class _StreamingTailTextState extends State<_StreamingTailText> {
  // 节流（D1）：每 delta 全量 Markdown 解析为 O(n²)。80ms 窗口内复用上次
  // 全文解析结果，仅尾增量以纯文本呈现；窗口到期或文本回缩时全量重解析。
  static const Duration _throttleWindow = Duration(milliseconds: 80);
  String? _parsedText;
  DateTime? _parsedAt;
  Timer? _throttleTimer;

  @override
  void dispose() {
    _throttleTimer?.cancel();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant _StreamingTailText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.text == oldWidget.text) return;
    final parsed = _parsedText;
    final at = _parsedAt;
    // 文本回缩/清空或已超窗口：下一次 build 全量重解析（清节流态）。
    if (parsed == null ||
        at == null ||
        !widget.text.startsWith(parsed) ||
        DateTime.now().difference(at) >= _throttleWindow) {
      _parsedText = null;
      _throttleTimer?.cancel();
      return;
    }
    // 窗口内：排到期回调触发全量重解析（尾增量纯文本先行可见）。
    _throttleTimer ??= Timer(_throttleWindow, () {
      _throttleTimer = null;
      if (mounted) setState(() {});
    });
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final text = widget.text;
    // 连续空行折叠为单个段落间隔：普通 Text 逐行保留空行，
    // 多工具轮次累积的 3~12 行空行会渲染成大段空白（完成后
    // MarkdownBody 会折叠，口径不一致即"流时间隙大、答完又正常"）。
    final compact = AgentRunner.compactBlankLines(text);
    final lines = compact.split('\n');
    while (lines.isNotEmpty && lines.last.trim().isEmpty) {
      lines.removeLast();
    }
    // 全量渲染：与最终气泡同口径，流式期与完成态一致。
    final body = lines.join('\n');
    // 节流尾增量：窗口内复用上次解析全文，新增尾段纯文本即时呈现。
    final parsed = _parsedText;
    final throttled =
        parsed != null && body.startsWith(parsed) && body != parsed;
    if (!throttled) {
      _parsedText = body;
      _parsedAt = DateTime.now();
    }
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: colors.panelHover,
        borderRadius: BorderRadius.circular(10),
      ),
      child: SizedBox(
        width: double.infinity,
        child: throttled
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  MarkdownBody(
                    data: linkifyChatFileRefs(
                      parsed,
                      rootPath: chatFileLinkRootPath(context),
                    ),
                    softLineBreak: true,
                    styleSheet: _chatMarkdownStyle(context, colors),
                    builders: chatCodeBlockBuilders(),
                    onTapLink: (_, href, _) => openChatFileLink(context, href),
                  ),
                  Text(
                    body.substring(parsed.length),
                    style: TextStyle(
                      color: colors.textPrimary,
                      fontSize: 13,
                      height: 1.45,
                    ),
                  ),
                ],
              )
            : MarkdownBody(
                data: linkifyChatFileRefs(
                  body,
                  rootPath: chatFileLinkRootPath(context),
                ),
                softLineBreak: true,
                styleSheet: _chatMarkdownStyle(context, colors),
                builders: chatCodeBlockBuilders(),
                // 同助手气泡：流式期文件引用即可点跳转（myide-open scheme）。
                onTapLink: (_, href, _) => openChatFileLink(context, href),
              ),
      ),
    );
  }
}

/// 流式跟随阈值：距底在此范围内视为"停在底部"，尾块增长继续贴底；
/// 上翻超过即不打断阅读（比新消息滚底的 600px 更紧：流式每 delta 都会
/// 增长，松阈值会把刚上翻一点的用户又拽回去）。
const double streamFollowThreshold = 80;

/// 是否跟随流式增长：内容可滚且距底不超过阈值。
bool shouldFollowStreamForTest(double maxScrollExtent, double pixels) =>
    maxScrollExtent > 0 && (maxScrollExtent - pixels) <= streamFollowThreshold;

/// D2：流式尾块独立子树——外层面板 build 不再监听裸 runner（流式期间每
/// delta notifyListeners），尾块内容改由本槽内的 AnimatedBuilder(runner)
/// 消费：delta 只重建尾块自身，气泡列表/头部/输入区不重建。
/// 会话空闲时渲染零高占位（槽位常驻列表尾，separator 由分片列表收敛，
/// 上边距由本槽在可见时自带，视觉与拆分前一致）。
class _StreamingTailSlot extends StatelessWidget {
  const _StreamingTailSlot({
    required this.runner,
    required this.sessionId,
    required this.tasks,
    this.controller,
  });

  final AgentRunner runner;
  final String sessionId;
  final ConversationTasksModel tasks;

  /// 主聊天滚动控制器：尾块每个 delta 都长高，用户停在底部时必须继续
  /// 贴底，否则新内容把自己顶���视口（此前只有"新消息"才滚底）。
  final ScrollController? controller;

  /// 尾块增长后，若用户仍停在底部则贴底跟随。
  /// 在帧末执行：本帧布局完成后 maxScrollExtent 才是新值。
  void _followStreamTail() {
    final ctl = controller;
    if (ctl == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!ctl.hasClients) return;
      final pos = ctl.position;
      if (!shouldFollowStreamForTest(pos.maxScrollExtent, pos.pixels)) return;
      ctl.jumpTo(pos.maxScrollExtent);
    });
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: runner,
      builder: (context, _) {
        if (!runner.isSessionRunning(sessionId)) {
          return const SizedBox.shrink();
        }
        _followStreamTail();
        return Padding(
          padding: const EdgeInsets.only(top: 12),
          child: StreamingBlock(
            reasoning: runner.streamReasoningOf(sessionId),
            content: runner.streamContentOf(sessionId),
            tool: runner.currentToolOf(sessionId),
            subAgents: runner
                .activeSubagentEntriesOf(sessionId)
                .map(
                  (e) => (
                    task: e.task,
                    step: e.step,
                    startedAt: e.startedAt,
                    running: true,
                  ),
                )
                .toList(),
            commands: runner
                .turnCommandsOf(sessionId)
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
            // T1：流式实时工具活动计数（runner 桶驱动，每次工具结果通知重建）。
            toolCounts: runner.toolActivityOf(sessionId),
            tasks: tasks,
          ),
        );
      },
    );
  }
}

class StreamingBlock extends StatelessWidget {
  const StreamingBlock({
    super.key,
    required this.reasoning,
    required this.content,
    required this.tool,
    this.subAgents = const [],
    this.commands = const [],
    // T1：流式实时工具活动计数（reads/searches/computers/browsers）。
    this.toolCounts = const {},
    this.tasks,
  });

  final String reasoning;
  final String content;
  final String? tool;
  final ConversationTasksModel? tasks;

  /// 运行中子 Agent 嵌套行：任务标题 + 实时动态常显主列表。
  final List<({String task, String step, DateTime? startedAt, bool running})>
  subAgents;

  /// 运行中已执行的命令轨迹：命令常显主列表、输出默认折叠。
  final List<
    ({
      String command,
      String output,
      bool ok,
      int? exitCode,
      List<String> imageRefs,
      bool background,
    })
  >
  commands;

  /// T1：流式实时工具活动计数（Trae「已使用了 N 次电脑控制」累计行）。
  final Map<String, int> toolCounts;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    // 稳定 key 只需算一次：每帧对每个子 Agent 重算整表是 O(n²)。
    final subAgentKeys = subAgentCardKeysForTest([
      for (final s in subAgents) s.task,
    ]);
    // D11：与气泡同口径——maxWidth 随面板宽自适应（≤560）。
    return LayoutBuilder(
      builder: (context, box) {
        final maxWidth = chatBubbleMaxWidthForTest(box.maxWidth);
        return Align(
          alignment: Alignment.centerLeft,
          child: Container(
            constraints: BoxConstraints(maxWidth: maxWidth),
            padding: EdgeInsets.zero,
            decoration: const BoxDecoration(
              color: Colors.transparent,
              borderRadius: BorderRadius.all(Radius.circular(12)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (tasks != null)
                  ConversationCurrentTaskSummary(model: tasks!),
                if (reasoning.isEmpty &&
                    content.isEmpty &&
                    (tool == null || tool!.isEmpty) &&
                    subAgents.isEmpty &&
                    commands.isEmpty)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(
                        width: 12,
                        height: 12,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: colors.accent,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        '思考中',
                        style: TextStyle(color: colors.textMuted, fontSize: 12),
                      ),
                    ],
                  ),
                // 运行中主 Agent 思考：正文未开始时展示尾部内容，正文一开始
                // 就收成一行摘要（不与正文争版面）。
                if (reasoning.isNotEmpty)
                  _StreamingThinking(
                    text: reasoning,
                    collapsed: content.isNotEmpty,
                  ),
                if (content.isNotEmpty) _StreamingTailText(text: content),
                // 子 Agent 嵌套行：任务标题 + 实时动态，主列表常显。
                // 与气泡内同款卡共用稳定 key（任务名+同名序号）：并行同名
                // 任务各有身份，增量刷新时展开态不错挂到别的任务上。
                for (final (i, sub) in subAgents.indexed)
                  _SubAgentBlock(
                    key: subAgentKeys[i],
                    task: sub.task,
                    step: sub.step,
                    startedAt: sub.startedAt,
                    running: sub.running,
                  ),
                // 已执行的命令轨迹：4 条以上默认折叠为前 4 条，可展开。
                // H13：运行中流式块不提供 Rerun（会话在途）。
                CommandsGroup(commands: commands),
                // T1：流式实时工具活动累计行（Trae「已使用了 N 次电脑控制」
                // 口径）——非零组才渲染，置于命令组与在途工具行之间。
                if (toolCounts.values.any((v) => v > 0))
                  ToolSummaryRow(counts: toolCounts),
                // 子 Agent 在途时工具行会写成「子 Agent 调研中：…」，
                // 与上方子 Agent 卡重复；有卡时只保留卡。
                if (tool != null &&
                    tool!.isNotEmpty &&
                    !(subAgents.isNotEmpty && tool!.startsWith('子 Agent'))) ...[
                  const SizedBox(height: 8),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const SizedBox(
                        width: 12,
                        height: 12,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          tool!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: colors.textMuted,
                            fontSize: 11.5,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

extension _AiPanelSendExt on _AiPanelState {
  /// B1-6：Plan→Act 一键延续——仅 plan 模式正常完成的本条（最后一条）
  /// assistant 消息挂"切到 Agent 执行此方案"；辨识走 planCompletedForExecute
  /// （模式+完成态），点击回调 setMode(agent)+发送执行指令，
  /// 不重写历史：方案本体仍是上方 assistant 消息（模型上下文原样在场），
  /// 新轮只追加一条 user 执行指令，模型带着已有上下文直接执行、不重复
  /// 调研；写文件/执行命令仍走现行审批。

  Future<void> _executePlanWithAgent({required String sessionId}) async {
    final chats = ChatScope.of(context);
    // 按钮挂在哪条消息上就该送回哪条会话；活跃会话已切走则忽略点击。
    if (chats.active?.id != sessionId) return;
    final runner = _agentOf(context);
    // A1-1：Plan→Act 切换按本会话写桶，不影响并行会话。
    runner.setMode(AgentMode.agent, sessionId: sessionId);
    // 执行指令：引用上方方案而非重拼全文（历史即方案本体）。
    _controller.text = planExecuteInstruction();
    await _sendMessage();
  }

  /// H13 命令块 Rerun：把命令文本回灌对话发送链重跑（会话空闲守卫在
  /// 调用侧；此处复用 _sendMessage 的入账/审批/落盘全链路）。
  /// 断点续跑：从中断轮的首个未完成的工具调用重放后续跑（Cline task
  /// resume 口径）。复用 _sendMessage 同源的 provider/model/rootPath 解析
  /// 与 settings.providersRaw；本次续跑不新增用户消息，落点经
  /// runner.resumeSession → run(resumeCheckpoint) 进入轮次结构。
  Future<void> _resumeChatFromInterruption({required String sessionId}) async {
    final chats = ChatScope.of(context);
    if (chats.active?.id != sessionId) return;
    final settings = SettingsScope.of(context);
    final runner = _agentOf(context);
    final provider = _resolveProvider(settings);
    final model = provider == null ? null : _resolveModel(settings, provider);
    if (provider == null || model == null) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('请先在设置勾选要启用的模型')));
      return;
    }
    final messenger = ScaffoldMessenger.of(context);
    final started = await runner.resumeSession(
      sessionId: sessionId,
      provider: provider,
      model: model,
      rootPath: WorkspaceScope.of(context).rootPath,
      providers: settings.providersRaw
          .map((e) => AiProviderConfig.fromJson(e))
          .toList(),
    );
    if (!mounted) return;
    if (!started) {
      messenger.showSnackBar(const SnackBar(content: Text('没有可继续的中断内容')));
    }
  }

  Future<void> _rerunChatCommand({
    required String sessionId,
    required String command,
  }) async {
    final chats = ChatScope.of(context);
    if (chats.active?.id != sessionId) return;
    if (command.trim().isEmpty) return;
    _controller.text = command;
    await _sendMessage();
  }

  /// 「在终端打开」：打开底部终端页签并把命令预填到输入行。
  /// 刻意不自动执行：终端回车仍走 sendCommand 同一策略门（.my_ide 永拒、
  /// 高危命令拒），审批语义不被 UI 入口旁路。
  void _openCommandInTerminal(String command) {
    final text = command.trim();
    if (text.isEmpty) return;
    final shell = context.findAncestorStateOfType<_IdeShellState>();
    if (shell == null) return;
    shell.openTerminalWithCommand(text);
  }

  /// T-QUEUE：会话在途时把追问排进队列（轮末自动接着发）。
  /// 附件上下文折叠进排队文本（保持顺序语义）；图片不随排队文本送
  /// （图片桶由 Vision 模型链路在轮末 drain 时按标记续传，且排队 UI 不
  /// 展示图片）——有图片时保留在输入框，避免用户误以为已随本条发出。
  Future<void> _enqueueWhileRunning({
    required AgentRunner runner,
    required String sessionId,
    required String text,
  }) async {
    final messenger = ScaffoldMessenger.of(context);
    final attachments = List<_PendingAttachment>.from(_attachments);
    final attachmentCtx = attachments.isEmpty
        ? ''
        : await _composeAttachmentContext(attachments);
    if (!mounted) return;
    final visibleText = text.isEmpty
        ? (attachments.isNotEmpty ? '（见附件）' : '')
        : text;
    final queued = attachmentCtx.isEmpty
        ? visibleText
        : (visibleText.isEmpty
              ? attachmentCtx
              : '$visibleText\n\n$attachmentCtx');
    if (queued.trim().isEmpty) return;
    final depth = runner.queueMessage(queued, sessionId: sessionId);
    // depth==0：入队被拒（会话已删除等）——不能清输入框，否则消息静默
    // 消失且提示「已排队（第 0 条）」自相矛盾。保留草稿让用户改投。
    if (depth == 0) {
      messenger.showSnackBar(
        const SnackBar(content: Text('排队失败：会话已不可用，内容保留在输入框')),
      );
      return;
    }
    final keepImages = _images.isNotEmpty;
    _controller.clear();
    panelSetState(() {
      _attachments.clear();
    });
    final tip = keepImages
        ? '已排队（第 $depth 条，本轮结束后发送）；${_images.length} 张图片保留在输入框，请在下一条发送'
        : '已排队（第 $depth 条），将在本轮结束后发送';
    messenger.showSnackBar(SnackBar(content: Text(tip)));
  }

  /// 发送被放弃（准备窗口内会话已切换/项目已关）时把草稿放回输入区：
  /// 文本回填控制器（光标落尾），附件与图片并回列表。已发出的调用不走
  /// 此路径，不会重复发送。
  void _restoreAbandonedDraft(
    String text, {
    required List<_PendingImage> images,
    required List<_PendingAttachment> attachments,
  }) {
    if (!mounted) return;
    if (text.isNotEmpty && _controller.text.isEmpty) {
      _controller.text = text;
      _controller.selection = TextSelection.collapsed(offset: text.length);
    }
    panelSetState(() {
      if (_images.isEmpty) _images.addAll(images);
      if (_attachments.isEmpty) _attachments.addAll(attachments);
    });
  }

  /// 等会话本轮收尾（取消是协作式的，requestCancel 只置标记）。
  /// 轮询 isSessionRunning，超时兜底防取消不响应时永久挂起输入。
  Future<void> _awaitSessionIdle(
    AgentRunner runner,
    String sessionId, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (runner.isSessionRunning(sessionId) &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  Future<void> _sendMessage() async {
    final text = _controller.text.trim();
    if (text.isEmpty && _images.isEmpty && _attachments.isEmpty) return;
    final chats = ChatScope.of(context);
    final settings = SettingsScope.of(context);
    final runner = _agentOf(context);
    final workspace = WorkspaceScope.of(context);
    // R5-01：未选中对话时退化为全局 running；选中对话只看本对话是否在途，
    // 空闲对话可并行发送（同文件写由 AgentTools 文件锁串行）。
    final activeId = chats.active?.id;
    if (activeId == null) {
      if (runner.running) return;
    } else if (runner.isSessionRunning(activeId)) {
      // T-QUEUE：会话在途——按设置模式处理（Trae 排队对话口径）：
      // - 'queue'（默认）：追问入队，本轮结束后自动接着发（排队条可取消）；
      // - 'interrupt'：立即打断当前轮，本条立即发送。
      final queueMode = settings.getString('chat.queueMode') ?? 'queue';
      if (queueMode == 'interrupt') {
        // 打断但保留已排队追问（不静默丢弃）。
        runner.requestCancel(sessionId: activeId, keepQueue: true);
        // 取消是协作式的：在途轮还在跑时直接 run 会被入队（run 入口同会话
        // 判在途即 queueMessage），而被取消的轮在 drain 之前就 break，本条
        // 会滞留到下一次 run 的轮末才发送。因此先等本轮收尾再发。
        await _awaitSessionIdle(runner, activeId);
        if (!mounted) return;
      } else {
        await _enqueueWhileRunning(
          runner: runner,
          sessionId: activeId,
          text: text,
        );
        return;
      }
    }
    if (!workspace.hasWorkspace) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('请先打开项目再对话')));
      return;
    }
    if (chats.active == null) {
      await chats.newChat();
    }
    if (!mounted) return;
    // D3：发送准备窗口（编辑器保存→saveAllDirtyTabs→flushUnmountedDrafts
    // →checkpoint→附件上下文读文件→图片资产落盘）存在多个可秒级阻塞
    // await，此窗口 _aiRunnerRunning 尚未置位、guardAiRunning 不拦：切项目
    // loadForProject 置 _activeId=null 会让下方 chats.active! 抛 null-check；
    // 删空闲会话会让 active 指向下一会话、消息/附件串进错误会话。入口
    // （newChat 收敛后）快照活动会话 id，runner.run 前复检，会话已变则
    // 放弃本轮（与 code_editor_save F2 的 pathAtStart 同口径）。
    final sessionAtStart = chats.active?.id;
    final provider = _resolveProvider(settings);
    final model = provider == null ? null : _resolveModel(settings, provider);
    if (provider == null || model == null) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('请先在设置勾选要启用的模型')));
      return;
    }

    // 下一轮开始前：先存当前编辑器，再存其余脏 tab，全部落盘后记一次 user-edit（无变化则跳过）。
    // scope 引用在 await 前取：后续 async gap 不再触碰 context。
    final checkpoints = CheckpointScope.of(context);
    try {
      final shell = context.findAncestorStateOfType<_IdeShellState>();
      final editor = shell?._editorKey.currentState;
      if (editor != null && editor.isDirty) {
        await editor.save();
      }
      if (!mounted) return;
      await workspace.saveAllDirtyTabs();
      if (!mounted) return;
      if (workspace.dirtyPaths().isNotEmpty) {
        // 未挂载缓冲已落侧车不丢：先把无 handler 的内存稿落盘再记快照。
        await workspace.flushUnmountedDrafts();
      }
      if (!mounted) return;
      await checkpoints.checkpoint(message: '用户编辑', kind: 'user-edit');
    } catch (_) {}
    if (!mounted) return;

    final images = List<_PendingImage>.from(_images);
    final attachments = List<_PendingAttachment>.from(_attachments);
    final attachmentCtx = await _composeAttachmentContext(attachments);
    final visibleText = text.isEmpty
        ? (images.isNotEmpty && attachments.isEmpty
              ? '（见附图）'
              : (attachments.isNotEmpty ? '（见附件）' : ''))
        : text;
    final userText = attachmentCtx.isEmpty
        ? visibleText
        : (visibleText.isEmpty
              ? attachmentCtx
              : '$visibleText\n\n$attachmentCtx');
    // R8-1：clear前mounted重检——_composeAttachmentContext内有文件IO，
    // 此间面板dispose后_controller已释放，clear直接打已释放对象抛错。
    // 此前mounted检查在clear之后，无效。
    if (!mounted) return;
    _controller.clear();
    if (!mounted) return;
    panelSetState(() {
      _images.clear();
      _attachments.clear();
    });
    // D3：runner.run 前复检活动会话——准备窗口内切项目/删会话时放弃本轮，
    // 不抛 null-check，也不把消息/附件串进切换后的错误会话。
    final active = chats.active;
    if (active == null || active.id != sessionAtStart) {
      // 草稿已清、本轮又没发出：原样回填输入框与附件，否则用户刚打的内容
      // 在切会话的一瞬间无声消失（发送被放弃等于没发送）。
      _restoreAbandonedDraft(text, images: images, attachments: attachments);
      return;
    }
    final sessionId = active.id;
    // 图片资产化：dataUrl 只做内存传输，落盘与送模型前统一转 `asset:` 引用；
    // Runner 内按引用解析回 dataUrl，chats/*.json 体积不再随 base64 膨胀。
    final imageRefs = <String>[];
    final imageUrlsForModel = <String>[];
    if (model.supportsVision && images.isNotEmpty) {
      for (final img in images) {
        try {
          final ref = await chats.saveChatImageAsset(
            sessionId: sessionId,
            bytes: img.bytes,
            mime: img.mime,
          );
          imageRefs.add(ref);
          imageUrlsForModel.add(img.dataUrl);
        } catch (_) {
          // 资产落盘失败时退化为内存 dataUrl：本轮可用，历史不再保留该图。
          imageUrlsForModel.add(img.dataUrl);
        }
      }
    }
    if (!mounted) return;
    final rootPath = WorkspaceScope.of(context).rootPath;
    await runner.run(
      sessionId: sessionId,
      userText: userText.isEmpty ? '（见附图）' : userText,
      provider: provider,
      model: model,
      rootPath: rootPath,
      providers: settings.providersRaw
          .map((e) => AiProviderConfig.fromJson(e))
          .toList(),
      imageDataUrls: imageUrlsForModel,
      imageRefsForStorage: imageRefs,
    );
  }
}
