part of 'ide_shell.dart';

/// 编辑器面板/标签

/// 标签右键菜单动作（VS Code / Trae 标签栏同口径的最小集）。
enum _TabContextAction {
  close,
  closeOthers,
  closeRight,
  closeAll,
  copyPath,
  copyRelativePath,
  revealInFileManager,
}

/// 标签右键菜单：关闭 / 关闭其他 / 关闭右侧 / 复制路径 / 复制相对路径 /
/// 在文件管理器中显示。
///
/// 关闭一律走外壳守卫（`_requestCloseTab`），脏标签会先问保存/不保存/取消；
/// 批量关闭时用户按"取消"即停手，不继续关后面的标签。浏览器页等虚拟路径
/// 不提供"复制相对路径 / 在文件管理器中显示"。
Future<void> _showTabContextMenu({
  required BuildContext context,
  required WorkspaceController workspace,
  required OpenEditorTab tab,
  required int index,
  required Offset globalPosition,
}) async {
  final isVirtual = tab.kind == FileKind.browser;
  // await 前取外壳引用：菜单关闭后再碰 context 会触发
  // use_build_context_synchronously。
  final shell = context.findAncestorStateOfType<_IdeShellState>();
  final tabs = workspace.tabs;
  final rightCount = tabs.length - 1 - index;
  final otherCount = tabs.length - 1;
  final action = await _showCodexContextMenu<_TabContextAction>(
    context: context,
    globalPosition: globalPosition,
    width: 240,
    items: [
      _CodexContextMenuItem(
        value: _TabContextAction.close,
        icon: Icons.close_rounded,
        title: '关闭',
        subtitle: '有未保存改动时会先询问',
      ),
      if (otherCount > 0)
        _CodexContextMenuItem(
          value: _TabContextAction.closeOthers,
          icon: Icons.tab_unselected_rounded,
          title: '关闭其他',
          subtitle: '保留当前标签，其余 $otherCount 个逐个关闭',
        ),
      if (rightCount > 0)
        _CodexContextMenuItem(
          value: _TabContextAction.closeRight,
          icon: Icons.keyboard_tab_rounded,
          title: '关闭右侧',
          subtitle: '关闭右侧 $rightCount 个标签',
        ),
      if (tabs.length > 1)
        _CodexContextMenuItem(
          value: _TabContextAction.closeAll,
          icon: Icons.close_fullscreen_rounded,
          title: '关闭全部',
          subtitle: '关闭全部 ${tabs.length} 个标签，脏标签先询问',
        ),
      if (!isVirtual)
        _CodexContextMenuItem(
          value: _TabContextAction.copyPath,
          icon: Icons.content_copy_rounded,
          title: '复制路径',
          subtitle: '绝对路径写入剪贴板',
        ),
      if (!isVirtual && workspace.rootPath != null)
        _CodexContextMenuItem(
          value: _TabContextAction.copyRelativePath,
          icon: Icons.content_paste_go_rounded,
          title: '复制相对路径',
          subtitle: '相对项目根目录',
        ),
      if (!isVirtual)
        _CodexContextMenuItem(
          value: _TabContextAction.revealInFileManager,
          icon: Icons.folder_open_rounded,
          title: '在文件管理器中显示',
          subtitle: '打开访达并定位该文件',
        ),
    ],
  );
  if (action == null) return;

  /// 单个关闭：有外壳走守卫，无外壳（异常时序）退回裸关闭。
  Future<void> closePath(String path) async {
    if (shell == null) {
      workspace.closeTab(path);
      return;
    }
    await shell._requestCloseTab(path);
  }

  /// 批量顺序关闭（关闭其他/关闭右侧/关闭全部同一口径）：逐个走 [closePath]
  /// 脏标签守卫；取消/保存失败即停手。编排与停手判定见
  /// [closeTabsSequentially]（抽成顶层以便脱离外壳 Widget 做行为单测）。
  Future<void> closeSequentially(Iterable<OpenEditorTab> targets) {
    return closeTabsSequentially(
      paths: targets.map((t) => t.path),
      closeOne: closePath,
      isStillOpen: (path) => workspace.tabs.any((t) => t.path == path),
    );
  }

  switch (action) {
    case _TabContextAction.close:
      await closePath(tab.path);
    case _TabContextAction.closeOthers:
      await closeSequentially(tabs.where((t) => t.path != tab.path));
    case _TabContextAction.closeRight:
      await closeSequentially(tabs.skip(index + 1));
    case _TabContextAction.closeAll:
      await closeSequentially(tabs);
    case _TabContextAction.copyPath:
      await Clipboard.setData(ClipboardData(text: tab.path));
      if (!context.mounted) return;
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(SnackBar(content: Text('已复制路径：${p.basename(tab.path)}')));
    case _TabContextAction.copyRelativePath:
      final root = workspace.rootPath;
      final text = root == null ? tab.path : p.relative(tab.path, from: root);
      await Clipboard.setData(ClipboardData(text: text));
      if (!context.mounted) return;
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(SnackBar(content: Text('已复制相对路径：$text')));
    case _TabContextAction.revealInFileManager:
      await workspace.revealInFileManager(tab.path);
  }
}

/// 批量顺序关闭编排（标签右键「关闭其他 / 关闭右侧 / 关闭全部」共用）。
///
/// 逐个路径调 [closeOne]（生产侧为走脏标签守卫的 `_requestCloseTab`）；
/// 关闭后用 [isStillOpen] 复检：该路径仍在标签列表 = 用户在
/// 「保存/不保存/取消」点了取消，或保存失败未关——立即停手，剩余目标保留，
/// 不再继续关闭后面的标签（VS Code / Trae 同口径）。
///
/// 抽成顶层纯函数（不依赖 BuildContext/外壳 State）以便脱离 Widget 做
/// 行为单测；菜单侧仅注入 `closePath` 与 `workspace.tabs` 复检。
Future<void> closeTabsSequentially({
  required Iterable<String> paths,
  required Future<void> Function(String path) closeOne,
  required bool Function(String path) isStillOpen,
}) async {
  for (final path in paths.toList()) {
    await closeOne(path);
    if (isStillOpen(path)) break;
  }
}

/// 编辑器面板整体缩放（⌘+ / ⌘- / ⌘0，等效 VS Code / Trae 的 zoomLevel）。
///
/// 用 `Transform.scale` + 逻辑尺寸按缩放反比收缩：字号、行高、字符宽度量
/// 一律不动，所以光标、诊断波浪线、ghost 文本、副光标的位置天然一致——
/// 逐处改 fontSize 的写法很容易让这些度量各走一套而对不齐。
/// dpr 同步乘缩放，放大后文字仍按物理像素密度光栅化，不发糊。
Widget _zoomWrap(double zoom, Widget child) {
  if ((zoom - 1).abs() < 0.001) return child;
  return LayoutBuilder(
    builder: (context, constraints) {
      final mq = MediaQuery.of(context);
      final bounded =
          constraints.hasBoundedWidth && constraints.hasBoundedHeight;
      final logicalW = bounded ? constraints.maxWidth / zoom : null;
      final logicalH = bounded ? constraints.maxHeight / zoom : null;
      return ClipRect(
        child: Align(
          alignment: Alignment.topLeft,
          child: Transform.scale(
            scale: zoom,
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: logicalW,
              height: logicalH,
              child: MediaQuery(
                data: mq.copyWith(
                  size: bounded ? Size(logicalW!, logicalH!) : mq.size,
                  devicePixelRatio: mq.devicePixelRatio * zoom,
                ),
                child: child,
              ),
            ),
          ),
        ),
      );
    },
  );
}

class _EditorPanel extends StatelessWidget {
  const _EditorPanel({required this.workspace, required this.editorKey});

  final WorkspaceController workspace;
  final GlobalKey<CodeEditorPaneState> editorKey;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final settings = SettingsScope.of(context);
    final tabs = workspace.tabs;
    final active = workspace.activeTab;

    // ⌘+ / ⌘- / ⌘0 缩放整块编辑器面板（见 _zoomWrap）。
    return _zoomWrap(
      settings.editorZoomPercent / 100.0,
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            height: 44,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: colors.border)),
            ),
            child: tabs.isEmpty
                ? Align(
                    alignment: Alignment.centerLeft,
                    child: Padding(
                      padding: const EdgeInsets.only(left: 6),
                      child: Text(
                        '编辑器',
                        style: TextStyle(
                          color: colors.textMuted,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  )
                : _TabStripScroll(
                    tabs: tabs,
                    // Trae：标签彼此紧贴，靠各自 1px 右边框分隔，不留缝。
                    buildTab: (context, index, tab) {
                      // R1-D6：按路径加 key，关闭中间标签后 hover 高亮不错挂。
                      return _EditorTab(
                        key: ValueKey(tab.path),
                        label: tab.name,
                        kind: tab.kind,
                        dirty: tab.isDirty,
                        selected: tab.path == workspace.activePath,
                        onTap: () {
                          workspace.activateTab(tab.path);
                          // 点标签 = 明确要它留下：预览位转正，不再被下一次单击顶掉。
                          if (tab.isTransient) workspace.pinTab(tab.path);
                        },
                        onClose: () => workspace.closeTab(tab.path),
                        onSecondaryTapDown: (pos) => unawaited(
                          _showTabContextMenu(
                            context: context,
                            workspace: workspace,
                            tab: tab,
                            index: index,
                            globalPosition: pos,
                          ),
                        ),
                        onMiddleClick: () {
                          final shell = context
                              .findAncestorStateOfType<_IdeShellState>();
                          if (shell == null) {
                            workspace.closeTab(tab.path);
                            return;
                          }
                          unawaited(shell._requestCloseTab(tab.path));
                        },
                        // 两类临时标签分开：isPreview=项目外、isTransient=单击预览位。
                        preview: tab.isPreview,
                        previewPath: tab.isPreview ? tab.path : null,
                        transient: tab.isTransient,
                        onPin: () => workspace.pinTab(tab.path),
                        onCloseGuarded: () {
                          final shell = context
                              .findAncestorStateOfType<_IdeShellState>();
                          if (shell == null) {
                            workspace.closeTab(tab.path);
                            return;
                          }
                          unawaited(shell._requestCloseTab(tab.path));
                        },
                      );
                    },
                  ),
          ),
          Expanded(
            child: active == null
                ? EmptyEditorPane(
                    hasWorkspace: workspace.hasWorkspace,
                    onOpenFolder: () {
                      context
                          .findAncestorStateOfType<_IdeShellState>()
                          ?._pickAndOpenFolderGuarded();
                    },
                    onOpenInNewWindow: () {
                      context
                          .findAncestorStateOfType<_IdeShellState>()
                          ?._openInNewWindowGuarded();
                    },
                    recentProjects: settings.recentProjects,
                    onOpenRecent: (path) {
                      context
                          .findAncestorStateOfType<_IdeShellState>()
                          ?._openFolderGuarded(path);
                    },
                    onOpenRecentInNewWindow: (path) {
                      context
                          .findAncestorStateOfType<_IdeShellState>()
                          ?._openRecentInNewWindowGuarded(path);
                    },
                    onRemoveRecent: (path) =>
                        settings.removeRecentProject(path),
                    // UI-2：速查卡行动分发——全部落到宿主既有命令处理器
                    // （与命令面板/快捷键/菜单同链路，不新建平行机制）。
                    onRunCommand: (cmd) {
                      final shell = context
                          .findAncestorStateOfType<_IdeShellState>();
                      if (shell == null) return;
                      switch (cmd) {
                        case WelcomeCommand.palette:
                          shell._openPalette();
                        case WelcomeCommand.save:
                          unawaited(shell._saveActiveFile());
                        case WelcomeCommand.quickOpen:
                          shell._openQuickOpen();
                        case WelcomeCommand.nextTab:
                          shell._workspace.activateNextTab(1);
                        case WelcomeCommand.newChat:
                          unawaited(ChatScope.of(context).newChat());
                        case WelcomeCommand.terminal:
                          shell._openBottomPanel(_BottomPanelTab.terminal);
                        case WelcomeCommand.console:
                          shell._openBottomPanel(_BottomPanelTab.console);
                      }
                    },
                  )
                : FilePreviewPane(
                    key: ValueKey(active.path),
                    tab: active,
                    editorKey: editorKey,
                    // F11：页面标签页空态/标题栏关闭出口 → 外壳守卫（脏标签先问保存）。
                    onClose: () {
                      final shell = context
                          .findAncestorStateOfType<_IdeShellState>();
                      if (shell == null) {
                        workspace.closeTab(active.path);
                        return;
                      }
                      unawaited(shell._requestCloseTab(active.path));
                    },
                    onSaved: (path) async {
                      try {
                        await CheckpointScope.of(context).checkpoint(
                          message: '用户编辑 ${p.basename(path)}',
                          kind: 'user-edit',
                        );
                      } catch (_) {}
                      if (!context.mounted) return;
                      await ChatScope.of(context).attachUserEditedFile(path);
                    },
                  ),
          ),
          Container(
            height: 28,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: BoxDecoration(
              color: colors.panel,
              border: Border(top: BorderSide(color: colors.border)),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    active == null
                        ? '未打开文件'
                        : workspace.rootPath == null
                        // Agent 页可无工作区打开：p.relative(from:null) 会回落到
                        // 进程 cwd 拼出误导路径，此时只显示文件名。
                        ? p.basename(active.path)
                        : p.relative(active.path, from: workspace.rootPath),
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: colors.textMuted, fontSize: 11),
                  ),
                ),
                _ProblemsStatusChip(
                  onOpenProblems: () {
                    final shell = context
                        .findAncestorStateOfType<_IdeShellState>();
                    shell?._onActivityTap(ActivityItem.problems);
                  },
                ),
                const SizedBox(width: 10),
                Flexible(
                  child: Text(
                    active == null ? '' : _statusLabel(active),
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: colors.textMuted, fontSize: 11),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  String _statusLabel(OpenEditorTab tab) {
    switch (tab.kind) {
      case FileKind.text:
        final lang = CodeLanguage.fromFileName(tab.name);
        final dirty = tab.isDirty ? ' · 未保存' : '';
        return '${lang.label} · UTF-8$dirty';
      case FileKind.image:
        return '图片';
      case FileKind.svg:
        return tab.isDirty ? 'SVG · 未保存' : 'SVG';
      case FileKind.document:
        return '文档 · 只读';
      case FileKind.unsupported:
        return '二进制';
      case FileKind.browser:
        return 'Agent 页面';
    }
  }
}

class _ProblemsStatusChip extends StatelessWidget {
  const _ProblemsStatusChip({required this.onOpenProblems});

  final VoidCallback onOpenProblems;

  @override
  Widget build(BuildContext context) {
    final store = DiagnosticsScope.maybeOf(context);
    if (store == null) return const SizedBox.shrink();
    return AnimatedBuilder(
      animation: store,
      builder: (context, _) {
        final errors = store.errorCount;
        final warnings = store.warningCount;
        // E17：状态栏英文硬编码改中文——与其余状态栏项语言一致。
        final label = (errors == 0 && warnings == 0)
            ? '无问题'
            : '✕$errors  ⚠$warnings';
        // E14：语义状态色随亮暗主题切换。
        final color = errors > 0
            ? IdeColors.of(context).statusError
            : warnings > 0
            ? IdeColors.of(context).statusWarn
            : IdeColors.of(context).textMuted;
        return InkWell(
          onTap: onOpenProblems,
          borderRadius: BorderRadius.circular(4),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            child: Text(label, style: TextStyle(color: color, fontSize: 11)),
          ),
        );
      },
    );
  }
}

/// 编辑器标签条：横向滚动容器。
///
/// 此前是裸 horizontal ListView：鼠标滚轮（垂直 dy）对它完全无效，标签一多
/// 右侧那几个既滚不到也拖不到（触摸板双指横滑能滚，鼠标用户只能干瞪眼）。
/// 这里补三件事：
/// 1. 滚轮 / 触摸板纵向滚动 → 横向滚动（dy 优先，dx 兜底）；
/// 2. 按住左右拖 → 横向平移（触摸板 pan 仍由 ListView 自身处理）；
/// 3. 可见滚动条，拖滑块也能到底。
class _TabStripScroll extends StatefulWidget {
  const _TabStripScroll({required this.tabs, required this.buildTab});

  final List<OpenEditorTab> tabs;
  final Widget Function(BuildContext context, int index, OpenEditorTab tab)
  buildTab;

  @override
  State<_TabStripScroll> createState() => _TabStripScrollState();
}

class _TabStripScrollState extends State<_TabStripScroll> {
  final ScrollController _ctrl = ScrollController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _scrollBy(double delta) {
    if (!_ctrl.hasClients || delta == 0) return;
    final pos = _ctrl.position;
    final target = (pos.pixels + delta).clamp(0.0, pos.maxScrollExtent);
    if ((target - pos.pixels).abs() < 0.01) return;
    _ctrl.jumpTo(target);
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerSignal: (event) {
        if (event is! PointerScrollEvent) return;
        // 鼠标滚轮只给 dy；触摸板横向双指滑会给 dx（ListView 自己也会处理，
        // 这里随 dy 一起吸收，避免两套滚动源打架）。
        final delta = event.scrollDelta.dy != 0
            ? event.scrollDelta.dy
            : event.scrollDelta.dx;
        _scrollBy(delta);
      },
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        // 鼠标按住左右拖：桌面滚轮之外的第二条通道（触摸板的 pan 由
        // ListView 原生消费，不受影响）。
        onHorizontalDragUpdate: (d) => _scrollBy(-d.delta.dx),
        child: Scrollbar(
          controller: _ctrl,
          thickness: 3,
          child: ListView.separated(
            controller: _ctrl,
            scrollDirection: Axis.horizontal,
            // Clamping：滚到位就停，不来回回弹。
            physics: const ClampingScrollPhysics(),
            itemCount: widget.tabs.length,
            separatorBuilder: (_, _) => const SizedBox.shrink(),
            itemBuilder: (context, index) =>
                widget.buildTab(context, index, widget.tabs[index]),
          ),
        ),
      ),
    );
  }
}

class _EditorTab extends StatefulWidget {
  // R1-D6：开放 super.key，供标签列表按路径传 ValueKey。
  const _EditorTab({
    super.key,
    required this.label,
    required this.kind,
    required this.dirty,
    required this.selected,
    required this.onTap,
    required this.onClose,
    this.preview = false,
    this.previewPath,
    this.transient = false,
    this.onPin,
    this.onCloseGuarded,
    this.onSecondaryTapDown,
    this.onMiddleClick,
  });

  final String label;
  final FileKind kind;
  final bool dirty;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onClose;

  /// 临时预览标签（项目外文件）：标题加「预览」后缀 + 斜体，悬停显示完整路径，
  /// 让用户一眼看出它不属于当前项目、关闭即不再回来。
  final bool preview;
  final String? previewPath;

  /// 单击预览位标签（区内文件）：斜体 + 悬停说明「双击或编辑后保留」。
  final bool transient;

  /// 双击标签 = 转正（不再被下一次单击顶掉）。
  final VoidCallback? onPin;

  /// 关闭出口（脏标签先问保存/不保存/取消；由外壳提供）。
  final VoidCallback? onCloseGuarded;

  /// 右键：弹出标签菜单（关闭/关闭其他/关闭右侧/复制路径/在文件管理器中显示）。
  final void Function(Offset globalPosition)? onSecondaryTapDown;

  /// 中键点击：立即关闭（VS Code / Trae 同习惯），仍走脏标签守卫。
  final VoidCallback? onMiddleClick;

  @override
  State<_EditorTab> createState() => _EditorTabState();
}

class _EditorTabState extends State<_EditorTab> {
  bool _hover = false;

  /// 标签显示文案：脏标记 + 预览后缀（项目外临时文件）。
  String get _displayLabel {
    final marked = widget.preview || widget.transient;
    final base = marked ? '${widget.label} · 预览' : widget.label;
    return widget.dirty ? '• $base' : base;
  }

  // D9：激活的标签滚入可视区——横向标签列表切换/新开文件后高亮项可能
  // 落在视口外（尤其新 tab 追加在尾部），激活即经 ensureVisible 带回。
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
  void didUpdateWidget(covariant _EditorTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selected && !oldWidget.selected) {
      _scheduleEnsureVisible();
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        // 右键弹标签菜单、中键关闭：VS Code / Trae 的标签栏习惯，此前两者
        // 都无入口（右键落到 nothing、中键无响应）。
        onSecondaryTapDown: widget.onSecondaryTapDown == null
            ? null
            : (details) => widget.onSecondaryTapDown!(details.globalPosition),
        // 中键按下即关（Trackpad 无中键，外接鼠标用）。
        onTertiaryTapDown: widget.onMiddleClick == null
            ? null
            : (_) => widget.onMiddleClick!(),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          // Trae / VS Code 口径：标签是满高的平直卡片，没有圆角胶囊感，靠
          // 右侧 1px 分隔线区分相邻标签；选中项用编辑器底色 + 顶部主题线。
          height: 43,
          padding: const EdgeInsets.only(left: 12, right: 6),
          decoration: BoxDecoration(
            color: widget.selected
                ? colors.panelElevated
                : _hover
                ? colors.panelHover
                : Colors.transparent,
            borderRadius: BorderRadius.zero,
            border: Border(
              right: BorderSide(color: colors.border),
              top: BorderSide(
                color: widget.selected ? colors.accent : Colors.transparent,
                width: 2,
              ),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                _tabIcon(widget.kind),
                size: 14,
                color: widget.selected ? colors.accent : colors.textMuted,
              ),
              const SizedBox(width: 6),
              // 长文件名/URL 收敛到 180px 上限 + ellipsis，
              // 长 tab 不再占满整条标签栏；A12：悬停 Tooltip 显示完整标题。
              Tooltip(
                message: widget.preview
                    ? '${widget.previewPath ?? widget.label}\n临时预览：不在当前项目中，关闭后不会保留'
                    : widget.transient
                    ? '${widget.label}\n预览标签：编辑或再次点击后保留，下一次单击会被替换'
                    : widget.label,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 180),
                  child: Text(
                    _displayLabel,
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: widget.selected
                          ? colors.textPrimary
                          : colors.textMuted,
                      fontSize: 12.5,
                      fontWeight: widget.selected
                          ? FontWeight.w600
                          : FontWeight.w400,
                      fontStyle: widget.preview || widget.transient
                          ? FontStyle.italic
                          : FontStyle.normal,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 2),
              Semantics(
                label: '关闭标签页',
                button: true,
                child: InkWell(
                  // 脏标签先问「保存/不保存/取消」，不静默丢编辑。
                  onTap: widget.onCloseGuarded ?? widget.onClose,
                  borderRadius: BorderRadius.circular(6),
                  child: Padding(
                    padding: const EdgeInsets.all(4),
                    child: Icon(
                      Icons.close_rounded,
                      size: 14,
                      color: (_hover || widget.selected)
                          ? colors.textSecondary
                          : colors.textMuted,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  IconData _tabIcon(FileKind kind) {
    switch (kind) {
      case FileKind.text:
        return Icons.data_object_rounded;
      case FileKind.image:
      case FileKind.svg:
        return Icons.image_rounded;
      case FileKind.document:
        return Icons.description_rounded;
      case FileKind.unsupported:
        return Icons.insert_drive_file_rounded;
      case FileKind.browser:
        return Icons.public_rounded;
    }
  }
}

/// B3-5：恢复三选项（Cline Restore Files / Restore Task Only /
/// Restore Files&Task；https://docs.cline.bot/core-workflows/checkpoints）
/// ——文件回退与对话截断显式解耦，供回退入口三选对话框路由。
enum _ChatRestoreChoice {
  /// 仅回退文件改动：撤销版本节点、对话保留。
  filesOnly,

  /// 仅截断对话：删本条之后对话、文件改动全部保留（复用 B1-7 数据层）。
  taskOnly,

  /// 全部回退：先版本回退再对话截断（顺序执行）。
  both,
}
