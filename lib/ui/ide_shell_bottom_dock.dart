part of 'ide_shell.dart';

/// T-DOCK：中间列底部停靠面板（资源管理器右侧、编辑器下方）——承载
/// 终端与浏览器控制台两个页签（VS Code/Trae 底部面板口径）。
/// 布局约束：只占中间列下部宽度，不占满工作区底部，不把三栏整体顶起；
/// 资源管理器与 AI 面板保持全高，仅编辑器让出下部空间。
/// 页签内容：终端=既有 TerminalPanel（会话随窗口 State 存活）；
/// 浏览器控制台=Agent 自研浏览器的 console 采集可视化（只读）。

enum _BottomPanelTab { terminal, console }

class _BottomDockPanel extends StatefulWidget {
  const _BottomDockPanel({
    required this.terminalModel,
    required this.browserService,
    required this.activeTab,
    required this.onTabChanged,
    required this.onClose,
    required this.onResize,
  });

  final TerminalPanelModel terminalModel;

  /// 本窗口认领的 Agent 浏览器 service（无 Agent 打开过的页面时为 null）。
  final BrowserService? browserService;

  final _BottomPanelTab activeTab;
  final ValueChanged<_BottomPanelTab> onTabChanged;
  final VoidCallback onClose;

  /// 顶部拖拽条调整高度（dy 向上拖为负 → 面板增高）。
  final ValueChanged<double> onResize;

  @override
  State<_BottomDockPanel> createState() => _BottomDockPanelState();
}

class _BottomDockPanelState extends State<_BottomDockPanel> {
  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _buildTabBar(context),
        Divider(height: 1, thickness: 1, color: IdeColors.of(context).border),
        Expanded(
          child: widget.activeTab == _BottomPanelTab.terminal
              ? TerminalPanel(
                  model: widget.terminalModel,
                  onClose: widget.onClose,
                  onResize: widget.onResize,
                )
              : _BrowserConsoleView(service: widget.browserService),
        ),
      ],
    );
  }

  Widget _buildTabBar(BuildContext context) {
    final colors = IdeColors.of(context);
    return SizedBox(
      height: 30,
      child: Row(
        children: [
          const SizedBox(width: 6),
          _dockTab(
            colors,
            label: '终端',
            selected: widget.activeTab == _BottomPanelTab.terminal,
            onTap: () => widget.onTabChanged(_BottomPanelTab.terminal),
          ),
          const SizedBox(width: 4),
          _dockTab(
            colors,
            label: '浏览器控制台',
            selected: widget.activeTab == _BottomPanelTab.console,
            onTap: () => widget.onTabChanged(_BottomPanelTab.console),
          ),
          const Spacer(),
          IconButton(
            tooltip: '收起面板',
            visualDensity: VisualDensity.compact,
            onPressed: widget.onClose,
            icon: Icon(
              Icons.close_rounded,
              size: 14,
              color: colors.textMuted,
            ),
          ),
        ],
      ),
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
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: selected ? colors.panelElevated : Colors.transparent,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: selected ? colors.borderStrong : Colors.transparent,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: selected ? colors.textPrimary : colors.textMuted,
            fontSize: 11.5,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
      ),
    );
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
        detail: 'Agent 通过 browser_open 打开页面后，这里可视化展示该页面的'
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
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  widget.service?.console.clear();
                  _sync();
                },
                child: Text(
                  '清空',
                  style: TextStyle(color: colors.textMuted, fontSize: 11),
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