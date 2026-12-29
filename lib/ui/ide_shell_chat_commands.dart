part of 'ide_shell.dart';

/// 命令卡展示/复制用输出清洗：先剥 UNTRUSTED_DATA 模型围栏（内部信封不外露），
/// 再去掉与块头重复的终端转录帧（首行 `$ 命令` 回显、尾行 `[exit N]` 状态）。
/// 纯展示口径，不改落盘原文；无围栏/无帧的纯输出恒等返回（普通命令与旧测试）。
String commandCardDisplayOutput(String command, String rawOutput) {
  if (rawOutput.isEmpty) return rawOutput;
  var body = rawOutput;
  if (isUntrustedToolOutput(body)) {
    body = unwrapUntrustedToolOutput(body);
  }
  // 先剥色码（共享实现见 terminal_escapes.dart）：否则 `\u001b[32m` 会混进
  // 下面的行首/行尾帧判定与预览。
  body = stripTerminalEscapes(body);
  final lines = body.split('\n');
  var start = 0;
  var end = lines.length;
  // 去首行命令回显：仅当形如 `$ <command>` 且与本条命令（或其首行）一致，
  // 避免把以 "$ " 开头的真实输出（如 cat 一个 shell 脚本）误删。
  if (start < end) {
    final first = lines[start].trimLeft();
    if (first.startsWith(r'$ ')) {
      final echoCmd = first.substring(2).trim();
      final cmd = command.trim();
      final cmdFirst = cmd.isEmpty ? '' : cmd.split('\n').first.trim();
      if (echoCmd == cmd || (cmdFirst.isNotEmpty && echoCmd == cmdFirst)) {
        start++;
      }
    }
  }
  // 去尾行 [exit N]/[exit ?] 状态帧与首尾空行（块头已显示 exit/成败）。
  while (end > start && lines[end - 1].trim().isEmpty) {
    end--;
  }
  final exitMarker = RegExp(r'^\s*\[exit(?:\s+code)?\s+[\d?-]+\]\s*$');
  if (end > start && exitMarker.hasMatch(lines[end - 1])) {
    end--;
  }
  while (end > start && lines[end - 1].trim().isEmpty) {
    end--;
  }
  while (start < end && lines[start].trim().isEmpty) {
    start++;
  }
  // 无独立 stdout（如仅 `$ cmd` + `[exit]` 的零输出命令）：回退展示去信封后的
  // 转录全文，避免空白与空复制。
  if (start >= end) return body.trim();
  return lines.sublist(start, end).join('\n').trim();
}

/// 命令块头部图标：按工具类型区分语义（Trae 口径，不再全部终端图标）。
/// shell/终端类仍是终端；浏览器、抓取、后台轮询、MCP 各用各的图标。
IconData commandToolIconForTest(String command) {
  final cmd = command.trimLeft();
  if (cmd.startsWith('browser_')) return Icons.public_rounded;
  if (cmd.startsWith('fetch_url')) return Icons.link_rounded;
  if (cmd.startsWith('poll_task') || cmd.startsWith('terminal_poll')) {
    return Icons.hourglass_top_rounded;
  }
  if (cmd.startsWith('mcp__')) return Icons.extension_rounded;
  return Icons.terminal_rounded;
}

/// 是否 shell 类命令：浏览器/抓取/轮询/MCP 是工具轨迹而非终端输入。
/// T5 后命令正文直接显示原始命令（Trae 口径，无 $ 提示符加工），
/// 本函数仅服务「在终端打开」入口与工具图标判定。
bool shellLikeCommandForTest(String command) {
  final cmd = command.trimLeft();
  return !(cmd.startsWith('browser_') ||
      cmd.startsWith('fetch_url') ||
      cmd.startsWith('poll_task') ||
      cmd.startsWith('terminal_poll') ||
      cmd.startsWith('mcp__'));
}

/// 命令分组/命令块
///
/// H13 终端命令块（来源：Contour release-notes）：输出按命令分块，
/// 成功/失败标记（既有）+ 块间跳转 + 复制输出/Rerun。
/// 类名公开（SearchPanel/FileExplorerPanel 同例）：widget 测试可直接构造。
class CommandsGroup extends StatefulWidget {
  const CommandsGroup({
    super.key,
    required this.commands,
    this.onRerun,
    this.onOpenTerminal,
  });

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

  /// H13 Rerun：非空时每个命令块提供「重新执行」；由调用方接回对话发送
  /// 链（chat build：注入指令 + _sendMessage，命令执行仍走既有审批）。
  /// null（运行中流式块/未接线场景）不显示按钮。
  final void Function(String command)? onRerun;

  /// 「在终端打开」：非空时 shell 类命令块提供入口；由调用方打开底部终端
  /// 并把命令预填到输入行（不自动执行，回车仍走同一策略门）。
  final void Function(String command)? onOpenTerminal;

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
  /// F5：命令集指纹（命令串）——didUpdateWidget 据此判断"内容真的换了"。
  /// 只取命令串：它决定块的身份与顺序，键表按它重建即可。不取输出长度/
  /// 结果态：流式期间同一条命令的输出每个增量都变，若计入指纹就会每次
  /// 重建键表，块 State 被重建 → 用户展开的输出被收起、跳转游标复位。
  static String _commandsFingerprint(List<dynamic> cs) =>
      cs.map((c) => (c as dynamic).command).join('\n');

  bool _expanded = false;
  // H13 跳转游标：失败跳转循环位置；-1=未跳过。
  int _failedCursor = -1;
  // H13 上一条/下一条跳转游标：-1=尚未跳过，首次「下一条」落在第 1 块
  // （原初值 0 使第一次点击直接跳到第 2 块）。
  int _navCursor = -1;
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
      // B8：纯追加（旧指纹为新指纹前缀）只补新 key——整表重建会换既有块
      // GlobalKey，展开态/滚动随 State 重建丢失（流式新增命令高频触发）。
      final appendedOnly = newFp.startsWith(oldFp) && oldFp.isNotEmpty;
      if (appendedOnly && _blockKeys.length <= widget.commands.length) {
        _blockKeys = [
          ..._blockKeys,
          for (var i = _blockKeys.length; i < widget.commands.length; i++)
            GlobalKey(),
        ];
      } else {
        _blockKeys = List.generate(widget.commands.length, (_) => GlobalKey());
      }
      _highlightIndex = -1;
      _highlightTimer?.cancel();
      // 游标按旧列表长度记的位置在新列表里可能越界（N/M 显示 6/2、
      // 下次跳转从错误处继续）：列表变了就回到未跳转态。
      _navCursor = -1;
      _failedCursor = -1;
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
    // 与色条同源判定：ok=false 或非 0 退出码都算失败（ok 真但 exit 2
    // 的块色条也是红的，跳转不能漏）。
    final flags = [
      for (final c in widget.commands) !c.ok || (c.exitCode ?? 0) != 0,
    ];
    final idx = CommandsGroup.nextFailedIndexForTest(flags, _failedCursor);
    if (idx < 0) return;
    // 失败游标与位置指示同源：只写 _failedCursor 会让 N/M 停在上一次
    // 「下一条」的位置，之后按「下一条」也不从失败处继续。
    setState(() {
      _failedCursor = idx;
      _navCursor = idx;
    });
    _jumpToBlock(idx);
  }

  void _jumpNav(int delta) {
    if (widget.commands.length < 2) return;
    final n = widget.commands.length;
    // 未跳过时：下一条→首块，上一条→末块；之后按模循环。
    final idx = _navCursor < 0
        ? (delta > 0 ? 0 : n - 1)
        : ((_navCursor + delta) % n + n) % n;
    setState(() => _navCursor = idx);
    _jumpToBlock(idx);
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final total = widget.commands.length;
    final hasFailed = widget.commands.any(
      (c) => !c.ok || (c.exitCode ?? 0) != 0,
    );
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
                const SizedBox(width: 4),
                // 位置指示：跳转后知道当前停在第几条（未跳过时不显示）。
                if (_navCursor >= 0)
                  Text(
                    '${_navCursor + 1}/$total',
                    style: TextStyle(
                      color: colors.textMuted,
                      fontSize: 10.5,
                      fontFamily: 'Menlo',
                    ),
                  ),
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
              background: widget.commands[i].background,
              highlighted: _highlightIndex == i,
              onRerun: widget.onRerun,
              onOpenTerminal: widget.onOpenTerminal,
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
            background: shown[i].background,
            highlighted: _highlightIndex == i,
            onRerun: widget.onRerun,
            onOpenTerminal: widget.onOpenTerminal,
          ),
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => setState(() => _expanded = !_expanded),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: colors.accentSoft.withValues(alpha: 0.55),
                borderRadius: BorderRadius.circular(10),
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
    this.background = false,
    this.highlighted = false,
    this.onRerun,
    this.onOpenTerminal,
  });

  final String command;
  final String output;
  final bool ok;
  final int? exitCode;

  /// B1-3：MCP image 块的 `asset:` 引用——非空时块内渲染缩略图
  /// （带图 MCP 工具轨迹，复用用户图片同款 ChatImageThumb 通道）。
  final List<String> imageRefs;

  /// 后台命令标记（run_command background=true）：块头标注「后台」，
  /// 与前台命令区分（回放 HTML 已有同口径）。
  final bool background;

  /// H13：块间跳转高亮（目标块描边 1.5s）。
  final bool highlighted;

  /// H13：重新执行回调（null 不显示按钮）。
  final void Function(String command)? onRerun;

  /// 「在终端打开」回调（null 或非 shell 命令不显示按钮）：调用方打开
  /// 底部终端并预填命令，不自动执行。
  final void Function(String command)? onOpenTerminal;

  @override
  State<CommandBlock> createState() => _CommandBlockState();
}

class _CommandBlockState extends State<CommandBlock> {
  // 失败命令默认展开：错误输出不藏在一行预览后，仍需用户多点一次。
  // 成败判定与色条同源（ok 真但 exit 非 0 也算失败），否则会出现
  // 「色条红、跳转算失败，块却折叠」的自相矛盾。
  bool get _failed => !widget.ok || (widget.exitCode ?? 0) != 0;
  late bool _expanded = _failed;
  bool _copied = false;
  bool _copiedCommand = false;
  Timer? _copiedTimer;
  Timer? _commandCopiedTimer;
  // 展开输出限高滚动（与思考块同口径）。
  final ScrollController _outputScroll = ScrollController();

  @override
  void initState() {
    super.initState();
    if (_expanded) _scrollOutputToTail();
  }

  /// 展开即贴底：错误几乎总在输出末尾，展开后停在开头等于还要手滚。
  void _scrollOutputToTail() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_outputScroll.hasClients) return;
      _outputScroll.jumpTo(_outputScroll.position.maxScrollExtent);
    });
  }

  /// 输出增量到达时是否继续跟随：与流式尾块同口径（距底不超过阈值）；
  /// 尚不可滚动（短输出/首帧无位置）视为停在底部——此时整段输出都可见，
  /// 用户不可能正在读被顶出视口的旧内容。
  bool _outputAtTail() {
    if (!_outputScroll.hasClients) return true;
    final pos = _outputScroll.position;
    if (pos.maxScrollExtent <= 0) return true;
    return shouldFollowStreamForTest(pos.maxScrollExtent, pos.pixels);
  }

  @override
  void didUpdateWidget(covariant CommandBlock oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 流式期间同一条命令的输出增量会重建本块：保持用户当前的展开/折叠
    // 选择，只在成败翻转时按新初值重置。
    final wasFailed = !oldWidget.ok || (oldWidget.exitCode ?? 0) != 0;
    if (wasFailed != _failed) {
      _expanded = _failed;
      if (_expanded) _scrollOutputToTail();
    } else if (_expanded &&
        widget.output != oldWidget.output &&
        _outputAtTail()) {
      // 展开态下输出仍在增长（流式命令）：停在底部才继续跟随，用户上翻
      // 查看旧输出时不把视口拽回底部。
      _scrollOutputToTail();
    }
  }

  @override
  void dispose() {
    _outputScroll.dispose();
    _copiedTimer?.cancel();
    _commandCopiedTimer?.cancel();
    super.dispose();
  }

  /// 复制完整原始命令（供去终端手动执行 / 回放）。命令数据层已保留全文，
  /// 此处不再做截断或清洗。
  Future<void> _copyCommand() async {
    if (widget.command.isEmpty) return;
    _commandCopiedTimer?.cancel();
    setState(() => _copiedCommand = true);
    _commandCopiedTimer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted) setState(() => _copiedCommand = false);
    });
    await Clipboard.setData(ClipboardData(text: widget.command));
  }

  Future<void> _copyOutput() async {
    if (widget.output.isEmpty) return;
    final cleaned = commandCardDisplayOutput(widget.command, widget.output);
    // 反馈先行：剪贴板通道应答时机不定（平台/测试环境），不能挡住「已复制」。
    _copiedTimer?.cancel();
    setState(() => _copied = true);
    _copiedTimer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted) setState(() => _copied = false);
    });
    await Clipboard.setData(ClipboardData(text: cleaned));
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final displayOutput = commandCardDisplayOutput(
      widget.command,
      widget.output,
    );
    // T5：成败色条已移除——成败语义由状态 pill 承载（绿/红 12% 底）。
    final okBlock = widget.ok && (widget.exitCode ?? 0) == 0;
    // 状态文本与 pill 同源判定：失败但 exit 0 不再显示绿色的「exit 0」，
    // 成功但 exit 非 0 也不会出现"绿 pill 红字"的矛盾组合。
    final status = okBlock
        ? '成功'
        : (widget.exitCode != null && widget.exitCode != 0
              ? 'exit ${widget.exitCode}'
              : '失败');
    final statusColor = okBlock ? colors.textMuted : colors.statusError;
    final outputLines = displayOutput.isEmpty
        ? const <String>[]
        : displayOutput.split('\n');
    while (outputLines.isNotEmpty && outputLines.last.trim().isEmpty) {
      outputLines.removeLast();
    }
    // 折叠预览：成功取首行（结果摘要），失败取末行（错误几乎总在输出末尾）。
    final firstLine = outputLines.isEmpty
        ? ''
        : (okBlock
              ? outputLines.firstWhere(
                  (e) => e.trim().isNotEmpty,
                  orElse: () => '',
                )
              : outputLines.lastWhere(
                  (e) => e.trim().isNotEmpty,
                  orElse: () => '',
                ));
    // H13：折叠态长输出提示——首行外的行数（去尾空行），展开即消失。
    final hiddenLines = _expanded ? 0 : outputLines.length - 1;
    // 短输出（折叠预览就能容纳，如单行）不播放高度过渡：160ms 滑入在
    // 几像素高度差上只是抖动，直接切换更稳。
    final compactToggle = outputLines.length <= 1;
    // 单行且首行很短（如 `397` 这类计数/单行结果）：走紧凑变体——外层留白
    // 收紧，结果以蓝色 Menlo 内联标亮，不再另起一块大灰卡；长输出保持原卡。
    final compactResult = compactToggle && !_expanded && firstLine.length <= 60;
    // T5：状态 pill（Trae 命令卡头「自动审批通过」绿 pill 同构）——成败由
    // pill 语义色承载，替代原左缘 3px 色条。
    final pillColor = okBlock ? colors.statusOk : colors.statusError;
    // 未展开统一走单行窄条（Trae 风格）：图标 + 命令省略 + 摘要 + 状态 pill +
    // 操作钮 + 展开箭头，不再单列命令行/预览行/"已隐藏 N 行"多行堆叠。
    // 摘要：单行短结果用蓝色结果；多行折叠用 muted "已隐藏 N 行"。
    if (!_expanded) {
      final summaryIsResult = compactToggle && firstLine.length <= 60;
      final summary = hiddenLines > 0 ? '已隐藏 $hiddenLines 行' : firstLine;
      return _buildCompactResultRow(
        colors,
        status,
        statusColor,
        pillColor,
        summary,
        summaryIsResult: summaryIsResult,
      );
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Container(
        padding: compactResult
            ? const EdgeInsets.symmetric(horizontal: 10, vertical: 6)
            : const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: colors.panelHover.withValues(alpha: 0.55),
          borderRadius: BorderRadius.circular(10),
          // H13：跳转目标块短暂 accent 描边，滚动落点可见。
          border: Border.all(
            color: widget.highlighted ? colors.accent : colors.border,
            width: widget.highlighted ? 1.5 : 1,
          ),
        ),
        // T5：去左缘 3px 成败色条（Trae 卡无色条，成败语义由状态 pill
        // 承载）——Stack+Positioned 结构随之移除，回归普通 Column。
        // 头行+命令正文同属一个可点区域（点命令文本/头行任意处都展开，
        // Trae 卡身即命令文本）；动作钮是内层 InkWell 自行吃掉点击。
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            InkWell(
              onTap: () {
                setState(() => _expanded = !_expanded);
                if (_expanded) _scrollOutputToTail();
              },
              borderRadius: BorderRadius.circular(6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Icon(
                        commandToolIconForTest(widget.command),
                        size: 13,
                        color: colors.accent,
                      ),
                      const SizedBox(width: 6),
                      const Spacer(),
                      // 后台命令标记：与前台命令区分（结果可能稍后经
                      // poll_task 才到）。
                      if (widget.background) ...[
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 5,
                            vertical: 1,
                          ),
                          decoration: BoxDecoration(
                            color: colors.accentSoft,
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            '后台',
                            style: TextStyle(
                              color: colors.accent,
                              fontSize: 9.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(width: 4),
                      ],
                      // T5：状态 pill（12% 语义底圆角 99）——成功绿/失败红，
                      // 替代原色条与裸状态文本（key 供 widget 测试断言）。
                      Container(
                        key: const ValueKey('commandBlockStatusPill'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 1.5,
                        ),
                        decoration: BoxDecoration(
                          color: pillColor.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(99),
                        ),
                        child: Text(
                          status,
                          style: TextStyle(
                            color: statusColor,
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            fontFamily: 'Menlo',
                          ),
                        ),
                      ),
                      const SizedBox(width: 4),
                      // 复制命令（原始全文）优先于复制输出。
                      if (widget.command.isNotEmpty)
                        _CommandBlockAction(
                          tooltip: _copiedCommand ? '已复制' : '复制命令',
                          icon: _copiedCommand
                              ? Icons.check_rounded
                              : Icons.content_copy_rounded,
                          color: _copiedCommand
                              ? colors.statusOk
                              : colors.textMuted,
                          onTap: _copyCommand,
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
                      // 「在终端打开」：仅 shell 类命令（预填不执行）。
                      if (widget.onOpenTerminal != null &&
                          shellLikeCommandForTest(widget.command))
                        _CommandBlockAction(
                          tooltip: '在终端打开',
                          icon: Icons.open_in_new_rounded,
                          color: colors.textMuted,
                          onTap: () => widget.onOpenTerminal!(widget.command),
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
                  // T5：命令正文——折叠态单行省略（…），展开态完整多行。
                  Padding(
                    padding: EdgeInsets.only(top: compactResult ? 2 : 3),
                    // 命令行本身也要能选中复制（对话流文字控件口径）；
                    // 点它仍折叠/展开整块（可选控件自己吃 tap，必须转发）。
                    child: chatCopyableText(
                      context,
                      widget.command,
                      onTap: () {
                        setState(() => _expanded = !_expanded);
                        if (_expanded) _scrollOutputToTail();
                      },
                      maxLines: _expanded ? null : 1,
                      style: TextStyle(
                        color: colors.textPrimary,
                        fontSize: 11.5,
                        height: 1.4,
                        fontFamily: 'Menlo',
                      ),
                    ),
                  ),
                ],
              ),
            ),
            // 与思考块同口径：120ms 包住"折叠预览↔展开全文"两个分支，
            // 展开与收起都走过渡（只包展开分支时首次展开是新建子树、
            // 没有动画，收起也是直接消失）。
            // 短输出（如单行）不加过渡、也不套 AnimatedSize：折叠预览与
            // 展开全文几乎同高，几像素的高度差做滑入只是抖动（AnimatedSize
            // 在零尺寸变化时还会在首帧自脏布局）。这里按输出行数二选一，
            // 不走「改 duration」——那是布局期改配置，同样会自脏。
            if (compactResult)
              // 单行短结果：蓝色 Menlo 内联标亮，紧随命令行，不另起大块。
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Text(
                  firstLine,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: colors.accent,
                    fontSize: 10.5,
                    height: 1.3,
                    fontFamily: 'Menlo',
                  ),
                ),
              )
            else if (compactToggle)
              _CommandOutputBody(
                expanded: _expanded,
                displayOutput: displayOutput,
                previewLine: firstLine,
                colors: colors,
                scrollController: _outputScroll,
              )
            else
              AnimatedSize(
                duration: const Duration(milliseconds: 160),
                curve: Curves.easeOutCubic,
                alignment: Alignment.topCenter,
                child: _expanded && displayOutput.isNotEmpty
                    ? Padding(
                        padding: const EdgeInsets.only(top: 4),
                        // 限高滚动：4k 字命令输出不能无限撑高。
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxHeight: 260),
                          child: Scrollbar(
                            controller: _outputScroll,
                            thumbVisibility: true,
                            child: SingleChildScrollView(
                              controller: _outputScroll,
                              padding: const EdgeInsets.only(right: 6),
                              child: SizedBox(
                                width: double.infinity,
                                child: chatCopyableText(
                                  context,
                                  displayOutput,
                                  style: TextStyle(
                                    color: colors.textSecondary,
                                    fontSize: 11,
                                    height: 1.4,
                                    fontFamily: 'Menlo',
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      )
                    : (firstLine.isNotEmpty
                          ? Padding(
                              padding: const EdgeInsets.only(top: 2),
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
                          : const SizedBox.shrink()),
              ),
            // H13：折叠态长输出"已隐藏 N 行"（Contour 口径），点击
            // 块头展开看全文。
            if (hiddenLines > 0)
              Padding(
                padding: const EdgeInsets.only(top: 2),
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
                padding: const EdgeInsets.only(top: 4),
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final ref in widget.imageRefs.take(4))
                      ChatImageThumb(ref: ref),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// 单行窄条：无灰底、无边框，命令与摘要内联在同一行，状态 pill 与动作钮
  /// 随行尾，避免命令/预览/已隐藏多行堆叠成一张大气泡卡。
  Widget _buildCompactResultRow(
    IdeColors colors,
    String status,
    Color statusColor,
    Color pillColor,
    String resultLine, {
    bool summaryIsResult = true,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: InkWell(
        onTap: () {
          setState(() => _expanded = !_expanded);
          if (_expanded) _scrollOutputToTail();
        },
        borderRadius: BorderRadius.circular(6),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Icon(
                commandToolIconForTest(widget.command),
                size: 13,
                color: colors.accent,
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  widget.command,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  softWrap: true,
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: 11.5,
                    height: 1.4,
                    fontFamily: 'Menlo',
                  ),
                ),
              ),
              if (resultLine.isNotEmpty) ...[
                const SizedBox(width: 6),
                Text(
                  resultLine,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: summaryIsResult ? colors.accent : colors.textMuted,
                    fontSize: 10.5,
                    height: 1.3,
                    fontFamily: 'Menlo',
                  ),
                ),
              ],
              const SizedBox(width: 6),
              if (widget.background) ...[
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 5,
                    vertical: 1,
                  ),
                  decoration: BoxDecoration(
                    color: colors.accentSoft,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Text(
                    '后台',
                    style: TextStyle(
                      color: colors.accent,
                      fontSize: 9.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
              ],
              Container(
                key: const ValueKey('commandBlockStatusPill'),
                padding: const EdgeInsets.symmetric(
                  horizontal: 6,
                  vertical: 1.5,
                ),
                decoration: BoxDecoration(
                  color: pillColor.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(99),
                ),
                child: Text(
                  status,
                  style: TextStyle(
                    color: statusColor,
                    fontSize: 10,
                    fontWeight: FontWeight.w600,
                    fontFamily: 'Menlo',
                  ),
                ),
              ),
              if (widget.command.isNotEmpty)
                _CommandBlockAction(
                  tooltip: _copiedCommand ? '已复制' : '复制命令',
                  icon: _copiedCommand
                      ? Icons.check_rounded
                      : Icons.content_copy_rounded,
                  color: _copiedCommand ? colors.statusOk : colors.textMuted,
                  onTap: _copyCommand,
                ),
              if (widget.output.isNotEmpty)
                _CommandBlockAction(
                  tooltip: _copied ? '已复制' : '复制输出',
                  icon: _copied ? Icons.check_rounded : Icons.copy_rounded,
                  color: _copied ? colors.statusOk : colors.textMuted,
                  onTap: _copyOutput,
                ),
              if (widget.onRerun != null)
                _CommandBlockAction(
                  tooltip: '重新执行',
                  icon: Icons.replay_rounded,
                  color: colors.textMuted,
                  onTap: () => widget.onRerun!(widget.command),
                ),
              if (widget.onOpenTerminal != null &&
                  shellLikeCommandForTest(widget.command))
                _CommandBlockAction(
                  tooltip: '在终端打开',
                  icon: Icons.open_in_new_rounded,
                  color: colors.textMuted,
                  onTap: () => widget.onOpenTerminal!(widget.command),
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
      ),
    );
  }
}

/// 两个分支几乎同高，滑入只会抖一下。展开仍走限高滚动容器，保证后续
/// 输出增量到达时行为与长输出一致。
class _CommandOutputBody extends StatelessWidget {
  const _CommandOutputBody({
    required this.expanded,
    required this.displayOutput,
    required this.previewLine,
    required this.colors,
    required this.scrollController,
  });

  final bool expanded;
  final String displayOutput;
  final String previewLine;
  final IdeColors colors;
  final ScrollController scrollController;

  @override
  Widget build(BuildContext context) {
    if (expanded && displayOutput.isNotEmpty) {
      return Padding(
        padding: const EdgeInsets.only(top: 4),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 260),
          child: Scrollbar(
            controller: scrollController,
            thumbVisibility: true,
            child: SingleChildScrollView(
              controller: scrollController,
              padding: const EdgeInsets.only(right: 6),
              child: SizedBox(
                width: double.infinity,
                child: chatCopyableText(
                  context,
                  displayOutput,
                  style: TextStyle(
                    color: colors.textSecondary,
                    fontSize: 11,
                    height: 1.4,
                    fontFamily: 'Menlo',
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }
    if (previewLine.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 2),
      child: Text(
        previewLine,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          color: colors.textMuted,
          fontSize: 11,
          fontFamily: 'Menlo',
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
          // 与跳转钮同口径：图标 13px 不变，padding 2→5 把热区抬到 23px。
          padding: const EdgeInsets.all(5),
          child: Icon(icon, size: 13, color: color),
        ),
      ),
    );
  }
}
