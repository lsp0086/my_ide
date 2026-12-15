part of 'ide_shell.dart';

/// 输入区：软菜单/设置 chip

/// @ 提及弹层 UI 状态：上下文（token 范围/kind/参数字串）+ 候选列表 +
/// 键盘选中项。每次输入变化整体重建（选中项归零），不做增量 diff。
class _MentionUiState {
  const _MentionUiState({
    required this.context,
    required this.candidates,
    this.selected = 0,
  });

  final MentionContext context;
  final List<MentionCandidate> candidates;
  final int selected;

  _MentionUiState withSelected(int next) => _MentionUiState(
    context: context,
    candidates: candidates,
    selected: next,
  );
}

class _CodexSoftButton extends StatelessWidget {
  const _CodexSoftButton({
    required this.label,
    required this.onTap,
    this.destructive = false,
  });

  final String label;
  final VoidCallback onTap;
  final bool destructive;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    // E14：语义状态色随亮暗主题切换（此前三处错误红裸字面量）。
    final borderColor = destructive
        ? colors.statusError.withValues(alpha: 0.33)
        : colors.borderStrong;
    final fg = destructive ? colors.statusError : colors.textSecondary;
    final bg = destructive
        ? colors.statusError.withValues(alpha: 0.08)
        : colors.panelHover;
    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: borderColor),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: fg,
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ),
    );
  }
}

Future<bool?> _showCodexConfirmDialog({
  required BuildContext context,
  required String title,
  required String message,
  required String confirmLabel,
  bool destructive = false,
}) {
  // R1-D10：颜色在 builder 内取——弹层挂起期间切主题不刷新旧主题色。
  return showGeneralDialog<bool>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'dismiss',
    barrierColor: Colors.black.withValues(alpha: 0.28),
    transitionDuration: const Duration(milliseconds: 140),
    pageBuilder: (dialogContext, _, _) {
      final colors = IdeColors.of(dialogContext);
      return Center(
        child: Material(
          color: Colors.transparent,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Container(
              margin: const EdgeInsets.symmetric(horizontal: 24),
              padding: const EdgeInsets.fromLTRB(18, 16, 18, 14),
              decoration: BoxDecoration(
                color: colors.panelElevated,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: colors.borderStrong),
                boxShadow: [
                  BoxShadow(
                    color: colors.shadow,
                    blurRadius: 24,
                    offset: const Offset(0, 10),
                  ),
                ],
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      color: colors.textPrimary,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    message,
                    style: TextStyle(
                      color: colors.textSecondary,
                      fontSize: 13,
                      height: 1.45,
                    ),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      _CodexSoftButton(
                        label: '取消',
                        onTap: () => Navigator.of(dialogContext).pop(false),
                      ),
                      const SizedBox(width: 8),
                      _CodexSoftButton(
                        label: confirmLabel,
                        destructive: destructive,
                        onTap: () => Navigator.of(dialogContext).pop(true),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    },
    transitionBuilder: (dialogContext, anim, _, child) {
      final curved = CurvedAnimation(parent: anim, curve: Curves.easeOutCubic);
      return FadeTransition(
        opacity: curved,
        child: ScaleTransition(
          scale: Tween(begin: 0.97, end: 1.0).animate(curved),
          child: child,
        ),
      );
    },
  );
}

/// 外部冲突三选项：0=保留本地，1=载入磁盘，2=合并；null=取消稍后处理。
Future<int?> _showConflictChoiceDialog({
  required BuildContext context,
  required String title,
  required String message,
}) {
  // R1-D10：颜色在 builder 内取——弹层挂起期间切主题不刷新旧主题色。
  return showGeneralDialog<int>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'dismiss',
    barrierColor: Colors.black.withValues(alpha: 0.28),
    transitionDuration: const Duration(milliseconds: 140),
    pageBuilder: (dialogContext, _, _) {
      final colors = IdeColors.of(dialogContext);
      return Center(
        child: Material(
          color: Colors.transparent,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440),
            child: Container(
              margin: const EdgeInsets.symmetric(horizontal: 24),
              padding: const EdgeInsets.fromLTRB(18, 16, 18, 14),
              decoration: BoxDecoration(
                color: colors.panelElevated,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: colors.borderStrong),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      color: colors.textPrimary,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    message,
                    style: TextStyle(
                      color: colors.textSecondary,
                      fontSize: 13,
                      height: 1.45,
                    ),
                  ),
                  const SizedBox(height: 16),
                  Wrap(
                    alignment: WrapAlignment.end,
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      _CodexSoftButton(
                        label: '保留本地',
                        onTap: () => Navigator.of(dialogContext).pop(0),
                      ),
                      _CodexSoftButton(
                        label: '载入磁盘',
                        onTap: () => Navigator.of(dialogContext).pop(1),
                      ),
                      _CodexSoftButton(
                        label: '合并',
                        onTap: () => Navigator.of(dialogContext).pop(2),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    },
    transitionBuilder: (ctx, anim, _, child) {
      final curved = CurvedAnimation(parent: anim, curve: Curves.easeOutCubic);
      return FadeTransition(
        opacity: curved,
        child: ScaleTransition(
          scale: Tween(begin: 0.97, end: 1.0).animate(curved),
          child: child,
        ),
      );
    },
  );
}

class _CodexContextMenuItem<T> {
  const _CodexContextMenuItem({
    required this.value,
    required this.icon,
    required this.title,
    this.subtitle,
    this.destructive = false,
  });

  final T value;
  final IconData icon;
  final String title;
  final String? subtitle;
  final bool destructive;
}

Future<T?> _showCodexContextMenu<T>({
  required BuildContext context,
  required Offset globalPosition,
  required List<_CodexContextMenuItem<T>> items,
  double width = 220,
}) {
  final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
  if (overlay == null) return Future.value(null);
  // D4：窄 overlay（比菜单还窄，如拖到极窄的面板）下
  // `overlay.size.width - width - 8` 会小于 8，形成 low>high 的 clamp，
  // num.clamp 直接抛 ArgumentError 把菜单入口整个打死。上界兜底
  // math.max(8.0, …) 保证 low<=high，退化为贴左上 8px 边距。
  final double maxLeft = math.max(8.0, overlay.size.width - width - 8);
  final left = globalPosition.dx.clamp(8.0, maxLeft);
  // R1-D7：按实际条目数估算菜单高度（单行约 44，加容器上下 padding），
  // 此前写死 140，5 项文件树菜单约 230px 高，靠下点击时下半截出屏。
  final menuHeight = items.length * 44.0 + 12.0;
  // D4：同上——overlay 比菜单矮时高度差为负，上界用 math.max 保底。
  final double maxTop = math.max(8.0, overlay.size.height - menuHeight);
  final top = globalPosition.dy.clamp(8.0, maxTop);
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'dismiss',
    barrierColor: Colors.transparent,
    transitionDuration: const Duration(milliseconds: 120),
    pageBuilder: (_, _, _) => const SizedBox.shrink(),
    transitionBuilder: (dialogContext, anim, _, _) {
      // R1-D10：颜色在 builder 内取——弹层挂起期间切主题不刷新旧主题色。
      final colors = IdeColors.of(dialogContext);
      final curved = CurvedAnimation(parent: anim, curve: Curves.easeOutCubic);
      return Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => Navigator.of(dialogContext).pop(),
            ),
          ),
          Positioned(
            left: left,
            top: top,
            width: width,
            child: FadeTransition(
              opacity: curved,
              child: ScaleTransition(
                scale: Tween(begin: 0.96, end: 1.0).animate(curved),
                alignment: Alignment.topLeft,
                child: Material(
                  color: Colors.transparent,
                  child: Container(
                    decoration: BoxDecoration(
                      color: colors.panelElevated,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: colors.borderStrong),
                      boxShadow: [
                        BoxShadow(
                          color: colors.shadow,
                          blurRadius: 18,
                          offset: const Offset(0, 6),
                        ),
                      ],
                    ),
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final item in items)
                          _SoftMenuItem(
                            icon: item.icon,
                            title: item.title,
                            subtitle: item.subtitle,
                            destructive: item.destructive,
                            onTap: () =>
                                Navigator.of(dialogContext).pop(item.value),
                          ),
                      ],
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

/// Trae/Codex 风格软块弹出层：默认贴按钮上方；[preferBelow] 时贴下方。
Future<T?> _showSoftMenu<T>({
  required BuildContext context,
  required GlobalKey anchorKey,
  required double width,
  required Widget Function(BuildContext, void Function(T)) builder,
  bool preferBelow = false,
}) {
  final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
  var box = anchorKey.currentContext?.findRenderObject() as RenderBox?;
  // 首次点击可能赶在锚点布局完成前（布局竞态），直接返回会让点击
  // "无反应"：等当前帧结束拿到布局后再算坐标，仍缺失才放弃。
  // 用 then 链而非 await，避免 context 跨异步间隙使用。
  Future<RenderBox?> whenLaidOut() => box != null
      ? Future.value(box)
      : WidgetsBinding.instance.endOfFrame.then(
          (_) => anchorKey.currentContext?.findRenderObject() as RenderBox?,
        );
  return whenLaidOut().then((anchorBox) {
    if (anchorBox == null || overlay == null) return null;

    final offset = anchorBox.localToGlobal(Offset.zero, ancestor: overlay);
    // 锚点渲染盒仍在即保证宿主 widget 存活（currentContext 非空才走到这），
    // 此处跨帧使用 context 打开弹层是安全的。
    // ignore: use_build_context_synchronously
    // D4：与 _showCodexContextMenu 同口径——窄 overlay 下 clamp 上界兜底，
    // 避免 low>high 抛 ArgumentError 让软菜单入口无反应。
    final double maxLeft = math.max(8.0, overlay.size.width - width - 8);
    final left = offset.dx.clamp(8.0, maxLeft);
    // 纵向可用空间：向上弹时是锚点上方，向下弹时是锚点下方（减锚点高与间距）。
    // 菜单内容最高 320，矮窗口/贴边锚点时此前会顶出 overlay 上沿。
    final double availableHeight = math.max(
      80.0,
      preferBelow
          ? overlay.size.height - offset.dy - anchorBox.size.height - 14
          : offset.dy - 14,
    );

    return showGeneralDialog<T>(
      // ignore: use_build_context_synchronously
      context: context,
      barrierDismissible: true,
      barrierLabel: 'dismiss',
      barrierColor: Colors.transparent,
      transitionDuration: const Duration(milliseconds: 120),
      pageBuilder: (_, _, _) {
        return const SizedBox.shrink();
      },
      transitionBuilder: (dialogContext, anim, _, child) {
        // R1-D10：颜色在 builder 内取——弹层挂起期间切主题不刷新旧主题色。
        final colors = IdeColors.of(dialogContext);
        final curved = CurvedAnimation(
          parent: anim,
          curve: Curves.easeOutCubic,
        );
        final panel = FadeTransition(
          opacity: curved,
          child: ScaleTransition(
            scale: Tween(begin: 0.96, end: 1.0).animate(curved),
            alignment: preferBelow ? Alignment.topRight : Alignment.bottomLeft,
            child: Material(
              color: Colors.transparent,
              child: Container(
                decoration: BoxDecoration(
                  color: colors.panelElevated,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: colors.borderStrong),
                  boxShadow: [
                    BoxShadow(
                      color: colors.shadow,
                      blurRadius: 18,
                      offset: const Offset(0, 6),
                    ),
                  ],
                ),
                padding: const EdgeInsets.symmetric(vertical: 6),
                // 限高：可用空间不足时菜单内部滚动，整体不出 overlay 边界。
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: availableHeight),
                  child: SingleChildScrollView(
                    child: builder(dialogContext, (value) {
                      Navigator.of(dialogContext).pop(value);
                    }),
                  ),
                ),
              ),
            ),
          ),
        );
        return Stack(
          children: [
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => Navigator.of(dialogContext).pop(),
              ),
            ),
            if (preferBelow)
              Positioned(
                left: left,
                top: offset.dy + anchorBox.size.height + 6,
                width: width,
                child: panel,
              )
            else
              Positioned(
                left: left,
                bottom: overlay.size.height - offset.dy + 6,
                width: width,
                child: panel,
              ),
          ],
        );
      },
    );
  });
}

/// G2-7：对话列表弹层内容——默认只列未归档会话；顶部“显示已归档”切换后，
/// 归档条目灰显展示（点击即恢复）。内部订阅 ChatStore，恢复/归档后立即刷新。
class _ChatPickerList extends StatefulWidget {
  const _ChatPickerList({
    required this.chats,
    required this.labelOf,
    required this.onSelect,
    required this.onContextMenu,
    this.runner,
  });

  final ChatStore chats;
  final String Function(ChatSession) labelOf;

  /// 选中会话；[messageId] 非空=跳转定位到该消息（全文检索命中项）。
  final void Function(String sessionId, String? messageId) onSelect;
  final void Function(ChatSession session, TapDownDetails details)
  onContextMenu;

  /// B1（Claude Code Agent view 口径）：runner 非空时条目显示每会话
  /// 运行态（运行中/待审批 N/排队 N）——多会话并行时停在其它会话也能
  /// 看见本会话被审批阻塞或仍在跑。null=测试/无 runner 环境退化为原样。
  final AgentRunner? runner;

  @override
  State<_ChatPickerList> createState() => _ChatPickerListState();
}

class _ChatPickerListState extends State<_ChatPickerList> {
  bool _showArchived = false;

  /// F2：会话全文检索——查询词、防抖定时器与命中结果。空查询时展示
  /// 全部会话（原行为）；非空时展示检索命中（标题+正文），点击命中项
  /// 跳转定位到消息。检索在 store 侧有预算保护（命中数/耗时/扫描数上限）。
  final TextEditingController _searchCtl = TextEditingController();
  Timer? _searchDebounce;
  List<ChatSessionSearchHit> _hits = const [];
  bool _searching = false;

  /// B1：chats + 审批门禁合并监听（AnimatedBuilder 每 build 重订阅，按
  /// runner 身份缓存代理）。D2 口径：merge 不含裸 runner——流式 delta 与
  /// 结构态只由 _subscribeRunner 的显式订阅驱动（不整弹层被高频通知）。
  Listenable? _mergedListenable;
  AgentRunner? _mergedRunner;
  AgentRunner? _runnerSub;
  bool _pendingRefresh = false;

  Listenable _animationListenable() {
    final r = widget.runner;
    if (r == null) return widget.chats;
    final cached = _mergedListenable;
    if (cached != null && identical(_mergedRunner, r)) return cached;
    final merged = Listenable.merge([widget.chats, r.approvals]);
    _mergedListenable = merged;
    _mergedRunner = r;
    return merged;
  }

  @override
  void initState() {
    super.initState();
    _subscribeRunner(widget.runner);
  }

  @override
  void didUpdateWidget(covariant _ChatPickerList oldWidget) {
    super.didUpdateWidget(oldWidget);
    _subscribeRunner(widget.runner);
  }

  /// B1：runner 结构态显式订阅——开始/结束运行、入队/取消追问、运行标记
  /// 等均走 runner.notifyListeners，覆盖「运行中/排队 N」徽标刷新。
  void _subscribeRunner(AgentRunner? r) {
    if (identical(r, _runnerSub)) return;
    _runnerSub?.removeListener(_onRunnerStructureChanged);
    _runnerSub = r;
    _runnerSub?.addListener(_onRunnerStructureChanged);
  }

  /// B1：runner 结构态变化。本弹层挂 overlay（非当前构建中 widget 的后代），
  /// 若源通知恰在 build 期派发——祖先 _AiPanel 的 didChangeDependencies 同步
  /// 调 runner.loadSettings()（末尾 notifyListeners）——直接 setState 会触发
  /// 框架 "setState() during build" 断言（chat_session_search_ui_test 复现：
  /// 打开对话列表弹层后 pump 即崩）。统一顺延帧末重建：帧末已退出 build
  /// 阶段，setState 安全，徽标刷新仍只在同帧末发生、用户无感。
  void _onRunnerStructureChanged() {
    if (!mounted || _pendingRefresh) return;
    _pendingRefresh = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pendingRefresh = false;
      if (mounted) setState(() {});
    });
  }

  /// B1：单会话运行态徽标文案；全空闲返回 null（不占副标题行）。
  String? _sessionStatusLabel(String sessionId) {
    final r = widget.runner;
    if (r == null) return null;
    final parts = <String>[
      if (r.isSessionRunning(sessionId)) '运行中',
      if (r.approvals.approvalCountForSession(sessionId) case final n
          when n > 0)
        '待审批 $n',
      if (r.queuedMessagesOf(sessionId).length case final q when q > 0) '排队 $q',
    ];
    return parts.isEmpty ? null : parts.join(' · ');
  }

  @override
  void dispose() {
    _runnerSub?.removeListener(_onRunnerStructureChanged);
    _runnerSub = null;
    _searchDebounce?.cancel();
    _searchCtl.dispose();
    super.dispose();
  }

  void _onSearchChanged(String value) {
    final q = value.trim();
    _searchDebounce?.cancel();
    if (q.isEmpty) {
      setState(() {
        _hits = const [];
        _searching = false;
      });
      return;
    }
    // 即时通道：已加载会话同步过滤（零 IO）——输入即过滤。
    final instant = widget.chats.searchLoadedSessions(q);
    setState(() {
      _hits = instant;
      _searching = true;
    });
    // 全量通道（防抖 150ms）：叠加未加载进内存的盘上会话命中
    // （解压扫描有预算保护；UI 假异步测试下即时通道已可断言）。
    _searchDebounce = Timer(const Duration(milliseconds: 150), () async {
      final full = await widget.chats.searchSessions(q);
      if (!mounted) return;
      final seen = <String>{
        for (final h in instant) '${h.sessionId}|${h.messageId}',
      };
      setState(() {
        _hits = [
          ...instant,
          for (final h in full)
            if (seen.add('${h.sessionId}|${h.messageId}')) h,
        ];
        _searching = false;
      });
    });
  }

  /// A5-3：虚拟化阈值——条目数不超过可见量级（320 高 ≈ 7 项）时仍走
  /// shrinkWrap 全量构建，弹层高度自适应行为与旧版完全一致；超过才切
  /// ListView.builder 懒构建（外层 ConstrainedBox(maxHeight: 320) 提供滚
  /// 动上界），此前 shrinkWrap 全量构建所有会话+归档条目，千级会话打开
  /// 弹层即卡顿。
  static const int _lazyThreshold = 8;

  /// F2：顶部搜索框（会话标题/消息正文检索）。
  Widget _searchField(IdeColors colors) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 4),
      child: Container(
        decoration: BoxDecoration(
          color: colors.inputFill,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: colors.borderStrong),
        ),
        child: Row(
          children: [
            const SizedBox(width: 8),
            Icon(Icons.search_rounded, size: 14, color: colors.textMuted),
            const SizedBox(width: 6),
            Expanded(
              child: TextField(
                controller: _searchCtl,
                onChanged: _onSearchChanged,
                style: TextStyle(color: colors.textPrimary, fontSize: 12.5),
                decoration: InputDecoration(
                  hintText: '搜索会话或消息内容',
                  hintStyle: TextStyle(color: colors.textMuted, fontSize: 12),
                  border: InputBorder.none,
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(vertical: 8),
                ),
              ),
            ),
            if (_searchCtl.text.trim().isNotEmpty)
              GestureDetector(
                onTap: () {
                  _searchCtl.clear();
                  _onSearchChanged('');
                },
                child: Padding(
                  padding: const EdgeInsets.all(6),
                  child: Icon(
                    Icons.close_rounded,
                    size: 13,
                    color: colors.textMuted,
                  ),
                ),
              ),
            const SizedBox(width: 6),
          ],
        ),
      ),
    );
  }

  /// F2：检索命中条目（标题命中显会话名，正文命中附带摘录与定位提示）。
  Widget _hitItem(BuildContext context, ChatSessionSearchHit hit) {
    final title = hit.title.trim().isEmpty ? '新对话' : hit.title.trim();
    return _SoftMenuItem(
      icon: hit.isTitleHit
          ? Icons.chat_bubble_outline_rounded
          : Icons.subdirectory_arrow_right_rounded,
      title: title.runes.length > 16 ? '${clipRunes(title, 16)}...' : title,
      subtitle: hit.snippet == null
          ? '标题命中'
          : (hit.snippet!.runes.length > 30
                ? '${clipRunes(hit.snippet!, 30)}…'
                : hit.snippet!),
      selected: hit.sessionId == widget.chats.active?.id,
      onTap: () => widget.onSelect(hit.sessionId, hit.messageId),
    );
  }

  @override
  Widget build(BuildContext context) {
    final chats = widget.chats;
    final searching = _searchCtl.text.trim().isNotEmpty;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _searchField(IdeColors.of(context)),
        Flexible(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 320),
            child: AnimatedBuilder(
              animation: _animationListenable(),
              builder: (context, _) {
                final colors = IdeColors.of(context);
                // F2：检索态优先展示命中列表（标题+正文），空查询回落原
                // 会话/归档列表（下方原逻辑逐字节不变）。
                if (searching) {
                  if (_hits.isEmpty) {
                    return Padding(
                      padding: const EdgeInsets.all(16),
                      child: Text(
                        _searching ? '检索中…' : '无匹配会话',
                        style: TextStyle(color: colors.textMuted, fontSize: 12),
                      ),
                    );
                  }
                  if (_hits.length <= _lazyThreshold) {
                    return ListView(
                      shrinkWrap: true,
                      padding: EdgeInsets.zero,
                      children: [
                        for (final hit in _hits) _hitItem(context, hit),
                      ],
                    );
                  }
                  return ListView.builder(
                    padding: EdgeInsets.zero,
                    itemCount: _hits.length,
                    itemBuilder: (ctx, i) => _hitItem(ctx, _hits[i]),
                  );
                }
                final archived = chats.archivedSessions;
                final sessions = chats.sessions;
                // A5-3：条目展开为索引驱动——0=归档切换，1..N=归档条目（仅展开
                // 态），随后为会话条目，末位为空态（仅列表全空时）。
                final showArchivedRows = _showArchived && archived.isNotEmpty;
                final emptyState =
                    sessions.isEmpty && (!_showArchived || archived.isEmpty);
                final itemCount =
                    1 +
                    (showArchivedRows ? archived.length : 0) +
                    sessions.length +
                    (emptyState ? 1 : 0);
                Widget itemAt(BuildContext ctx, int index) {
                  if (index == 0) {
                    return _SoftMenuItem(
                      icon: _showArchived
                          ? Icons.visibility_off_rounded
                          : Icons.archive_rounded,
                      title: _showArchived ? '隐藏已归档对话' : '显示已归档对话',
                      subtitle: archived.isEmpty
                          ? '暂无归档对话'
                          : '已归档 ${archived.length} 个',
                      onTap: () =>
                          setState(() => _showArchived = !_showArchived),
                    );
                  }
                  if (showArchivedRows && index <= archived.length) {
                    final s = archived[index - 1];
                    // 归档条目灰显；点击即恢复回会话列表。
                    return Opacity(
                      opacity: 0.55,
                      child: _SoftMenuItem(
                        icon: Icons.archive_rounded,
                        title: widget.labelOf(s),
                        subtitle: '已归档 · 点击恢复',
                        onTap: () async {
                          await chats.setArchived(s.id, false);
                          if (ctx.mounted) {
                            ScaffoldMessenger.of(ctx).showSnackBar(
                              SnackBar(content: Text('已恢复「${s.title}」')),
                            );
                          }
                        },
                      ),
                    );
                  }
                  final sessionIndex =
                      index - 1 - (showArchivedRows ? archived.length : 0);
                  if (sessionIndex < sessions.length) {
                    final s = sessions[sessionIndex];
                    return GestureDetector(
                      onSecondaryTapDown: (details) {
                        // 不关闭对话列表；在其上方再叠一层右键菜单。
                        widget.onContextMenu(s, details);
                      },
                      child: _SoftMenuItem(
                        icon: Icons.chat_bubble_outline_rounded,
                        title: widget.labelOf(s),
                        subtitle: _sessionStatusLabel(s.id),
                        selected: s.id == chats.active?.id,
                        onTap: () => widget.onSelect(s.id, null),
                      ),
                    );
                  }
                  // A5-3：空态条目（仅 itemCount 含 1 时可达）。
                  return Padding(
                    padding: const EdgeInsets.all(12),
                    // D5：空态收敛到统一 EmptyState（原手写空态图标 22/标题 12.5
                    // 偏离 30/13.5 规格）；选择器内嵌条目无动作按钮。
                    child: const EmptyState(
                      icon: Icons.chat_bubble_outline_rounded,
                      title: '暂无对话',
                      detail: '开始第一段对话',
                      padding: EdgeInsets.symmetric(vertical: 24),
                    ),
                  );
                }

                // A5-3：少条目保持 shrinkWrap（高度自适应，视觉与旧版一致）；
                // 多条目切 builder 懒构建（itemAt 共用，无重复构建逻辑）。
                if (itemCount <= _lazyThreshold) {
                  return ListView(
                    shrinkWrap: true,
                    padding: EdgeInsets.zero,
                    children: [
                      for (var i = 0; i < itemCount; i++) itemAt(context, i),
                    ],
                  );
                }
                return ListView.builder(
                  padding: EdgeInsets.zero,
                  itemCount: itemCount,
                  itemBuilder: itemAt,
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}

class _SoftMenuItem extends StatefulWidget {
  const _SoftMenuItem({
    required this.icon,
    required this.title,
    this.subtitle,
    this.selected = false,
    this.destructive = false,
    this.onTap,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final bool selected;
  final bool destructive;
  final VoidCallback? onTap;

  @override
  State<_SoftMenuItem> createState() => _SoftMenuItemState();
}

class _SoftMenuItemState extends State<_SoftMenuItem> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: Container(
          margin: const EdgeInsets.symmetric(horizontal: 6),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: widget.selected
                ? colors.accentSoft
                : (_hover ? colors.panelHover : Colors.transparent),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            children: [
              Icon(
                widget.icon,
                size: 15,
                // E14：语义状态色随亮暗主题切换。
                color: widget.destructive
                    ? colors.statusError
                    : (widget.selected ? colors.accent : colors.textMuted),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      widget.title,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: widget.selected
                            ? FontWeight.w600
                            : FontWeight.w500,
                        color: widget.destructive
                            // E14：语义状态色随亮暗主题切换。
                            ? colors.statusError
                            : colors.textPrimary,
                      ),
                    ),
                    if (widget.subtitle != null)
                      Text(
                        widget.subtitle!,
                        style: TextStyle(
                          fontSize: 10.5,
                          color: colors.textMuted,
                        ),
                      ),
                  ],
                ),
              ),
              if (widget.selected)
                Icon(Icons.check_rounded, size: 14, color: colors.accent),
            ],
          ),
        ),
      ),
    );
  }
}

class _SoftSectionLabel extends StatelessWidget {
  const _SoftSectionLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 12, 4),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
          color: colors.textMuted,
          letterSpacing: 0.3,
        ),
      ),
    );
  }
}

/// 对话设置弹窗：模式/模型/模板收进一个弹窗，输入行只留一个设置按钮，
/// 点击弹出三段式面板分别设置模式、模型、模板，避免一排拥挤。
/// 2026-12-03：模板入口从输入行独立 chip 收回本弹窗（不占横向空间）。
class _ComposerSettingsChip extends StatefulWidget {
  const _ComposerSettingsChip({
    required this.runner,
    required this.provider,
    required this.model,
    required this.enabled,
    required this.sessionId,
    required this.onOpenSettings,
    this.onPickTemplate,
    this.compact = false,
  });

  final AgentRunner runner;
  final AiProviderConfig? provider;
  final AiModelOption? model;
  final bool enabled;

  /// A1-1：模式读取/切换按当前会话（并行会话 mode 互不干扰）。
  final String sessionId;
  final VoidCallback onOpenSettings;

  /// 选中模板后回调（调用方渲染插入当前输入，{{input}} 占位）。
  final ValueChanged<PromptTemplate>? onPickTemplate;

  /// 窄面板（<420）收为纯图标：模式·模型标签宽度让位给语音/发送键，
  /// 防操作行 RenderFlex 溢出；tooltip 透出当前值（模板已移入本弹窗）。
  final bool compact;

  @override
  State<_ComposerSettingsChip> createState() => _ComposerSettingsChipState();
}

class _ComposerSettingsChipState extends State<_ComposerSettingsChip> {
  final _key = GlobalKey();
  // U3.4：hover 态——自绘 chip 此前悬停无反馈。
  bool _hover = false;

  String get _modeLabel =>
      widget.runner.modeOfSession(widget.sessionId) == AgentMode.agent
      ? 'Agent'
      : widget.runner.modeOfSession(widget.sessionId) == AgentMode.plan
      ? 'Plan'
      : 'Chat';

  String get _modelLabel =>
      widget.model?.displayName ?? widget.model?.id ?? '选择模型';

  Future<void> _open() async {
    if (!widget.enabled) return;
    final action = await _showSoftMenu<String>(
      context: context,
      anchorKey: _key,
      width: 200,
      builder: (ctx, pick) {
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _SoftMenuItem(
              icon: Icons.auto_awesome_rounded,
              title: '模式：$_modeLabel',
              subtitle: 'Chat / Plan / Agent',
              onTap: () => pick('mode'),
            ),
            _SoftMenuItem(
              icon: Icons.smart_toy_rounded,
              title: '模型：$_modelLabel',
              subtitle: widget.provider?.name ?? '选择供应商与模型',
              onTap: () => pick('model'),
            ),
            _SoftMenuItem(
              icon: Icons.library_books_rounded,
              title: '模板',
              subtitle: '内置 + 项目 .my_ide/prompts',
              onTap: () => pick('template'),
            ),
          ],
        );
      },
    );
    if (action == null || !mounted) return;
    if (action == 'mode') {
      await _pickMode();
    } else if (action == 'model') {
      await _pickModel();
    } else if (action == 'template') {
      await _pickTemplate();
    }
  }

  /// 模板选择：内置 + 项目 .my_ide/prompts/*.md，选中即回调渲染插入
  /// 当前输入（{{input}} 占位）。从输入行 chip 收回设置弹窗后的第二级
  /// 菜单（锚点仍为设置 chip 本身）。
  Future<void> _pickTemplate() async {
    final onPick = widget.onPickTemplate;
    if (onPick == null) return;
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
    onPick(picked);
  }

  Future<void> _pickMode() async {
    final picked = await _showSoftMenu<AgentMode>(
      context: context,
      anchorKey: _key,
      width: 220,
      builder: (ctx, pick) {
        // A1-1：按当前会话读 mode（并行会话互不干扰）。
        final mode = widget.runner.modeOfSession(widget.sessionId);
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _SoftMenuItem(
              icon: Icons.chat_bubble_outline_rounded,
              title: 'Chat',
              subtitle: '纯对话，不调工具',
              selected: mode == AgentMode.chat,
              onTap: () => pick(AgentMode.chat),
            ),
            _SoftMenuItem(
              icon: Icons.fact_check_rounded,
              title: 'Plan',
              subtitle: '只读调研出方案，不落盘',
              selected: mode == AgentMode.plan,
              onTap: () => pick(AgentMode.plan),
            ),
            _SoftMenuItem(
              icon: Icons.auto_awesome_rounded,
              title: 'Agent',
              subtitle: '可读写文件与命令',
              selected: mode == AgentMode.agent,
              onTap: () => pick(AgentMode.agent),
            ),
          ],
        );
      },
    );
    if (picked == null || !mounted) return;
    // A1-1：按当前会话切换 mode，并行运行中的其他会话不受影响。
    widget.runner.setMode(picked, sessionId: widget.sessionId);
    SettingsStore.instance.setString(
      'agentMode',
      picked == AgentMode.chat
          ? 'chat'
          : picked == AgentMode.plan
          ? 'plan'
          : 'agent',
    );
  }

  Future<void> _pickModel() async {
    final settings = SettingsScope.of(context);
    final picked = await _showSoftMenu<String>(
      context: context,
      anchorKey: _key,
      width: 340,
      builder: (ctx, pick) {
        // R1-D14：菜单根部订阅设置存储（此前内容为一次性 builder），
        // thinking/ctx chip 落盘、选中模型变化后即时重算选中高亮。
        return ListenableBuilder(
          listenable: settings,
          builder: (ctx, _) {
            final store = SettingsScope.of(ctx);
            final providers = store.providersRaw
                .map((e) => AiProviderConfig.fromJson(e))
                .toList();
            if (providers.isEmpty) {
              return _SoftMenuItem(
                icon: Icons.add_rounded,
                title: '添加供应商…',
                onTap: () => pick('__add_provider__'),
              );
            }
            return ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 320),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final p in providers) ...[
                      _SoftSectionLabel(p.name),
                      if (p.models.where((m) => m.enabled).isEmpty)
                        _SoftMenuItem(
                          icon: Icons.add_rounded,
                          title: p.models.isEmpty ? '添加模型…' : '去设置勾选模型…',
                          onTap: () => pick('__add_model__'),
                        )
                      else
                        for (final m in p.models.where((m) => m.enabled))
                          _ModelMenuRow(
                            providerId: p.id,
                            model: m,
                            selected:
                                p.id == store.activeProviderId &&
                                m.id == store.activeModelId,
                            onSelect: () => pick('${p.id}::${m.id}'),
                          ),
                    ],
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: Divider(
                        height: 12,
                        color: IdeColors.of(ctx).border,
                      ),
                    ),
                    _SoftMenuItem(
                      icon: Icons.add_rounded,
                      title: '添加供应商…',
                      onTap: () => pick('__add_provider__'),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
    if (picked == null || !mounted) return;
    if (picked == '__add_provider__' || picked == '__add_model__') {
      widget.onOpenSettings();
      return;
    }
    final parts = picked.split('::');
    if (parts.length != 2) return;
    await settings.setActiveModel(parts[0], parts[1]);
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    // U3.4：hover 提亮一档（panelHover→border 底）+ accent 描边；非 hover
    // 时边框与底同色占位，避免 hover 出现时布局跳动。
    final chip = GestureDetector(
      key: _key,
      onTap: _open,
      child: Container(
        padding: EdgeInsets.symmetric(
          horizontal: widget.compact ? 10 : 8,
          vertical: 4,
        ),
        decoration: BoxDecoration(
          color: _hover ? colors.border : colors.panelHover,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: _hover ? colors.accent : colors.panelHover),
        ),
        child: widget.compact
            // 窄面板：模式短标签 + chevron（Trae composer 口径）。此前纯图标
            // 方案两次在 Release 字体子集下回退成汉字（tune_rounded 0xf0258、
            // tune 0xe683 均实测坏字），文本标签不依赖图标字形子集。
            ? Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _modeLabel,
                    style: TextStyle(
                      color: colors.textSecondary,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Icon(
                    Icons.expand_more,
                    size: 13,
                    color: colors.textMuted,
                  ),
                ],
              )
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.tune, size: 12, color: colors.textSecondary),
                  const SizedBox(width: 4),
                  // F6：窄面板防护——AI 面板最小 280px 时长 label 挤压同行发送键。
                  Flexible(
                    child: Text(
                      '$_modeLabel · $_modelLabel',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: colors.textSecondary,
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Icon(
                    Icons.expand_more_rounded,
                    size: 14,
                    color: colors.textMuted,
                  ),
                ],
              ),
      ),
    );
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: widget.compact
          ? Tooltip(
              message: '模式：$_modeLabel · 模型：$_modelLabel',
              waitDuration: const Duration(milliseconds: 500),
              child: chip,
            )
          : chip,
    );
  }
}

/// D4：composer 旁 auto-approve 总开关（Roo Code 口径）。
///
/// 红色=自动审批开启（写文件/执行命令等 auto 档直接放行，有风险）；
/// 灰色=总开关关闭，所有写操作回到人工确认（ApprovalGate.shouldProceed
/// 把 auto 降为 ask）。快捷键 Cmd/Ctrl+Alt+A 在输入区 CallbackShortcuts
/// 注册。状态持久化于 SettingsStore.autoApproveEnabled，本组件经
/// SettingsScope + ListenableBuilder 自监听重建。
class _AutoApproveToggle extends StatelessWidget {
  const _AutoApproveToggle();

  @override
  Widget build(BuildContext context) {
    final store = SettingsScope.of(context);
    final colors = IdeColors.of(context);
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final on = store.autoApproveEnabled;
        final Color fg = on ? colors.statusError : colors.textMuted;
        final Color bg = on
            ? colors.statusError.withValues(alpha: 0.10)
            : colors.panelHover;
        final String tip = on
            ? '自动审批已开启：写文件、执行命令等将自动放行，存在风险。'
                  '点击或按 Cmd/Ctrl+Alt+A 关闭，关闭后所有写操作需人工确认。'
            : '自动审批已关闭：所有写操作需人工确认。'
                  '点击或按 Cmd/Ctrl+Alt+A 开启自动审批。';
        return Tooltip(
          message: tip,
          waitDuration: const Duration(milliseconds: 500),
          child: Material(
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(10),
            child: InkWell(
              borderRadius: BorderRadius.circular(10),
              onTap: () => store.setAutoApproveEnabled(!on),
              child: Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: bg,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: on
                        ? colors.statusError.withValues(alpha: 0.35)
                        : Colors.transparent,
                  ),
                ),
                child: Icon(
                  on ? Icons.bolt_rounded : Icons.shield_outlined,
                  size: 17,
                  color: fg,
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// D4：auto-approve 开启时 composer 输入框下方的红色风险提示条。
/// 关闭总开关后返回零高（不占输入区空间）；与录音提示条同视觉口径。
class _AutoApproveWarning extends StatelessWidget {
  const _AutoApproveWarning();

  @override
  Widget build(BuildContext context) {
    final store = SettingsScope.of(context);
    final colors = IdeColors.of(context);
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        if (!store.autoApproveEnabled) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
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
                  Icons.warning_amber_rounded,
                  size: 13,
                  color: colors.statusError,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '自动审批已开启：写文件、执行命令等将自动放行，请注意风险',
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: colors.statusError,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
