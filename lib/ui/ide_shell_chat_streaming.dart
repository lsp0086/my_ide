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

  /// 思考进行中手动收起：正文还没开始，长推理一直占版面会顶掉正文
  /// 与底部进度；收起后只剩一行「思考中 · N 行」，随时可点开重看。
  bool _activeCollapsed = false;
  final ScrollController _scroll = ScrollController();

  @override
  void didUpdateWidget(covariant _StreamingThinking oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.collapsed != widget.collapsed) {
      _manualExpand = false;
      _activeCollapsed = false;
    }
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

  /// 思考进行中的收起/展开（正文未开始）。
  void _toggleActive() {
    setState(() => _activeCollapsed = !_activeCollapsed);
    if (!_activeCollapsed) _scrollToTail();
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
    // 思考中：默认展开看原文，用户可收起成一行摘要。
    final activeFolded = !widget.collapsed && _activeCollapsed;
    // T3：折叠/思考中态=透明单行（Trae「ⓘ 思考 ›」口径，无卡片面/无尾部
    // 预览/无渐隐）；手动展开态=panelHover 卡（与 ThinkingBlock 展开同款）。
    final header = InkWell(
      // 两态都能点：思考中可收起/再展开，正文开始后摘要可点开回看。
      onTap: widget.collapsed ? _toggle : _toggleActive,
      borderRadius: BorderRadius.circular(8),
      child: Row(
        children: [
          // T4：活跃思考（正文未开始）用转动进度环替代静态 info 图标，
          // 对齐 Trae「思考中」spinner；折叠摘要/手动回看仍用 info+chevron。
          if (widget.collapsed)
            Icon(
              Icons.psychology_rounded,
              size: 13,
              color: colors.textSecondary,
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
              widget.collapsed
                  ? '已思考 · ${lines.length} 行'
                  : (activeFolded ? '思考中 · ${lines.length} 行' : '思考中'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: colors.textSecondary,
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          // 展开/收起入口：摘要态（回看）与思考中（先收起）都给箭头，
          // 否则"点标题没反应"，长推理只能一直占版面。
          Icon(
            (widget.collapsed ? _manualExpand : !activeFolded)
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
        child: Container(
          decoration: BoxDecoration(
            color: colors.panelHover.withValues(alpha: 0.5),
            borderRadius: BorderRadius.circular(8),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          child: header,
        ),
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
                      child: chatCopyableText(
                        context,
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
    if (activeFolded) {
      // 思考中手动收起：只剩一行（不占版面，正文/进度不被顶掉）。
      return Padding(
        key: const ValueKey('streamingThinkingBlock'),
        padding: const EdgeInsets.only(bottom: 8),
        child: Container(
          decoration: BoxDecoration(
            color: colors.panelHover.withValues(alpha: 0.35),
            borderRadius: BorderRadius.circular(8),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          child: header,
        ),
      );
    }
    // 思考中（正文未开始）：标题行 + 推理尾部内容（限高滚动、跟随底部），
    // 用户能直接看到模型正在推什么。此前这里只露一行「思考中」，思考全文
    // 要等正文开始后点「已思考」才看得到，体感是"模型只有一行状态、没有
    // 思考"。正文一开始就切回折叠摘要（不与正文争版面）。
    return Container(
      key: const ValueKey('streamingThinkingBlock'),
      margin: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          header,
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 180),
              child: Scrollbar(
                controller: _scroll,
                thumbVisibility: true,
                child: SingleChildScrollView(
                  controller: _scroll,
                  padding: const EdgeInsets.only(right: 6),
                  child: SizedBox(
                    width: double.infinity,
                    child: chatCopyableText(
                      context,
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
    // 透明直排（与历史气泡正文同口径）：工具调用才成卡，正文不铺灰底，
    // 避免"流式时在灰卡里、答完变回无底"的跳变。
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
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
                    // 与历史气泡同口径：交给外层 SelectionArea 统一管选区，
                    // 自己不开可选性（否则拖过边界就断）。
                    selectable: false,
                    styleSheet: _chatMarkdownStyle(context, colors),
                    builders: appMarkdownBuilders(context, colors),
                    inlineSyntaxes: appInlineSyntaxes(),
                    onTapLink: (_, href, _) => openChatFileLink(context, href),
                  ),
                  chatCopyableText(
                    context,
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
                selectable: false,
                styleSheet: _chatMarkdownStyle(context, colors),
                builders: appMarkdownBuilders(context, colors),
                inlineSyntaxes: appInlineSyntaxes(),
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
                    thought: e.thought,
                    output: e.output,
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
            readFiles: runner.readFilesOf(sessionId),
            searchQueries: runner.searchQueriesOf(sessionId),
            changedFiles: runner.changedFilesOf(sessionId),
            parts: runner.streamPartsOf(sessionId),
            tasks: tasks,
            // 流中断重试也算"重试中"：进度行据此报「第 N 次重试」。
            retrying:
                runner.isRetryingSession(sessionId) ||
                runner.streamRetryAttemptOf(sessionId) > 0,
            // 接续轮不画归属头：只认整轮重试（请求层重发仍属同一条新回答，
            // 头部照常画）。
            continuesPrevious: runner.isRetryingSession(sessionId),
            retryAttempt: runner.streamRetryAttemptOf(sessionId),
            phaseStartedAt: runner.phaseStartedAtOf(sessionId),
            turnStartedAt: runner.turnStartedAtOf(sessionId),
          ),
        );
      },
    );
  }
}

/// 运行中进度行：spinner + 阶段文案 + 秒级计时（每 1s 自刷新）。
/// 只在会话在途期间挂载；文案由 [runProgressLabelForTest] 统一生成，
/// 本控件只负责"现在几点"和重绘，不判断阶段。
class RunProgressLine extends StatefulWidget {
  const RunProgressLine({
    super.key,
    required this.retrying,
    required this.tool,
    required this.subAgentCount,
    required this.hasReasoning,
    required this.hasContent,
    required this.toolCalls,
    this.commandActivity = false,
    this.retryAttempt = 0,
    this.phaseStartedAt,
    this.turnStartedAt,
  });

  final bool retrying;
  final String? tool;
  final int subAgentCount;
  final bool hasReasoning;
  final bool hasContent;
  final int toolCalls;

  /// 本轮已执行过命令（纯 run_command 轮次也属"已有活动"，不进轮首文案）。
  final bool commandActivity;

  /// 流中断自动重试的当前次数（0=未在重试）；>0 时进度行报「第 N 次重试」。
  final int retryAttempt;
  final DateTime? phaseStartedAt;
  final DateTime? turnStartedAt;

  @override
  State<RunProgressLine> createState() => _RunProgressLineState();
}

class _RunProgressLineState extends State<RunProgressLine> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    // 只在有计时基准时才需要秒级重绘：无基准（异常路径）静态一行即可。
    if (widget.phaseStartedAt != null || widget.turnStartedAt != null) {
      _tick = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    }
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final now = DateTime.now();
    int ms(DateTime? since) => since == null
        ? 0
        : now.difference(since).inMilliseconds.clamp(0, 86400000);
    final label = runProgressLabelForTest(
      retrying: widget.retrying,
      tool: widget.tool,
      subAgentCount: widget.subAgentCount,
      hasReasoning: widget.hasReasoning,
      hasContent: widget.hasContent,
      toolCalls: widget.toolCalls,
      phaseMs: ms(widget.phaseStartedAt),
      turnMs: ms(widget.turnStartedAt),
      commandActivity: widget.commandActivity,
      retryAttempt: widget.retryAttempt,
    );
    return Padding(
      key: const ValueKey('runProgressLine'),
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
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
          Flexible(
            child: ShimmerStatusText(
              label,
              style: TextStyle(color: colors.textMuted, fontSize: 12),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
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
    // 有序片段：运行中按步交织 思考/正文/命令；空则回退三块聚合。
    this.parts = const [],
    // T1：流式实时工具活动计数（reads/searches/computers/browsers）。
    this.toolCounts = const {},
    this.readFiles = const [],
    this.searchQueries = const [],
    // 本轮已更改的文件：对话流最底部逐条「已更改 xxx」。
    this.changedFiles = const [],
    this.phaseStartedAt,
    this.turnStartedAt,
    this.retryAttempt = 0,
    this.tasks,
    // 失败重试原位重跑：空态占位文案显示「重试中」。
    this.retrying = false,
    // R-RETRY-HEAD：失败重试的接续轮——运行中也不画「Agent」归属头，
    // 与历史气泡同口径（见 ChatBubble.showAssistantHeader）。
    this.continuesPrevious = false,
  });

  final String reasoning;
  final String content;
  final String? tool;
  final ConversationTasksModel? tasks;
  final bool retrying;
  final bool continuesPrevious;

  /// 运行中子 Agent 嵌套行：任务标题 + 实时动态常显主列表。
  /// thought/output 为子 Agent 累积的思考与正文——用户口径「子 Agent 思考
  /// 和输出也要显示」，不能只给一行「第 N 步调研中」。
  final List<
    ({
      String task,
      String step,
      String thought,
      String output,
      DateTime? startedAt,
      bool running,
    })
  >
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

  /// 有序片段（思考/正文/命令），步间交织渲染数据源；空回退三块。
  final List<ChatMessagePart> parts;

  /// 流中断自动重试次数（runner 侧写入，UI 只读）。
  final int retryAttempt;

  /// 进度行计时基准：当前阶段起点 / 本轮起点（runner 侧写入，UI 只读）。
  final DateTime? phaseStartedAt;
  final DateTime? turnStartedAt;

  /// T1：流式实时工具活动计数（Trae「已使用了 N 次电脑控制」累计行）。
  final Map<String, int> toolCounts;
  final List<String> readFiles;

  /// 本轮已更改（写/编辑/新建/删除/移动）的文件路径，用于底部
  /// 「已更改 xxx」行；空表示本轮还没改过文件。
  final List<String> changedFiles;

  /// 本轮搜索过的关键词（运行中实时桶）；searches 组展开逐行列出。
  final List<String> searchQueries;

  /// 按 [parts] 时序交织：思考 → 正文 → 命令；命令按下标引用 commands，
  /// 越界跳过。parts 为空时由调用方回退三块聚合渲染。
  /// parts 里是否已有非空思考段：没有时不重复渲染 reasoning 字符串。
  bool _hasThinkingPart() =>
      parts.any((p) => p.isThinking && (p.text ?? '').isNotEmpty);

  /// 正文是否已经开始（正文段 / content 任一非空）：决定思考块收成一行还是
  /// 展开显示——正文一开口，思考退为弱化旁注（Trae 口径）。
  bool _hasTextStarted() =>
      content.isNotEmpty ||
      parts.any((p) => p.isText && (p.text ?? '').isNotEmpty);

  List<Widget> _streamInterleaved() {
    final out = <Widget>[];
    for (final part in parts) {
      if (part.isThinking) {
        final t = part.text ?? '';
        if (t.isNotEmpty) {
          out.add(_StreamingThinking(text: t, collapsed: _hasTextStarted()));
        }
      } else if (part.isText) {
        final t = part.text ?? '';
        if (t.isNotEmpty) out.add(_StreamingTailText(text: t));
      } else if (part.isCommand) {
        final idx = part.commandIndex;
        if (idx != null && idx >= 0 && idx < commands.length) {
          out.add(CommandsGroup(commands: [commands[idx]]));
        }
      }
    }
    return out;
  }

  /// 连续工具活动（流式）：命令组 + 只读摘要行。≥2 条目收进聚合卡，
  /// 与历史气泡同一套 [ConversationToolActivityCard] 收紧口径。
  List<Widget> _streamToolActivity(IdeColors colors) {
    final detail = <Widget>[
      if (commands.isNotEmpty) CommandsGroup(commands: commands),
      if (toolCounts.values.any((v) => v > 0))
        ToolSummaryRow(
          counts: toolCounts,
          readFiles: readFiles,
          searchQueries: searchQueries,
        ),
    ];
    if (detail.isEmpty) return const [];
    if (!ConversationToolActivityCard.shouldCollapseForTest(
      commands: commands.length,
      counts: toolCounts,
    )) {
      return detail;
    }
    return [
      ConversationToolActivityCard(
        summary: ConversationToolActivityCard.summaryOf(
          commands: commands.length,
          counts: toolCounts,
        ),
        detail: detail,
      ),
    ];
  }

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
                // 助手角色头：与历史气泡同款归属标识；重试接续轮省掉
                // （用户口径：重试不新增 Agent 图标，直接接在原对话后面）。
                if (!continuesPrevious)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 18,
                          height: 18,
                          decoration: BoxDecoration(
                            color: colors.accentSoft.withValues(alpha: 0.6),
                            borderRadius: BorderRadius.circular(5),
                          ),
                          child: Icon(
                            Icons.smart_toy_outlined,
                            size: 12,
                            color: colors.accent,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          'Agent',
                          style: TextStyle(
                            color: colors.textSecondary,
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                // 远程模型未返回的等待态底部提示（2026-12-22 用户诉求）：
                // 工具/子 Agent 在途时走下方专属行，不进本提示；其余等待
                // 分两态——本轮尚无命令/工具活动→「思考中」（轮首首请求），
                // 已有活动→「正在等待下一步」（上一步工具已回、在等模型下一
                // 步）。此前 commands/subAgents 非空即整行隐藏，run_command
                // 后等模型的窗口底部空白无提示。文字走 Trae 光效扫过口径
                // （ShimmerStatusText，取证见类注释）。
                // 有序片段交织优先：思考 → 正文 → 命令 按步穿插；
                // parts 为空（旧会话/兜底）回退思考块+正文块聚合。
                // 思考兜底：有的供应商（或工具/正文比思考先到的轮次）只在
                // reasoning 上给思考、parts 里没有 thinking 段，只渲染 parts
                // 会把整段思考丢掉，界面上只剩底部一行「模型思考中」。
                if (reasoning.isNotEmpty && !_hasThinkingPart())
                  _StreamingThinking(
                    text: reasoning,
                    collapsed: _hasTextStarted(),
                  ),
                if (parts.isNotEmpty) ..._streamInterleaved(),
                if (parts.isEmpty && content.isNotEmpty)
                  _StreamingTailText(text: content),
                // 子 Agent 嵌套行：任务标题 + 实时动态，主列表常显。
                // 与气泡内同款卡共用稳定 key（任务名+同名序号）：并行同名
                // 任务各有身份，增量刷新时展开态不错挂到别的任务上。
                for (final (i, sub) in subAgents.indexed)
                  _SubAgentBlock(
                    key: subAgentKeys[i],
                    task: sub.task,
                    step: sub.step,
                    thought: sub.thought,
                    output: sub.output,
                    startedAt: sub.startedAt,
                    running: sub.running,
                  ),
                // 连续工具活动：命令轨迹 + 只读摘要行。用户口径「多个连续
                // 调用工具应该收起来和任务清单一样」——条目 ≥2 收成一条
                // pill（运行中也会持续增长，展开后新命令就地可见）；单条直显。
                // H13：运行中流式块不提供 Rerun（会话在途）；交织模式命令
                // 已落在 parts 内，不再重复成组。
                if (parts.isEmpty) ..._streamToolActivity(colors),
                // 子 Agent 在途时工具行会写成「子 Agent 调研中：…」，
                // 与上方子 Agent 卡重复；有卡时只保留卡。
                // 在途工具行已并入下方进度行（同一件事只露一处：此前状态
                // 行与工具行按条件各显其一，长任务里常两处都说"在跑"或
                // 两处都不说）。
                //
                // R-PROGRESS-BOTTOM：进度行固定在最底部。它此前是流式块
                // 的第一块内容（紧跟 Agent 头），一旦思考/命令把内容顶长，
                // 用户视口停在底部就完全看不到那圈转——"agent 一直在跑"
                // 的体感全靠它。放末尾后：内容每长高一段，转圈和计时始终
                // 贴在最新输出下方。
                // 当前任务摘要也贴底部（与进度行同口径）：此前紧跟 Agent
                // 头，内容一长就被顶出视口，用户看不到"正在做哪一条"。
                // 顺序是摘要在上、进度行在下，两者合起来就是这次运行的状态。
                if (tasks != null)
                  ConversationCurrentTaskSummary(model: tasks!),
                RunProgressLine(
                  retrying: retrying,
                  tool: tool,
                  subAgentCount: subAgents.length,
                  hasReasoning:
                      reasoning.isNotEmpty ||
                      parts.any(
                        (p) => p.isThinking && (p.text ?? '').isNotEmpty,
                      ),
                  hasContent:
                      content.isNotEmpty ||
                      parts.any((p) => p.isText && (p.text ?? '').isNotEmpty),
                  toolCalls: toolCounts.values.fold<int>(0, (a, b) => a + b),
                  commandActivity: commands.isNotEmpty,
                  retryAttempt: retryAttempt,
                  phaseStartedAt: phaseStartedAt,
                  turnStartedAt: turnStartedAt,
                ),
                // 已更改文件行：紧贴进度行下方（对话流最底部），每改一个
                // 文件追加一行「已更改 xxx」；超过 4 条折成「另有 N 个」。
                if (changedFiles.isNotEmpty)
                  _changedFilesFooter(context, colors),
              ],
            ),
          ),
        );
      },
    );
  }

  /// 底部「已更改 xxx」行（用户口径：每次更改文件都加一行在最底下）。
  /// 只报本轮、按发生顺序；最新一条在最下方，超长列表折成计数前缀。
  Widget _changedFilesFooter(BuildContext context, IdeColors colors) {
    const shownMax = 4;
    final total = changedFiles.length;
    final shown = total > shownMax
        ? changedFiles.sublist(total - shownMax)
        : changedFiles;
    final hidden = total - shown.length;
    final lineStyle = TextStyle(color: colors.textMuted, fontSize: 12);
    return Padding(
      key: const ValueKey('changedFilesFooter'),
      padding: const EdgeInsets.only(bottom: 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (hidden > 0)
            Padding(
              padding: const EdgeInsets.only(left: 18, bottom: 1),
              child: chatCopyableText(
                context,
                '另有 $hidden 个文件已更改',
                style: lineStyle,
                maxLines: 1,
              ),
            ),
          for (final path in shown)
            Padding(
              padding: const EdgeInsets.only(bottom: 1),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.edit_outlined, size: 12, color: colors.textMuted),
                  const SizedBox(width: 4),
                  Flexible(
                    child: chatCopyableText(
                      context,
                      '已更改 $path',
                      style: lineStyle,
                      maxLines: 1,
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// 远程模型未返回等待态的底部提示文字：Trae 光效扫过（shimmer）。
///
/// 取证口径（任务清单「Trae 取证路径」2026-12-22，本机
/// ai-modules-chat/dist 3471.css `.task-sub-agent-header__subtitle--shimmer`）：
/// `linear-gradient(90deg, tertiary 0%, default 43.79%, tertiary 100%)` +
/// `background-size:200% 100%` + `background-clip:text` +
/// `@keyframes 0%{background-position:200% 0} to{-200% 0}`，3s linear infinite。
/// Flutter 等价：CSS 偏移 o=(容器宽-图宽)·p=-w·p，p 从 200%→-200% 即
/// o 从 -2w→+2w（亮斑自左向右）；总位移 4w 恰为 2w 图带的 2 个整周期，
/// 循环接缝无缝。渐变带外 LinearGradient 钳制到端色（两端同色），等价
/// CSS repeat 的平铺观感。亮斑位置 43.79%、周期 3s、线性匀速均照抄。
class ShimmerStatusText extends StatefulWidget {
  const ShimmerStatusText(
    this.text, {
    super.key,
    required this.style,
    this.maxLines,
    this.overflow,
  });

  final String text;
  final TextStyle style;

  /// 单行收敛（运行中进度行在窄面板带长工具名时会撑破，需省略号兜底）。
  final int? maxLines;
  final TextOverflow? overflow;

  @override
  State<ShimmerStatusText> createState() => _ShimmerStatusTextState();
}

class _ShimmerStatusTextState extends State<ShimmerStatusText>
    with SingleTickerProviderStateMixin {
  // Trae 同款：3s linear infinite（取证 @keyframes task-sub-agent-shimmer）。
  static const Duration _sweepDuration = Duration(seconds: 3);

  late final AnimationController _sweep = AnimationController(
    vsync: this,
    duration: _sweepDuration,
  )..repeat();

  @override
  void dispose() {
    _sweep.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return RepaintBoundary(
      child: AnimatedBuilder(
        animation: _sweep,
        builder: (context, child) {
          // 渐变带以文字实际宽度为基准（shaderCallback bounds），不走
          // LayoutBuilder——Row 内 maxWidth 是剩余可用宽而非文字宽。
          return ShaderMask(
            blendMode: BlendMode.srcIn,
            shaderCallback: (bounds) {
              final w = bounds.width;
              // o: -2w → +2w（t=0→1），亮斑自左向右扫过；2w 宽渐变带
              // 两端同色钳制，带外文字保持基色（等价 CSS repeat）。
              // 零宽（未布局完）时 dx=0、带宽 0，createShader 仍合法。
              final dx = w * (4.0 * _sweep.value - 2.0);
              return LinearGradient(
                begin: Alignment.centerLeft,
                end: Alignment.centerRight,
                colors: [
                  colors.textMuted,
                  colors.textPrimary,
                  colors.textMuted,
                ],
                stops: const [0.0, 0.4379, 1.0],
              ).createShader(Rect.fromLTWH(dx, 0, 2 * w, bounds.height));
            },
            child: child!,
          );
        },
        child: Text(
          widget.text,
          style: widget.style,
          maxLines: widget.maxLines,
          overflow: widget.overflow,
        ),
      ),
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
      final hint = _activeSelectionBlockedHint(settings);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(hint ?? '请先在设置勾选要启用的模型')));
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
    // T-ROUND-CFG：排队条目带上"按发送这一刻"选中的模型与模式——本条排队
    // 轮按它起跑；在途轮不受影响（它持有自己入轮时的配置快照）。
    final settingsForQueue = SettingsScope.of(context);
    final queuedProvider = _resolveProvider(settingsForQueue);
    final queuedModel = queuedProvider == null
        ? null
        : _resolveModel(settingsForQueue, queuedProvider);
    final queuedMode = runner.modeOfSession(sessionId);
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
    final depth = runner.queueMessage(
      queued,
      sessionId: sessionId,
      config: QueuedTurnConfig(
        provider: queuedProvider,
        model: queuedModel,
        mode: queuedMode,
      ),
    );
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
    final queuedConfig = <String>[
      if (queuedModel != null) queuedModel.displayName ?? queuedModel.id,
      if (queuedMode == AgentMode.plan)
        'Plan'
      else if (queuedMode == AgentMode.chat)
        'Chat'
      else
        'Agent',
    ].join(' · ');
    final tip = keepImages
        ? '已排队（第 $depth 条，本轮结束后用 $queuedConfig 发送）；'
              '${_images.length} 张图片保留在输入框，请在下一条发送'
        : '已排队（第 $depth 条），本轮结束后用 $queuedConfig 发送';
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

  /// 输入区是否有待发送内容（文本 / 图片 / 附件）。
  bool get _composerHasContent =>
      _controller.text.trim().isNotEmpty ||
      _images.isNotEmpty ||
      _attachments.isNotEmpty;

  /// 主操作（发送/停止键 + ⌘Enter）统一入口，对齐 Trae 口径：
  /// - 在途且无待发送内容 → 终止当前对话（保留排队追问）；
  /// - 其余情况 → 发送/按排队规则入队。
  /// 不再按 queue/interrupt 模式分流：有内容就发，空内容就停。
  void _primaryComposerAction() {
    final chats = ChatScope.of(context);
    final runner = _agentOf(context);
    final activeId = chats.active?.id ?? '';
    final inTransit = activeId.isNotEmpty && runner.isSessionRunning(activeId);
    if (inTransit && !_composerHasContent) {
      runner.requestCancel(sessionId: activeId, keepQueue: true);
      return;
    }
    unawaited(_sendMessage());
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
      final hint = _activeSelectionBlockedHint(settings);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(hint ?? '请先在设置勾选要启用的模型')));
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
    // 自己发出的消息必须可见：置位强制滚底，避免上翻状态下新气泡落在
    // 视野外、界面停在旧内容（用户看到的"发送没反应"）。
    _forceScrollOnNextGrow = true;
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
