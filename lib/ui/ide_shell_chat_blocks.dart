part of 'ide_shell.dart';

/// 思考块/子Agent块

/// 对话流文字控件：聊天流里所有自绘文字都走这一个入口，控件本身自带
/// 「选中 + 复制」能力（双击选词/拖选、⌘C、右键菜单含复制/全选/复制全部）。
///
/// 为什么统一入口：流里散落着思考、命令输出、子 Agent 输出、卡片正文等
/// 多处自绘文字，谁直接写裸 [Text] 谁就没有复制能力。
///
/// 两种宿主形态，同一个入口自动适配：
///  - **有外层选区容器**（消息列表 / 文件预览这类 `SelectionArea`）：退化成
///    普通 [Text]，把自己的文字注册进外层选区，整列可以一次拖选、⌘C 一次
///    复制完。此处若仍用 SelectableText，每个控件各持一份选区，鼠标拖过
///    控件边界就断（"选不中""复制错位"的根因）。
///  - **没有外层选区容器**（弹窗、独立气泡、悬浮窗）：自己上 SelectableText
///    并挂统一右键菜单，保证"任何单独一块文字也能选中复制"。
Widget chatCopyableText(
  BuildContext context,
  String text, {
  TextStyle? style,
  int? maxLines,
  TextAlign? textAlign,
  // 可选控件会吃掉 tap：所在区域本身是点击开关（如命令块折叠）时，
  // 把点击转发进去，避免"点了文字没反应"。
  VoidCallback? onTap,
}) {
  final textAlignValue = textAlign ?? TextAlign.start;
  if (SelectionContainer.maybeOf(context) != null) {
    // 外层有选区容器：交给它统一管选区（跨段连续拖选）。
    final t = Text(
      text,
      style: style,
      maxLines: maxLines,
      textAlign: textAlignValue,
      overflow: maxLines == null ? TextOverflow.clip : TextOverflow.ellipsis,
    );
    return onTap == null ? t : GestureDetector(onTap: onTap, child: t);
  }
  return SelectableText(
    text,
    onTap: onTap,
    style: style,
    maxLines: maxLines,
    textAlign: textAlignValue,
    contextMenuBuilder: (context, editableTextState) =>
        _chatTextContextMenu(editableTextState),
  );
}

/// 统一右键菜单：复制选区 / 全选 / 复制全部文字（桌面口径，中文文案）。
/// 文案直接标出对应快捷键，让"右键复制"和 ⌘C/Ctrl+C 是同一件事的两种入口。
Widget _chatTextContextMenu(EditableTextState state) {
  final isMac = Platform.isMacOS;
  final hasSelection =
      state.textEditingValue.selection.isValid &&
      !state.textEditingValue.selection.isCollapsed;
  return AdaptiveTextSelectionToolbar.buttonItems(
    anchors: state.contextMenuAnchors,
    buttonItems: [
      if (hasSelection)
        ContextMenuButtonItem(
          label: isMac ? '复制  ⌘C' : '复制  Ctrl+C',
          onPressed: () => state.copySelection(SelectionChangedCause.toolbar),
        ),
      ContextMenuButtonItem(
        label: isMac ? '全选  ⌘A' : '全选  Ctrl+A',
        onPressed: () => state.selectAll(SelectionChangedCause.toolbar),
      ),
      ContextMenuButtonItem(
        label: '复制全部',
        onPressed: () =>
            Clipboard.setData(ClipboardData(text: state.textEditingValue.text)),
      ),
    ],
  );
}

class ThinkingBlock extends StatefulWidget {
  const ThinkingBlock({
    super.key,
    required this.text,
    this.collapsed = true,
    this.onCollapsedChanged,
  });

  final String text;

  /// 默认折叠态：true 时只露最后一截，点标题展开全文。
  final bool collapsed;

  /// 用户手动展开/收起回调（宿主写回消息并持久化；折叠态变化时触发）。
  final ValueChanged<bool>? onCollapsedChanged;

  @override
  State<ThinkingBlock> createState() => _ThinkingBlockState();
}

class _ThinkingBlockState extends State<ThinkingBlock> {
  late bool _expanded = !widget.collapsed;
  final ScrollController _expandedScroll = ScrollController();
  bool _copied = false;
  Timer? _copiedTimer;

  @override
  void didUpdateWidget(covariant ThinkingBlock oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 外部折叠态变化（消息重载/回写）同步到本地展开态，避免复用子树错挂。
    if (oldWidget.collapsed != widget.collapsed) {
      final wasExpanded = _expanded;
      _expanded = !widget.collapsed;
      // 与手动展开同口径：外部展开同样接续尾部，不停在开头。
      if (_expanded && !wasExpanded) _scrollToTail();
    }
  }

  /// 展开即接续尾部：折叠预览看的是末尾，展开不该跳回开头。
  void _scrollToTail() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_expandedScroll.hasClients) return;
      _expandedScroll.jumpTo(_expandedScroll.position.maxScrollExtent);
    });
  }

  @override
  void dispose() {
    _copiedTimer?.cancel();
    _expandedScroll.dispose();
    super.dispose();
  }

  Future<void> _copy() async {
    _copiedTimer?.cancel();
    setState(() => _copied = true);
    _copiedTimer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted) setState(() => _copied = false);
    });
    await Clipboard.setData(ClipboardData(text: widget.text));
  }

  void _toggle() {
    setState(() => _expanded = !_expanded);
    // 回写折叠态（外部持久化）；回调自身不改本块状态，避免重复 setState。
    widget.onCollapsedChanged?.call(!_expanded);
    if (_expanded) _scrollToTail();
  }

  /// 最后一截预览已随 T3 折叠轻量化移除（Trae 折叠行=单行，无预览）。

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    // T3：标题行对齐 Trae「ⓘ 思考 ›」——info 图标 + 常规字重 + chevron；
    // 复制钮只在展开态显示（Trae 折叠行无操作钮）。
    final headerRow = InkWell(
      onTap: _toggle,
      borderRadius: BorderRadius.circular(8),
      child: Row(
        children: [
          Icon(Icons.psychology_rounded, size: 13, color: colors.textSecondary),
          const SizedBox(width: 4),
          Expanded(
            child: Text(
              '思考过程',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: colors.textSecondary,
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          if (_expanded)
            Tooltip(
              message: _copied ? '已复制' : '复制思考',
              child: InkWell(
                onTap: _copy,
                borderRadius: BorderRadius.circular(6),
                child: Padding(
                  padding: const EdgeInsets.all(3),
                  child: Icon(
                    _copied ? Icons.check_rounded : Icons.copy_rounded,
                    size: 12,
                    color: _copied ? colors.statusOk : colors.textMuted,
                  ),
                ),
              ),
            ),
          Icon(
            _expanded ? Icons.expand_less_rounded : Icons.expand_more_rounded,
            size: 15,
            color: colors.textMuted,
          ),
        ],
      ),
    );
    // 折叠态=弱化 chip（浅底圆角 + 横向内边距），与主正文拉开次级层级；
    // 展开态=panelHover 卡（与任务展开浮层同款），全文 220 限高滚动。
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: !_expanded
          ? Container(
              decoration: BoxDecoration(
                color: colors.panelHover.withValues(alpha: 0.5),
                borderRadius: BorderRadius.circular(8),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
              child: headerRow,
            )
          : Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: colors.panelHover,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  headerRow,
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: ConstrainedBox(
                      key: const ValueKey('thinkingExpandedBox'),
                      constraints: const BoxConstraints(maxHeight: 220),
                      child: Scrollbar(
                        controller: _expandedScroll,
                        thumbVisibility: true,
                        child: SingleChildScrollView(
                          key: const ValueKey('thinkingExpandedScroll'),
                          controller: _expandedScroll,
                          padding: const EdgeInsets.only(right: 6),
                          child: SizedBox(
                            width: double.infinity,
                            child: chatCopyableText(
                              context,
                              widget.text,
                              style: TextStyle(
                                color: colors.textSecondary,
                                fontSize: 12,
                                height: 1.45,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
    );
  }
}

/// 测试钩子：子 Agent 在途耗时的时钟（默认真实时间）。
/// 与 AgentRunner.debugStepClockForTest 同例：widget 测试要断言「进行中
/// Ns」随定时器递增，而 fake async 只推进定时器、不推进 DateTime.now()。
DateTime Function() debugSubAgentClockForTest = DateTime.now;

/// 子 Agent 卡列表稳定 key：任务名 + 同名出现序号（并行同名任务各占
/// 一条，不能直接拿任务名当 key，否则重复 key 直接报错）。列表增删或
/// 增量刷新时，既有卡片的展开态不会错挂到别的任务上。
List<Key> subAgentCardKeysForTest(List<String> tasks) {
  final seen = <String, int>{};
  return [
    for (final task in tasks)
      ValueKey(
        'subagent-$task-'
        '${seen.update(task, (v) => v + 1, ifAbsent: () => 0)}',
      ),
  ];
}

/// 子 Agent 嵌套块：任务标题常显主列表，摘要默认折叠。
/// 运行中显示实时动态（在读哪个文件/搜什么），完成后显示摘要。
class _SubAgentBlock extends StatefulWidget {
  const _SubAgentBlock({
    super.key,
    required this.task,
    this.step = '',
    this.thought = '',
    this.output = '',
    this.startedAt,
    this.running = false,
    this.status = 'done',
    this.steps = const [],
    this.durationMs,
  });

  final String task;

  /// 步骤轨迹（Trae 子任务「步骤清单」口径）：每步带工具动作/思考/正文/成败，
  /// 展开后按步列时间线，不用再靠一句 step 猜它做过什么。
  final List<SubAgentStep> steps;

  /// 本次派生耗时（毫秒）：标题右侧显示「N 步 · 12s」。
  final int? durationMs;

  /// 当前步摘要（读文件/搜关键词/第 N 步）。
  final String step;

  /// 子 Agent 的推理原文累积。此前只有 [step] 与最终 output，推理整段丢失，
  /// 用户口径「子 Agent 思考和输出也要显示」。
  final String thought;

  final String output;

  /// 在途起始时刻：运行中卡显示「进行中 Ns」，完成态由 output 承载结果。
  final DateTime? startedAt;
  final bool running;

  /// 完成结局：done / failed / timeout / cancelled（旧数据为 done）。
  final String status;

  @override
  State<_SubAgentBlock> createState() => _SubAgentBlockState();
}

class _SubAgentBlockState extends State<_SubAgentBlock> {
  bool _expanded = false;
  final ScrollController _bodyScroll = ScrollController();

  /// 在途耗时自刷新：此前「进行中 Ns」只在父级 delta 重建时重算，
  /// 子 Agent 长时间无输出（长工具调用）时数字看起来是冻结的。
  Timer? _tickTimer;

  bool get _showsElapsed => widget.running && widget.startedAt != null;

  @override
  void initState() {
    super.initState();
    _syncTickTimer();
  }

  @override
  void didUpdateWidget(covariant _SubAgentBlock oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncTickTimer();
    // 展开态下输出仍在增长：停在底部才跟随（与流式尾块同口径），
    // 用户上翻读早期输出时不把视口拽回底部。
    if (_expanded &&
        (widget.output != oldWidget.output ||
            widget.thought != oldWidget.thought) &&
        _atTail()) {
      _scrollBodyToTail();
    }
  }

  /// 是否停在底部：尚不可滚动（首帧/内容未超高）视为停在底部。
  bool _atTail() {
    if (!_bodyScroll.hasClients) return true;
    final pos = _bodyScroll.position;
    if (pos.maxScrollExtent <= 0) return true;
    return shouldFollowStreamForTest(pos.maxScrollExtent, pos.pixels);
  }

  void _scrollBodyToTail() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_bodyScroll.hasClients) return;
      _bodyScroll.jumpTo(_bodyScroll.position.maxScrollExtent);
    });
  }

  void _syncTickTimer() {
    if (_showsElapsed && _tickTimer == null) {
      _tickTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else if (!_showsElapsed && _tickTimer != null) {
      _tickTimer!.cancel();
      _tickTimer = null;
    }
  }

  /// 状态 → 展示文案/语义色：失败红、超时橙、取消灰、完成 muted。
  /// T4：Trae 子 Agent 行无状态 pill 底色，语义色直接落在文本上。
  (String, Color) _statusStyle(IdeColors colors) {
    if (widget.running) return ('进行中', colors.accent);
    switch (widget.status) {
      case 'failed':
        return ('失败', colors.statusError);
      case 'timeout':
        return ('超时', colors.statusWarn);
      case 'cancelled':
        return ('已取消', colors.textMuted);
      default:
        return ('已完成', colors.textMuted);
    }
  }

  @override
  void dispose() {
    _tickTimer?.cancel();
    _bodyScroll.dispose();
    super.dispose();
  }

  void _toggle() {
    setState(() => _expanded = !_expanded);
    // 展开即接续尾部：折叠摘要看的是首行动态，长输出展开时直接落最新处。
    if (_expanded) _scrollBodyToTail();
  }

  /// 折叠态单行预览：运行中显示当前步（在读哪个文件/搜什么），完成态显示
  /// 摘要首个正文行。
  ///
  /// 围栏行（「【子 Agent 摘要，仅供参考…】」）一律跳过：它是可信度提示，
  /// 不是内容——此前它占了首行，整张卡折叠态就只剩一句免责声明，
  /// 看起来像"子 Agent 什么都没干"。
  String _previewOf(String body) {
    if (widget.running && widget.step.trim().isNotEmpty) {
      return widget.step.trim();
    }
    final lines = body
        .split('\n')
        .map((e) => e.trim())
        .where(_isContentLine)
        .toList();
    if (lines.isEmpty) {
      // 没有摘要正文时退到最近一步动作，仍读得出"它做了什么"。
      final stepPreview = _lastStepPreview();
      if (stepPreview.isNotEmpty) return stepPreview;
      return '（无输出）';
    }
    final failed =
        !widget.running &&
        (widget.status == 'failed' || widget.status == 'timeout');
    return failed ? lines.last : lines.first;
  }

  static bool _isFenceLine(String line) =>
      line.startsWith('【子 Agent 摘要') || line.startsWith('【子Agent摘要');

  /// 占位行：旧记录在正文为空时写进来的「（无输出）」。它同样不是内容，
  /// 既不能当折叠预览，也不能占展开态「输出」段——否则一张有步骤轨迹的卡
  /// 看上去仍旧什么都没干。
  static bool _isPlaceholderLine(String line) {
    final t = line.replaceAll(' ', '');
    return t == '（无输出）' || t == '(无输出)' || t == '（空）';
  }

  /// 可以当正文/预览的行：非空、非围栏、非占位。
  static bool _isContentLine(String line) =>
      line.isNotEmpty && !_isFenceLine(line) && !_isPlaceholderLine(line);

  String _lastStepPreview() {
    for (final step in widget.steps.reversed) {
      final p = step.action.trim().isNotEmpty ? step.action.trim() : step.preview();
      if (p.isNotEmpty) return p;
    }
    return '';
  }

  /// 展开态分段：思考 → 输出 → 当前动作。三段各自可复制（沿用统一
  /// chatCopyableText，不引入新的选择容器），空段不占位、不画小标题。
  List<Widget> _expandedSections(BuildContext context, IdeColors colors) {
    final bodyStyle = TextStyle(
      color: colors.textSecondary,
      fontSize: 12,
      height: 1.45,
    );
    Widget section(String label, String text, {required bool muted}) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              style: TextStyle(
                color: colors.textMuted,
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.4,
              ),
            ),
            const SizedBox(height: 2),
            chatCopyableText(
              context,
              text,
              style: muted
                  ? bodyStyle.copyWith(color: colors.textMuted)
                  : bodyStyle,
            ),
          ],
        ),
      );
    }

    final sections = <Widget>[];
    final thought = widget.thought.trim();
    final step = widget.step.trim();
    // 输出正文去掉围栏行（它单独以一行灰字呈现，不占正文首行）。
    final output = widget.output
        .split('\n')
        .map((e) => e.trim())
        .where(_isContentLine)
        .join('\n');
    // 步骤时间线（Trae「子任务」拍平后的做法）：先给"它做了哪几步"，
    // 再看整体思考/结论——顺序反过来（先结论后步骤）在长任务里要滚到底
    // 才知道子 Agent 干了什么。
    if (widget.steps.isNotEmpty) {
      sections.add(
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '步骤 ${widget.steps.where((e) => e.hasDetail).length}',
              style: TextStyle(
                color: colors.textMuted,
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.4,
              ),
            ),
            const SizedBox(height: 3),
            ..._stepRows(colors),
          ],
        ),
      );
    }
    if (thought.isNotEmpty) {
      sections.add(section('思考', widget.thought, muted: true));
    }
    if (output.isNotEmpty) {
      sections.add(section('输出', output, muted: false));
    } else if (!widget.running && widget.steps.isEmpty) {
      sections.add(
        chatCopyableText(
          context,
          '（这次子 Agent 既没回文字也没调工具，可能是模型空响应，可直接重试）',
          style: bodyStyle,
        ),
      );
    }
    // 运行中：思考/输出都还没来时给当前动作，避免展开一片空白。
    if (step.isNotEmpty && (sections.isEmpty || widget.running)) {
      sections.add(
        section(widget.running ? '当前动作' : '过程', widget.step, muted: true),
      );
    }
    if (sections.isEmpty) {
      sections.add(chatCopyableText(context, '（无输出）', style: bodyStyle));
    }
    return sections;
  }

  /// 标题右侧量化信息：「3 步 · 12s」。两者都没有（旧会话数据）返回 null。
  String? _metaLabel() {
    final parts = <String>[];
    final stepCount = widget.steps.where((e) => e.hasDetail).length;
    if (stepCount > 0) parts.add('$stepCount 步');
    final ms = widget.durationMs;
    if (ms != null && ms > 0) {
      parts.add(formatDuration(ms));
    } else if (widget.running && widget.startedAt != null) {
      // 运行中不重复计时（状态文案已带秒数），只补步数。
    }
    if (parts.isEmpty) return null;
    return parts.join(' · ');
  }

  /// 步骤行：序号 + 工具动作（无工具则取该步正文首行）+ 结局色点；
  /// 该步模型说过的话在下一行给一句灰色摘录。最多列 14 步，超出折叠计数。
  List<Widget> _stepRows(IdeColors colors) {
    final visible = widget.steps.where((e) => e.hasDetail).toList();
    final shown = visible.length > 14 ? visible.sublist(visible.length - 14) : visible;
    final rows = <Widget>[];
    if (visible.length > shown.length) {
      rows.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 2),
          child: Text(
            '…（前 ${visible.length - shown.length} 步略）',
            style: TextStyle(color: colors.textMuted, fontSize: 11),
          ),
        ),
      );
    }
    for (final step in shown) {
      final Color dot = switch (step.status) {
        'fail' => colors.statusError,
        'running' => colors.accent,
        _ => colors.textMuted,
      };
      final head = step.action.trim().isNotEmpty
          ? step.action.trim()
          : step.preview();
      // 该步正文摘录：与动作不同的第一行，最多两行（Trae 步骤行下的小字）。
      final excerpt = step.text
          .split('\n')
          .map((e) => e.trim())
          .firstWhere(
            (e) => e.isNotEmpty && e != head && !_isFenceLine(e),
            orElse: () => '',
          );
      rows.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 3),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                margin: const EdgeInsets.only(top: 5, right: 6),
                width: 5,
                height: 5,
                decoration: BoxDecoration(color: dot, shape: BoxShape.circle),
              ),
              SizedBox(
                width: 18,
                child: Text(
                  '${step.index}',
                  style: TextStyle(
                    color: colors.textMuted,
                    fontSize: 11,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      head,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: step.status == 'fail'
                            ? colors.statusError
                            : colors.textSecondary,
                        fontSize: 11.5,
                        height: 1.35,
                      ),
                    ),
                    if (excerpt.isNotEmpty)
                      Text(
                        excerpt,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: colors.textMuted,
                          fontSize: 11,
                          height: 1.35,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    }
    return rows;
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final (statusLabel, statusColor) = _statusStyle(colors);
    // 完成态优先摘要 output；output 为空时回看过程 thought（历史记录里
    // 只有 thought 的子 Agent 不再一律显示「（无输出）」）。
    final body = widget.running
        ? (widget.step.isEmpty ? '启动中…' : widget.step)
        : (widget.output.isNotEmpty
              ? widget.output
              : (widget.thought.isNotEmpty
                    ? widget.thought
                    : (widget.step.isEmpty ? '（无输出）' : widget.step)));
    // T4：对齐 Trae 子 Agent 行——无卡片面/边框/pill 底，透明单行
    // （icon + 任务名 + 状态文本 + chevron），下方预览/展开正文缩进。
    // T5：整块（含标题行）左缩进 + 左竖线贯穿，子 Agent 明显读作挂在主
    // Agent 之下的子产物；此前只有详情行缩进、标题与正文平齐，用户反馈
    // "没有明显缩进去，看不出是分开的两层"。
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Container(
        key: const ValueKey('subAgentIndentGuides'),
        decoration: BoxDecoration(
          border: Border(
            left: BorderSide(color: colors.borderStrong, width: 2),
          ),
        ),
        padding: const EdgeInsets.only(left: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            InkWell(
              onTap: _toggle,
              borderRadius: BorderRadius.circular(6),
              child: Row(
                children: [
                  if (widget.running)
                    SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: colors.accent,
                      ),
                    )
                  else
                    Icon(
                      Icons.smart_toy_rounded,
                      size: 13,
                      color: colors.accent,
                    ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      widget.task.isEmpty ? '子 Agent' : widget.task,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: colors.textPrimary,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  // 步数与耗时：Trae 子任务行右侧的量化信息——一张卡除了
                  // "已完成"还告诉用户它跑了几步、花了多久。
                  if (_metaLabel() != null) ...[
                    Text(
                      _metaLabel()!,
                      style: TextStyle(
                        color: colors.textMuted,
                        fontSize: 10.5,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    const SizedBox(width: 6),
                  ],
                  Text(
                    widget.running && widget.startedAt != null
                        ? '$statusLabel ${formatDuration(debugSubAgentClockForTest().difference(widget.startedAt!).inMilliseconds)}'
                        : statusLabel,
                    style: TextStyle(
                      color: statusColor,
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(
                    _expanded
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 15,
                    color: colors.textMuted,
                  ),
                ],
              ),
            ),
            // 任务标题下常显一行动态/摘要首行，详情折叠。竖线由整块的
            // [subAgentIndentGuides] 承担（贯穿标题+详情），这里不再另画。
            Container(
              // 预览左缘对齐标题文字（图标 13 + 间距 6 = 19）再进一层，
              // 读作「标题 → 子内容」两级缩进。
              padding: const EdgeInsets.only(left: 24),
              child: !_expanded
                  ? Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        // 失败/超时的错误几乎总在末尾：预览取末行，与命令块
                        // 失败预览同口径；正常/运行中仍取首行（进展摘要）。
                        _previewOf(body),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: colors.textMuted,
                          fontSize: 11.5,
                        ),
                      ),
                    )
                  : Padding(
                      padding: const EdgeInsets.only(top: 6),
                      // 与思考块同口径限高滚动：子 Agent 输出可能很长，
                      // 展开不得把整条对话流顶走。
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 220),
                        child: Scrollbar(
                          controller: _bodyScroll,
                          thumbVisibility: true,
                          child: SingleChildScrollView(
                            controller: _bodyScroll,
                            padding: const EdgeInsets.only(right: 6),
                            child: SizedBox(
                              width: double.infinity,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: _expandedSections(context, colors),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 命令执行组：4 条以上默认只露前 4 条，点击展开看全部（防长轮刷屏）。
/// 4 条以内与此前一致：每条命令常显主列表、输出默认折叠。
/// 纯函数口径（测试可见）：visibleCommandsForTest。
