part of 'ide_shell.dart';

/// 弹出对话悬浮窗

class _FloatChatDialog extends StatefulWidget {
  const _FloatChatDialog({
    required this.provider,
    required this.model,
    this.onHeaderDrag,
  });

  final AiProviderConfig? provider;
  final AiModelOption? model;

  /// 标题栏拖动增量（拖动悬浮窗位置用）；仅标题栏触发，
  /// 子树内部的点击/输入/滚动不受拖拽手势影响。
  final ValueChanged<Offset>? onHeaderDrag;

  @override
  State<_FloatChatDialog> createState() => _FloatChatDialogState();
}

class _FloatChatDialogState extends State<_FloatChatDialog> {
  // F16：流式重绘节流戳。
  DateTime? _lastStreamPaint;

  final FloatChatState _chat = FloatChatState();
  final _controller = TextEditingController();
  final _scroll = ScrollController();
  final _focus = FocusNode();
  AgentClient? _client;
  int _gen = 0;
  String? _error;

  @override
  void dispose() {
    _gen++;
    _controller.dispose();
    _scroll.dispose();
    _focus.dispose();
    try {
      _client?.dispose();
    } catch (_) {}
    super.dispose();
  }

  void _scrollToBottom() {
    if (!_scroll.hasClients) return;
    try {
      // F12：用户已上翻时不拽回底部——与主聊天 600px 阈值同口径
      // （此前无条件 jumpTo，读历史时被反复拉回底部）。
      final pos = _scroll.position;
      if (pos.maxScrollExtent - pos.pixels > 600) return;
      _scroll.jumpTo(pos.maxScrollExtent);
    } catch (_) {}
  }

  /// 流式增量到达时跟随贴底：与主聊天流式尾块同口径（80px 更紧，
  /// 每 delta 都增长，松阈值会把刚上翻一点的用户又拽回去）。
  void _followStream() {
    if (!_scroll.hasClients) return;
    final pos = _scroll.position;
    if (pos.maxScrollExtent > 0 &&
        !shouldFollowStreamForTest(pos.maxScrollExtent, pos.pixels)) {
      return;
    }
    _scrollToBottom();
  }

  Future<void> _send() async {
    final text = _controller.text;
    final reject = FloatChatState.rejectReasonForTest(
      text: text,
      busy: _chat.busy,
    );
    if (reject != null) {
      setState(() => _error = reject);
      return;
    }
    final provider = widget.provider;
    final model = widget.model;
    if (provider == null || model == null) {
      setState(() => _error = '请先在设置里勾选要启用的模型，再用悬浮对话');
      return;
    }
    final client = AgentClient();
    try {
      _client?.dispose();
    } catch (_) {}
    _client = client;
    final gen = ++_gen;
    setState(() {
      _error = null;
      _chat.setBusy(true);
      _chat.addUser(text);
    });
    _controller.clear();
    // D6（2026-12-22 轮）：帧末回调补 mounted——弹窗发送同帧被关闭时，
    // 回调对已 dispose 的 _scroll 摸 hasClients/position（与 finally 路径
    // C5 同型竞态，此入口漏改）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _scrollToBottom();
    });
    final buf = StringBuffer();
    try {
      final history = _chat.messages;
      final messages = <Map<String, dynamic>>[
        for (final m in history) {'role': m.role, 'content': m.text},
      ];
      await for (final event in client.streamChat(
        provider: provider,
        model: model,
        messages: messages,
      )) {
        if (gen != _gen || !mounted) return;
        if (event.content != null && event.content!.isNotEmpty) {
          buf.write(event.content);
          // F16：流式 delta 节流（100ms，与 browser_page_view 同口径）——
          // 每个 delta 整窗 setState 会让 MarkdownBody 全量重解析卡顿。
          final now = DateTime.now();
          if (_lastStreamPaint == null ||
              now.difference(_lastStreamPaint!) >=
                  const Duration(milliseconds: 100)) {
            _lastStreamPaint = now;
            setState(() {});
            // 帧末跟随：增量撑高后仍停在底部，新内容不被顶出视口。
            WidgetsBinding.instance.addPostFrameCallback(
              (_) => _followStream(),
            );
          }
        }
        if (event.done) break;
      }
      if (gen != _gen || !mounted) return;
      setState(() {
        _chat.setBusy(false);
        _chat.addAssistant(buf.toString());
      });
    } catch (e) {
      if (gen != _gen || !mounted) return;
      setState(() {
        _chat.setBusy(false);
        _error = '悬浮对话请求失败：$e';
      });
    } finally {
      try {
        client.dispose();
      } catch (_) {}
      if (identical(_client, client)) _client = null;
      // C5（2026-12-22）：卸载后帧末回调不再触碰已 dispose 的
      // ScrollController（dispose 中 _scroll.dispose，_gen++ 只护
      // setState 路径；长流结束后此处竞态窗口真实存在）。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _scrollToBottom();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final modelLabel = widget.model == null ? '未选模型' : widget.model!.id;
    return Material(
      color: Colors.transparent,
      child: Container(
        // U1：尺寸由拖拽壳按视口约束传入（SizedBox），此处不写死宽高。
        decoration: BoxDecoration(
          color: colors.panelElevated,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: colors.borderStrong),
          boxShadow: [
            BoxShadow(
              color: colors.shadow,
              blurRadius: 24,
              offset: const Offset(0, 8),
            ),
          ],
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            MouseRegion(
              cursor: SystemMouseCursors.move,
              child: GestureDetector(
                onPanUpdate: (d) => widget.onHeaderDrag?.call(d.delta),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  height: 44,
                  decoration: BoxDecoration(
                    border: Border(bottom: BorderSide(color: colors.border)),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.picture_in_picture_alt_rounded,
                        size: 15,
                        color: colors.accent,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '悬浮对话 · 仅对话不调工具',
                              style: TextStyle(
                                color: colors.textPrimary,
                                fontSize: 12.5,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            Text(
                              modelLabel,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: colors.textMuted,
                                fontSize: 10.5,
                              ),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        tooltip: '清除重来',
                        visualDensity: VisualDensity.compact,
                        onPressed: _chat.busy
                            ? null
                            : () {
                                _gen++;
                                setState(() {
                                  _chat.clear();
                                  _error = null;
                                });
                              },
                        icon: Icon(
                          Icons.refresh_rounded,
                          size: 16,
                          semanticLabel: '清除重来',
                          color: colors.textMuted,
                        ),
                      ),
                      IconButton(
                        tooltip: '关闭',
                        visualDensity: VisualDensity.compact,
                        onPressed: () => Navigator.of(context).pop(),
                        icon: Icon(
                          Icons.close_rounded,
                          size: 16,
                          semanticLabel: '关闭',
                          color: colors.textMuted,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            Expanded(
              child: _chat.messages.isEmpty
                  ? const EmptyState(
                      icon: Icons.question_answer_rounded,
                      title: '在这里查资料、问思路',
                      detail:
                          'Agent 编辑文件时临时问几句；只对话不改文件，关闭不影响主对话。\n试试问：「这段报错是什么原因？」',
                    )
                  : ListView.separated(
                      controller: _scroll,
                      padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
                      itemCount: _chat.messages.length + (_chat.busy ? 1 : 0),
                      separatorBuilder: (_, _) => const SizedBox(height: 10),
                      itemBuilder: (context, index) {
                        if (index >= _chat.messages.length) {
                          return Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const SizedBox(
                                width: 12,
                                height: 12,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              ),
                              const SizedBox(width: 6),
                              // 等待远程模型返回：与主流式块同口径走 Trae
                              // 光效扫过（ShimmerStatusText 取证见类注释）。
                              ShimmerStatusText(
                                '思考中…',
                                style: TextStyle(
                                  color: colors.textMuted,
                                  fontSize: 12,
                                ),
                              ),
                            ],
                          );
                        }
                        final m = _chat.messages[index];
                        if (m.isUser) {
                          return Align(
                            alignment: Alignment.centerRight,
                            // E3（2026-12-22 轮）：宽度比替代固定 px——此前
                            // 用户 300/助手 330 倒挂（用户更窄）且固定值与
                            // 拖拽可变宽度不匹配。两侧同口径 0.86，随悬浮窗
                            // 宽度自适应（不触碰主聊天 70%/560 已拍板几何）。
                            child: FractionallySizedBox(
                              widthFactor: 0.86,
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 8,
                                ),
                                decoration: BoxDecoration(
                                  color: colors.accentSoft,
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Text(
                                  m.text,
                                  style: TextStyle(
                                    color: colors.textPrimary,
                                    fontSize: 12.5,
                                    height: 1.45,
                                  ),
                                ),
                              ),
                            ),
                          );
                        }
                        return Align(
                          alignment: Alignment.centerLeft,
                          // E3：助手侧同口径 0.86 宽度比。
                          child: FractionallySizedBox(
                            widthFactor: 0.86,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 8,
                              ),
                              decoration: BoxDecoration(
                                color: colors.panelHover,
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: MarkdownBody(
                                data: linkifyChatFileRefs(
                                  m.text,
                                  rootPath: chatFileLinkRootPath(context),
                                ),
                                softLineBreak: true,
                                styleSheet: _chatMarkdownStyle(context, colors),
                                builders: appMarkdownBuilders(context, colors),
                                inlineSyntaxes: appInlineSyntaxes(),
                                // 同主聊天：悬浮窗内文件引用也可点跳转。
                                onTapLink: (_, href, _) =>
                                    openChatFileLink(context, href),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
                // E1（2026-12-22 轮）：错误条有界+可关闭——此前 _error!
                // 直出无 maxLines/关闭入口，异常串（含 $e 堆栈）可十几行
                // 把消息区/输入框顶飞且无法手动关。3 行截断+关闭钮。
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Text(
                        _error!,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        // E14：语义状态色随亮暗主题切换。
                        style: TextStyle(
                          color: colors.statusError,
                          fontSize: 11.5,
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    Semantics(
                      label: '关闭错误提示',
                      button: true,
                      child: InkWell(
                        onTap: () => setState(() => _error = null),
                        borderRadius: BorderRadius.circular(4),
                        child: Padding(
                          padding: const EdgeInsets.all(2),
                          child: Icon(
                            Icons.close_rounded,
                            size: 13,
                            color: colors.statusError,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _controller,
                      focusNode: _focus,
                      // F11：开窗即聚焦——_focus 建了却从未 requestFocus，
                      // 悬浮窗打开后必须再点一下才能打字（主命令面板同款
                      // autofocus 口径）。
                      autofocus: true,
                      minLines: 1,
                      maxLines: 3,
                      enabled: !_chat.busy,
                      style: TextStyle(color: colors.textPrimary, fontSize: 13),
                      decoration: InputDecoration(
                        isDense: true,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                        hintText: '问点什么…（Enter 发送）',
                        hintStyle: TextStyle(
                          color: colors.textMuted,
                          fontSize: 12.5,
                        ),
                      ),
                      onSubmitted: (_) => _send(),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Material(
                    color: _chat.busy ? colors.panelHover : colors.accent,
                    borderRadius: BorderRadius.circular(10),
                    child: Semantics(
                      label: '发送',
                      button: true,
                      child: InkWell(
                        onTap: _chat.busy ? null : _send,
                        borderRadius: BorderRadius.circular(10),
                        child: SizedBox(
                          width: 34,
                          height: 34,
                          child: _chat.busy
                              ? const SizedBox(
                                  width: 14,
                                  height: 14,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : Icon(
                                  Icons.arrow_upward_rounded,
                                  size: 18,
                                  color: colors.sendIcon,
                                ),
                        ),
                      ),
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
}

/// U1：悬浮对话默认尺寸与视口边距。
const double _floatChatDefaultW = 400;
const double _floatChatDefaultH = 540;
const double _floatChatViewportMargin = 16;
const double _floatChatMinSide = 160;

/// U1（测试可见）：悬浮对话按视口约束收敛的尺寸——正常窗口保持
/// 400x540；矮/窄视口最多占视口减 16 边距，下限 160 保证仍可用，
/// 不再固定尺寸溢出。
@visibleForTesting
Size floatChatSizeFor(Size viewport) {
  final w = viewport.width.isFinite
      ? math.min(
          _floatChatDefaultW,
          math.max(
            viewport.width - _floatChatViewportMargin,
            _floatChatMinSide,
          ),
        )
      : _floatChatDefaultW;
  final h = viewport.height.isFinite
      ? math.min(
          _floatChatDefaultH,
          math.max(
            viewport.height - _floatChatViewportMargin,
            _floatChatMinSide,
          ),
        )
      : _floatChatDefaultH;
  return Size(w, h);
}

/// 悬浮对话拖拽壳（A1）：仅标题栏触发拖动，偏移钳制在窗口内
/// （四边留 8px），遮罩点击关闭与子树内部点击/输入/滚动互不干扰。
class _FloatChatDragShell extends StatefulWidget {
  const _FloatChatDragShell({required this.builder, required this.onDismiss});

  /// builder 拿到「标题栏拖动回调」，调用方把它接到
  /// _FloatChatDialog.onHeaderDrag，使标题栏拖动转成本壳的位移。
  final Widget Function(ValueChanged<Offset> onHeaderDrag) builder;
  final VoidCallback onDismiss;

  @override
  State<_FloatChatDragShell> createState() => _FloatChatDragShellState();
}

class _FloatChatDragShellState extends State<_FloatChatDragShell> {
  static const double _initialTop = 56;
  static const double _initialRight = 16;
  static const double _margin = 8;

  Offset _offset = Offset.zero;

  void _onHeaderDrag(Offset delta) {
    setState(() => _offset += delta);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final bounds = constraints.biggest;
        // U1：按视口约束收敛尺寸，矮/窄窗口下不再固定 400x540 溢出。
        final size = floatChatSizeFor(bounds);
        final w = size.width;
        final h = size.height;
        return Stack(
          children: [
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: widget.onDismiss,
              ),
            ),
            Positioned(
              top: math.min(
                _initialTop,
                math.max(bounds.height - h - _margin, 0.0),
              ),
              right: math.min(
                _initialRight,
                math.max(bounds.width - w - _margin, 0.0),
              ),
              child: Transform.translate(
                offset: _clampedOffset(bounds, w, h),
                child: SizedBox(
                  width: w,
                  height: h,
                  child: widget.builder(_onHeaderDrag),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  /// 把累计偏移钳制在「窗口内可见」范围；窄窗口退化为贴边，不抛错。
  /// U1：[w]/[h] 为按视口收敛后的实际尺寸（非固定 400x540）。
  Offset _clampedOffset(Size viewport, double w, double h) {
    final top = math.min(
      _initialTop,
      math.max(viewport.height - h - _margin, 0.0),
    );
    final right = math.min(
      _initialRight,
      math.max(viewport.width - w - _margin, 0.0),
    );
    final left0 = viewport.width - right - w;
    final dxLow = _margin - left0;
    final dxHigh = viewport.width - _margin - w - left0;
    final dyLow = _margin - top;
    final dyHigh = math.max(viewport.height - _margin - h - top, dyLow);
    double inRange(double v, double low, double high) =>
        low > high ? high : v.clamp(low, high);
    return Offset(
      inRange(_offset.dx, dxLow, dxHigh),
      inRange(_offset.dy, dyLow, dyHigh),
    );
  }
}
