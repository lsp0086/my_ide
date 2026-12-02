part of 'ide_shell.dart';

/// 命令分组/命令块
///
/// H13 终端命令块（来源：Contour release-notes）：输出按命令分块，
/// 成功/失败标记（既有）+ 块间跳转 + 复制输出/Rerun。
/// 类名公开（SearchPanel/FileExplorerPanel 同例）：widget 测试可直接构造。
class CommandsGroup extends StatefulWidget {
  const CommandsGroup({super.key, required this.commands, this.onRerun});

  final List<
  ({String command, String output, bool ok, int? exitCode, List<String> imageRefs})>
  commands;

  /// H13 Rerun：非空时每个命令块提供「重新执行」；由调用方接回对话发送
  /// 链（chat build：注入指令 + _sendMessage，命令执行仍走既有审批）。
  /// null（运行中流式块/未接线场景）不显示按钮。
  final void Function(String command)? onRerun;

  static const collapseAt = 4;

  /// 折叠口径：n<=4 全显，否则收起露 4、展开全显（对话区命令组共用）。
  static int visibleCommandsForTest(int total, bool expanded) {
    if (total <= collapseAt) return total;
    return expanded ? total : collapseAt;
  }

  /// H13 块间跳转目标（纯函数，测试可见）：从 cursor 的下一条（含 wrap）
  /// 起找第一个失败块；无失败返回 -1。[cursor]=-1 表示从头找。
  static int nextFailedIndexForTest(List<bool> failedFlags, int cursor) {
    final n = failedFlags.length;
    if (n == 0) return -1;
    for (var step = 1; step <= n; step++) {
      final idx = (cursor + step) % n;
      if (idx == 0 && step > n) break;
      if (failedFlags[idx]) return idx;
    }
    return -1;
  }

  @override
  State<CommandsGroup> createState() => _CommandsGroupState();
}

class _CommandsGroupState extends State<CommandsGroup> {
  /// F5：命令集指纹（命令串+结果态+输出长度）——didUpdateWidget 据此
  /// 判断"内容真的换了"而非仅条数变化。
  static String _commandsFingerprint(List<dynamic> cs) => cs
      .map(
        (c) =>
            '${(c as dynamic).command}|${(c as dynamic).ok}|${(c as dynamic).output.length}',
      )
      .join('\n');

  bool _expanded = false;
  // H13 跳转游标：失败跳转循环位置；-1=未跳过。
  int _failedCursor = -1;
  // H13 上一条/下一条跳转游标。
  int _navCursor = 0;
  // H13 跳转高亮：目标块短暂描边，超时自动熄灭。
  int _highlightIndex = -1;
  Timer? _highlightTimer;
  // 每块一个 GlobalKey：跳转时 Scrollable.ensureVisible 定位。
  List<GlobalKey> _blockKeys = const [];

  @override
  void initState() {
    super.initState();
    _blockKeys = List.generate(widget.commands.length, (_) => GlobalKey());
  }

  @override
  void didUpdateWidget(covariant CommandsGroup oldWidget) {
    super.didUpdateWidget(oldWidget);
    // F5：命令集指纹变化才重建键表——原实现仅比 length，同条数但内容
    // 替换（rerun/重放）时旧 GlobalKey 复用，_jumpToBlock 的
    // ensureVisible 会滚到错误块（key 复用的子树被判定为同一元素）。
    // 指纹取命令串+结果态+输出长度（输出全量太贵，长度足以区分 rerun
    // 前后的替换），O(块数) 廉价可比。
    final oldFp = _commandsFingerprint(oldWidget.commands);
    final newFp = _commandsFingerprint(widget.commands);
    if (oldFp != newFp) {
      _blockKeys = List.generate(widget.commands.length, (_) => GlobalKey());
      _highlightIndex = -1;
      _highlightTimer?.cancel();
    }
  }

  @override
  void dispose() {
    _highlightTimer?.cancel();
    super.dispose();
  }

  void _jumpToBlock(int index) {
    if (index < 0 || index >= widget.commands.length) return;
    // 折叠态下目标块（index>=4）未构建：先展开再滚动。
    if (widget.commands.length > CommandsGroup.collapseAt) {
      _expanded = true;
    }
    _highlightTimer?.cancel();
    setState(() => _highlightIndex = index);
    _highlightTimer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted) setState(() => _highlightIndex = -1);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = _blockKeys[index].currentContext;
      if (ctx != null) {
        Scrollable.ensureVisible(
          ctx,
          duration: const Duration(milliseconds: 220),
          alignment: 0.25,
        );
      }
    });
  }

  void _jumpNextFailed() {
    if (widget.commands.length < 2) return;
    final flags = [for (final c in widget.commands) !c.ok];
    final idx = CommandsGroup.nextFailedIndexForTest(flags, _failedCursor);
    if (idx < 0) return;
    setState(() => _failedCursor = idx);
    _jumpToBlock(idx);
  }

  void _jumpNav(int delta) {
    if (widget.commands.length < 2) return;
    final n = widget.commands.length;
    final idx = ((_navCursor + delta) % n + n) % n;
    setState(() => _navCursor = idx);
    _jumpToBlock(idx);
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final total = widget.commands.length;
    final hasFailed = widget.commands.any((c) => !c.ok);
    final jumpBar = total >= 2
        ? Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _CommandJumpButton(
                  tooltip: '上一条命令',
                  icon: Icons.keyboard_arrow_up_rounded,
                  onTap: () => _jumpNav(-1),
                ),
                const SizedBox(width: 2),
                _CommandJumpButton(
                  tooltip: '下一条命令',
                  icon: Icons.keyboard_arrow_down_rounded,
                  onTap: () => _jumpNav(1),
                ),
                if (hasFailed) ...[
                  const SizedBox(width: 2),
                  _CommandJumpButton(
                    tooltip: '下一条失败',
                    icon: Icons.error_outline_rounded,
                    onTap: _jumpNextFailed,
                  ),
                ],
              ],
            ),
          )
        : const SizedBox.shrink();
    if (total <= CommandsGroup.collapseAt) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          jumpBar,
          for (var i = 0; i < widget.commands.length; i++)
            CommandBlock(
              key: _blockKeys[i],
              command: widget.commands[i].command,
              output: widget.commands[i].output,
              ok: widget.commands[i].ok,
              exitCode: widget.commands[i].exitCode,
              imageRefs: widget.commands[i].imageRefs,
              highlighted: _highlightIndex == i,
              onRerun: widget.onRerun,
            ),
        ],
      );
    }
    final shown = _expanded
        ? widget.commands
        : widget.commands
              .take(CommandsGroup.visibleCommandsForTest(total, _expanded))
              .toList();
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        jumpBar,
        for (var i = 0; i < shown.length; i++)
          CommandBlock(
            key: _blockKeys[i],
            command: shown[i].command,
            output: shown[i].output,
            ok: shown[i].ok,
            exitCode: shown[i].exitCode,
            imageRefs: shown[i].imageRefs,
            highlighted: _highlightIndex == i,
            onRerun: widget.onRerun,
          ),
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => setState(() => _expanded = !_expanded),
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
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    _expanded
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 13,
                    color: colors.accent,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    _expanded
                        ? '收起命令（共 $total 条）'
                        : '还有 ${total - CommandsGroup.collapseAt} 条命令，点击展开（共 $total 条）',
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
        ),
      ],
    );
  }
}

/// H13：块间跳转按钮（紧凑图标钮，跳转条专用）。
class _CommandJumpButton extends StatelessWidget {
  const _CommandJumpButton({
    required this.tooltip,
    required this.icon,
    required this.onTap,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(6),
        child: Padding(
          // U3.7：图标视觉 14px 不变，padding 2→5 把热区抬到 24px。
          padding: const EdgeInsets.all(5),
          child: Icon(icon, size: 14, color: colors.textMuted),
        ),
      ),
    );
  }
}

/// 命令执行嵌套块：命令常显主列表，输出默认折叠，与 _SubAgentBlock 同级。
/// R-瘦身：气泡高度缩小——padding/字体/首行预览收紧，长命令单行省略。
/// H13：+ 复制输出 / Rerun（onRerun 非空时）/ 跳转高亮描边。
class CommandBlock extends StatefulWidget {
  const CommandBlock({
    super.key,
    required this.command,
    this.output = '',
    this.ok = true,
    this.exitCode,
    this.imageRefs = const [],
    this.highlighted = false,
    this.onRerun,
  });

  final String command;
  final String output;
  final bool ok;
  final int? exitCode;

  /// B1-3：MCP image 块的 `asset:` 引用——非空时块内渲染缩略图
  /// （带图 MCP 工具轨迹，复用用户图片同款 _ChatImageThumb 通道）。
  final List<String> imageRefs;

  /// H13：块间跳转高亮（目标块描边 1.5s）。
  final bool highlighted;

  /// H13：重新执行回调（null 不显示按钮）。
  final void Function(String command)? onRerun;

  @override
  State<CommandBlock> createState() => _CommandBlockState();
}

class _CommandBlockState extends State<CommandBlock> {
  bool _expanded = false;
  bool _copied = false;
  Timer? _copiedTimer;

  @override
  void dispose() {
    _copiedTimer?.cancel();
    super.dispose();
  }

  Future<void> _copyOutput() async {
    if (widget.output.isEmpty) return;
    // 反馈先行：剪贴板通道应答时机不定（平台/测试环境），不能挡住「已复制」。
    _copiedTimer?.cancel();
    setState(() => _copied = true);
    _copiedTimer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted) setState(() => _copied = false);
    });
    await Clipboard.setData(ClipboardData(text: widget.output));
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final status = widget.exitCode == null
        ? (widget.ok ? '成功' : '失败')
        : (widget.exitCode == 0 ? 'exit 0' : 'exit ${widget.exitCode}');
    // H13：成败色条（Contour 口径）——exit 0 绿、非 0/失败红，块左缘
    // 3px 竖条一眼可辨（key 供 widget 测试断言语义色）。
    final okBlock = widget.ok && (widget.exitCode ?? 0) == 0;
    final barColor = okBlock ? colors.statusOk : colors.statusError;
    final statusColor = okBlock
        ? colors.textMuted
        // E14：语义状态色随亮暗主题切换。
        : colors.statusError;
    final firstLine = widget.output
        .split('\n')
        .firstWhere((e) => e.trim().isNotEmpty, orElse: () => '');
    // H13：折叠态长输出提示——首行外的行数（去尾空行），展开即消失。
    final outputLines = widget.output.isEmpty
        ? const <String>[]
        : widget.output.split('\n');
    while (outputLines.isNotEmpty && outputLines.last.trim().isEmpty) {
      outputLines.removeLast();
    }
    final hiddenLines = _expanded ? 0 : outputLines.length - 1;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: colors.panelHover.withValues(alpha: 0.55),
          borderRadius: BorderRadius.circular(8),
          // H13：跳转目标块短暂 accent 描边，滚动落点可见。
          border: Border.all(
            color: widget.highlighted ? colors.accent : colors.border,
            width: widget.highlighted ? 1.5 : 1,
          ),
        ),
        // H13：IntrinsicHeight 撑起色条——聊天流/滚动视图是无界高度上下文，
        // Row(stretch) 此前把 Infinity 高度传给色条直接布局崩溃。
        child: IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                key: const ValueKey('commandBlockStatusBar'),
                width: 3,
                margin: const EdgeInsets.symmetric(vertical: 2),
                decoration: BoxDecoration(
                  color: barColor,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                  InkWell(
                    onTap: () => setState(() => _expanded = !_expanded),
                    child: Row(
                      children: [
                        Icon(
                          Icons.terminal_rounded,
                          size: 13,
                          color: colors.accent,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '\$ ${widget.command}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: colors.textPrimary,
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              fontFamily: 'Menlo',
                            ),
                          ),
                        ),
                        const SizedBox(width: 4),
                        Text(
                          status,
                          style: TextStyle(
                            color: statusColor,
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            fontFamily: 'Menlo',
                          ),
                        ),
                        // H13：复制输出（有输出才提供）。
                        if (widget.output.isNotEmpty)
                          _CommandBlockAction(
                            tooltip: _copied ? '已复制' : '复制输出',
                            icon: _copied
                                ? Icons.check_rounded
                                : Icons.copy_rounded,
                            color: _copied ? colors.statusOk : colors.textMuted,
                            onTap: _copyOutput,
                          ),
                        // H13：重新执行（调用方接线时提供）。
                        if (widget.onRerun != null)
                          _CommandBlockAction(
                            tooltip: '重新执行',
                            icon: Icons.replay_rounded,
                            color: colors.textMuted,
                            onTap: () => widget.onRerun!(widget.command),
                          ),
                        Icon(
                          _expanded
                              ? Icons.expand_less_rounded
                              : Icons.expand_more_rounded,
                          size: 14,
                          color: colors.textMuted,
                        ),
                      ],
                    ),
                  ),
                  if (!_expanded && firstLine.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 2, left: 19),
                      child: Text(
                        firstLine,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: colors.textMuted,
                          fontSize: 11,
                          fontFamily: 'Menlo',
                        ),
                      ),
                    )
                  else if (_expanded && widget.output.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 4, left: 19),
                      child: SelectableText(
                        widget.output,
                        style: TextStyle(
                          color: colors.textSecondary,
                          fontSize: 11,
                          height: 1.4,
                          fontFamily: 'Menlo',
                        ),
                      ),
                    ),
                  // H13：折叠态长输出"已隐藏 N 行"（Contour 口径），点击
                  // 块头展开看全文。
                  if (hiddenLines > 0)
                    Padding(
                      padding: const EdgeInsets.only(top: 2, left: 19),
                      child: Text(
                        '已隐藏 $hiddenLines 行',
                        style: TextStyle(
                          color: colors.textMuted,
                          fontSize: 11,
                          fontFamily: 'Menlo',
                        ),
                      ),
                    ),
                  // B1-3：MCP 工具 image 块缩略图（折叠/展开都显示）——
                  // `asset:` 按项目 chat_assets 读盘，加载失败自动隐藏。
                  if (widget.imageRefs.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 4, left: 19),
                      child: Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (final ref in widget.imageRefs.take(4))
                            _ChatImageThumb(ref: ref),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ],
          ),
        ),
      ),
    );
  }
}

/// H13：命令块行内动作钮（复制/Rerun）——紧凑图标，吃掉点击不冒泡到展开。
class _CommandBlockAction extends StatelessWidget {
  const _CommandBlockAction({
    required this.tooltip,
    required this.icon,
    required this.color,
    required this.onTap,
  });

  final String tooltip;
  final IconData icon;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(6),
        child: Padding(
          padding: const EdgeInsets.all(2),
          child: Icon(icon, size: 13, color: color),
        ),
      ),
    );
  }
}
