part of 'ide_shell.dart';

/// T-DOCK：中间列底部停靠面板（资源管理器右侧、编辑器下方）——对齐
/// VS Code/Trae 底部面板的【单行标题栏】结构：
///   左侧面板级 tab：问题 / 输出 / 终端（终端只是其中一个视图）；
///   右侧终端会话操作簇：新建 +、会话选择器（sh·N ⌄）、关闭垃圾桶、
///   中断 ■、关闭面板 X；顶部整条细拖拽热区调高度（无居中 pill 把手）。
/// 布局约束：只占中间列下部宽度，不占满工作区底部，不把三栏整体顶起；
/// 资源管理器与 AI 面板保持全高，仅编辑器让出下部空间。
/// 页签内容：问题=ProblemsPanel（嵌入、无自带头部）；输出=Agent 自研
/// 浏览器 console 采集可视化（只读）；终端=TerminalPanel（会话随窗口 State 存活）。

enum _BottomPanelTab { terminal, console, problems }

class _BottomDockPanel extends StatefulWidget {
  const _BottomDockPanel({
    required this.terminalModel,
    required this.browserService,
    required this.diagnostics,
    required this.workspace,
    required this.activeTab,
    required this.onTabChanged,
    required this.onClose,
    required this.onResize,
  });

  final TerminalPanelModel terminalModel;

  /// 本窗口认领的 Agent 浏览器 service（无 Agent 打开过的页面时为 null）。
  final BrowserService? browserService;

  /// 问题面板数据源（嵌入底部坞，与侧栏 ProblemsPanel 同一 DiagnosticsStore）。
  final DiagnosticsStore diagnostics;
  final WorkspaceController workspace;

  final _BottomPanelTab activeTab;
  final ValueChanged<_BottomPanelTab> onTabChanged;
  final VoidCallback onClose;

  /// 顶部拖拽条调整高度（dy 向上拖为负 → 面板增高）。
  final ValueChanged<double> onResize;

  @override
  State<_BottomDockPanel> createState() => _BottomDockPanelState();
}

class _BottomDockPanelState extends State<_BottomDockPanel> {
  /// sh 选择器按钮锚点：点击时实测按钮宽度与位置，让下拉菜单与 sh 按钮等宽对齐。
  final GlobalKey _sessionButtonKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    widget.terminalModel.addListener(_onTerminalModel);
  }

  @override
  void didUpdateWidget(covariant _BottomDockPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.terminalModel, widget.terminalModel)) {
      oldWidget.terminalModel.removeListener(_onTerminalModel);
      widget.terminalModel.addListener(_onTerminalModel);
    }
  }

  @override
  void dispose() {
    widget.terminalModel.removeListener(_onTerminalModel);
    super.dispose();
  }

  /// 会话列表/忙碌/活动态变化时刷新标题栏（选择器、禁用态、计数）。
  void _onTerminalModel() {
    if (!mounted) return;
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _buildDragHandle(colors),
        _buildTabBar(context, colors),
        Divider(height: 1, thickness: 1, color: colors.border),
        Expanded(child: _buildContent()),
      ],
    );
  }

  /// 顶部细拖拽热区：整条可拖调高度，MouseRegion 给上下调整光标；
  /// 对齐 VS Code/Trae 面板上边缘 sash（无可见 pill 把手）。
  Widget _buildDragHandle(IdeColors colors) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onVerticalDragUpdate: (d) => widget.onResize(d.delta.dy),
      child: MouseRegion(
        cursor: SystemMouseCursors.resizeUpDown,
        child: const SizedBox(height: 6, width: double.infinity),
      ),
    );
  }

  Widget _buildTabBar(BuildContext context, IdeColors colors) {
    final isTerminal = widget.activeTab == _BottomPanelTab.terminal;
    return SizedBox(
      height: 34,
      child: Row(
        children: [
          const SizedBox(width: 8),
          // A9：页签区可横向滚动并让出右侧操作簇——此前固定项 + Spacer
          // 在窄窗口把关闭/终止按钮挤出可视区裁掉。
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _dockTab(
                    colors,
                    label: '问题',
                    selected: widget.activeTab == _BottomPanelTab.problems,
                    onTap: () => widget.onTabChanged(_BottomPanelTab.problems),
                  ),
                  const SizedBox(width: 2),
                  _dockTab(
                    colors,
                    label: '输出',
                    selected: widget.activeTab == _BottomPanelTab.console,
                    onTap: () => widget.onTabChanged(_BottomPanelTab.console),
                  ),
                  const SizedBox(width: 2),
                  _dockTab(
                    colors,
                    label: '终端',
                    selected: isTerminal,
                    onTap: () => widget.onTabChanged(_BottomPanelTab.terminal),
                  ),
                ],
              ),
            ),
          ),
          // 终端专属会话操作簇：仅终端 tab 显示（对齐 Trae 右侧 +/⌄/zsh/
          // 垃圾桶/中断/...）。问题/输出 tab 只保留面板关闭。
          if (isTerminal) ..._terminalActions(colors),
          _iconButton(
            colors,
            icon: Icons.close_rounded,
            tooltip: '关闭面板',
            onPressed: widget.onClose,
            size: 16,
          ),
          const SizedBox(width: 4),
        ],
      ),
    );
  }

  List<Widget> _terminalActions(IdeColors colors) {
    final model = widget.terminalModel;
    final hasSession = model.hasActive;
    return [
      _iconButton(
        colors,
        icon: Icons.add_rounded,
        tooltip: '新建终端会话',
        onPressed: model.creating
            ? null
            : () => unawaited(model.createSession()),
        size: 18,
      ),
      _sessionPicker(colors, model),
      _iconButton(
        colors,
        icon: Icons.delete_outline_rounded,
        tooltip: '终止并关闭当前终端',
        onPressed: hasSession ? _closeActiveSession : null,
        size: 17,
      ),
      const SizedBox(width: 6),
    ];
  }

  /// 垃圾桶：立即摘除当前会话并在后台终止进程（不等待 SIGTERM→SIGKILL 终止链、
  /// 不弹终止失败提示）；若删的是最后一个终端，同步直接收起整个底部面板（不
  /// 回落到无会话空态页）。垃圾桶仅终端页签可见，activeTab 恒为 terminal，
  /// 末尾判断为双保险。
  void _closeActiveSession() {
    final model = widget.terminalModel;
    model.closeSession(model.activeIndex);
    if (model.tabs.isEmpty && widget.activeTab == _BottomPanelTab.terminal) {
      widget.onClose();
    }
  }

  /// 终端会话选择器（对齐 Trae/VSCode 标题右侧的 `zsh ⌄`）：外显当前
  /// shell 与活动会话序号，下拉列出全部会话供切换，并提供新建入口。
  Widget _sessionPicker(IdeColors colors, TerminalPanelModel model) {
    final active = model.active;
    final label = active == null ? 'sh' : 'sh · ${active.title}';
    final enabled = model.tabs.isNotEmpty;
    // 不用 PopupMenuButton：它给菜单的默认最小宽 112 + IntrinsicWidth 的 56
    // 步进吸附会把弹层撑得比 sh 按钮宽。改为点击时实测按钮宽度，showMenu 传紧
    // 约束，菜单与 sh 按钮等宽并原位对齐（定位口径同 PopupMenuButton 默认 over）。
    return Tooltip(
      message: '终端会话',
      child: InkWell(
        onTap: enabled
            ? () => unawaited(_openSessionMenu(model, colors))
            : null,
        child: Padding(
          key: _sessionButtonKey,
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.terminal_rounded,
                size: 14,
                color: colors.textSecondary,
              ),
              const SizedBox(width: 5),
              Text(
                label,
                style: TextStyle(
                  fontFamily: 'Menlo',
                  fontSize: 12,
                  color: colors.textSecondary,
                ),
              ),
              Icon(
                Icons.arrow_drop_down_rounded,
                size: 16,
                color: colors.textMuted,
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 打开 sh 会话下拉：菜单宽度紧约束为按钮实测宽度（等宽对齐），并处理
  /// 切换/新建选择。位置按 PopupMenuButton 默认 `PopupMenuPosition.over` +
  /// Offset.zero 由按钮矩形相对 overlay 计算，弹层向下展开、越界自动上翻。
  Future<void> _openSessionMenu(
    TerminalPanelModel model,
    IdeColors colors,
  ) async {
    final buttonContext = _sessionButtonKey.currentContext;
    if (buttonContext == null) return;
    final buttonBox = buttonContext.findRenderObject();
    if (buttonBox is! RenderBox) return;
    final overlayBox = Navigator.of(
      buttonContext,
    ).overlay?.context.findRenderObject();
    if (overlayBox is! RenderBox) return;

    final buttonWidth = buttonBox.size.width;
    final position = RelativeRect.fromRect(
      Rect.fromPoints(
        buttonBox.localToGlobal(Offset.zero, ancestor: overlayBox),
        buttonBox.localToGlobal(
          buttonBox.size.bottomRight(Offset.zero),
          ancestor: overlayBox,
        ),
      ),
      Offset.zero & overlayBox.size,
    );

    final selected = await showMenu<String>(
      context: buttonContext,
      position: position,
      constraints: BoxConstraints(minWidth: buttonWidth, maxWidth: buttonWidth),
      items: <PopupMenuEntry<String>>[
        for (var i = 0; i < model.tabs.length; i++)
          PopupMenuItem<String>(
            value: 'sel:$i',
            height: 28,
            // 等宽菜单外宽≈sh 按钮，内边距与按钮自身的 6 对齐：给「新建会话」
            // 留足宽度不省略，且菜单图标与按钮图标左缘对齐。
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Row(
              children: [
                Icon(
                  i == model.activeIndex
                      ? Icons.check_rounded
                      : Icons.terminal_rounded,
                  size: 14,
                  color: i == model.activeIndex
                      ? colors.accent
                      : colors.textMuted,
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    '终端 ${model.tabs[i].title}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: colors.textPrimary),
                  ),
                ),
              ],
            ),
          ),
        if (model.tabs.isNotEmpty) const PopupMenuDivider(height: 10),
        PopupMenuItem<String>(
          value: 'new',
          height: 28,
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: Row(
            children: [
              Icon(Icons.add_rounded, size: 14, color: colors.textMuted),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  '新建会话',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: colors.textPrimary),
                ),
              ),
            ],
          ),
        ),
      ],
    );

    if (!mounted || selected == null) return;
    if (selected == 'new') {
      unawaited(model.createSession());
    } else if (selected.startsWith('sel:')) {
      final i = int.tryParse(selected.substring(4));
      if (i != null) model.setActive(i);
    }
  }

  Widget _iconButton(
    IdeColors colors, {
    required IconData icon,
    required String tooltip,
    required VoidCallback? onPressed,
    double size = 18,
    Color? tint,
  }) {
    return IconButton(
      tooltip: tooltip,
      visualDensity: VisualDensity.compact,
      onPressed: onPressed,
      icon: Icon(icon, size: size, color: tint ?? colors.textMuted, semanticLabel: tooltip),
    );
  }

  Widget _dockTab(
    IdeColors colors, {
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 120),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: selected ? colors.panelElevated : Colors.transparent,
          borderRadius: BorderRadius.circular(6),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: selected ? colors.textPrimary : colors.textMuted,
            fontSize: 12,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
      ),
    );
  }

  Widget _buildContent() {
    switch (widget.activeTab) {
      case _BottomPanelTab.problems:
        return ProblemsPanel(
          diagnostics: widget.diagnostics,
          workspace: widget.workspace,
          showHeader: false,
        );
      case _BottomPanelTab.console:
        return _BrowserConsoleView(service: widget.browserService);
      case _BottomPanelTab.terminal:
        return TerminalPanel(model: widget.terminalModel);
    }
  }
}

/// T-DOCK：浏览器控制台可视化——Agent 自研浏览器的 console 采集只读
/// 展示（BrowserConsoleStore 环形缓冲，上限 500 条，红action已脱敏）。
/// 轮询刷新（与终端面板同思路，700ms）：无认领 service 或空采集时给
/// 引导空态；错误类条目按语义色高亮，长条目限 4 行 + ellipsis。
class _BrowserConsoleView extends StatefulWidget {
  const _BrowserConsoleView({required this.service});

  final BrowserService? service;

  @override
  State<_BrowserConsoleView> createState() => _BrowserConsoleViewState();
}

class _BrowserConsoleViewState extends State<_BrowserConsoleView> {
  static const Duration _pollInterval = Duration(milliseconds: 700);
  Timer? _pollTimer;
  final ScrollController _scroll = ScrollController();
  List<BrowserConsoleEntry> _entries = const [];

  @override
  void initState() {
    super.initState();
    _pollTimer = Timer.periodic(_pollInterval, (_) => _sync());
    _sync();
  }

  @override
  void didUpdateWidget(covariant _BrowserConsoleView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.service, widget.service)) _sync();
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  /// E4：清空控制台——快照暂存，SnackBar「撤销」回填（restoreAll 保留
  /// 原 seq，tail 口径不乱）。
  void _clearConsole() {
    final service = widget.service;
    if (service == null) return;
    final snapshot = service.console.clearAndSnapshot();
    _sync();
    if (snapshot.isEmpty || !mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 4),
        content: const Text('控制台已清空'),
        action: SnackBarAction(
          label: '撤销',
          onPressed: () {
            service.console.restoreAll(snapshot);
            _sync();
          },
        ),
      ),
    );
  }

  void _sync() {
    final service = widget.service;
    if (service == null) {
      if (_entries.isNotEmpty && mounted) {
        setState(() => _entries = const []);
      }
      return;
    }
    final next = service.console.tail(200);
    if (next.length == _entries.length) {
      var same = true;
      for (var i = 0; i < next.length; i++) {
        if (next[i].seq != _entries[i].seq) {
          same = false;
          break;
        }
      }
      if (same) return;
    }
    if (!mounted) return;
    setState(() => _entries = next);
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    if (widget.service == null) {
      return EmptyState(
        icon: Icons.public_off_rounded,
        title: '暂无浏览器会话',
        detail:
            'Agent 通过 browser_open 打开页面后，这里可视化展示该页面的'
            'console 日志与错误（只读，数据来自自研浏览器采集）',
      );
    }
    if (_entries.isEmpty) {
      return EmptyState(
        icon: Icons.terminal_rounded,
        title: '暂无控制台输出',
        detail: '当前页面的 console.log/warn/error 与未捕获异常会实时出现在这里',
        action: OutlinedButton.icon(
          onPressed: _sync,
          icon: const Icon(Icons.refresh_rounded, size: 14),
          label: const Text('刷新'),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
          decoration: BoxDecoration(
            color: colors.panelHover,
            border: Border(bottom: BorderSide(color: colors.border)),
          ),
          child: Row(
            children: [
              Text(
                '最近 ${_entries.length} 条',
                style: TextStyle(color: colors.textMuted, fontSize: 11),
              ),
              const Spacer(),
              // E4（2026-12-22 轮）：破坏性操作零防护——此前 11px 纯文本
              // GestureDetector 无热区/Tooltip/图标，误触即丢 500 条环形
              // 缓冲且不可撤销。改 IconButton+Tooltip+热区，清空前暂存
              // 快照，SnackBar 提供「撤销」回填。
              IconButton(
                tooltip: '清空控制台',
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(
                  minWidth: 28,
                  minHeight: 28,
                ),
                padding: EdgeInsets.zero,
                iconSize: 15,
                onPressed: _clearConsole,
                icon: Icon(
                  Icons.delete_sweep_rounded,
                  semanticLabel: '清空控制台',
                  color: colors.textMuted,
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: Container(
            color: colors.inputFill,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            child: ListView.builder(
              controller: _scroll,
              reverse: true,
              itemCount: _entries.length,
              itemBuilder: (context, i) {
                final e = _entries[_entries.length - 1 - i];
                return Padding(
                  padding: const EdgeInsets.symmetric(vertical: 1),
                  child: Text(
                    e.format(),
                    maxLines: 4,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: 'Menlo',
                      fontSize: 11.5,
                      height: 1.35,
                      color: _consoleColor(e.type, colors),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }

  Color _consoleColor(String type, IdeColors colors) {
    switch (type) {
      case 'error':
      case 'pageError':
      case 'onPageError':
      case 'exception':
      case 'unhandledrejection':
        return colors.statusError;
      case 'warn':
      case 'warning':
        return colors.statusWarn;
      case 'nav':
        return colors.accent;
      default:
        return colors.textSecondary;
    }
  }
}
