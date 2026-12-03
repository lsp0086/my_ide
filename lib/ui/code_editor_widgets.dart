part of 'code_editor.dart';

/// 编辑器私有子组件：查找条、诊断 gutter painter。
/// （小地图 2026-12-03 按任务清单「不做项」整体移除。）

class _CodeFindBar extends StatelessWidget implements PreferredSizeWidget {
  const _CodeFindBar({required this.controller, this.onClose});

  final CodeFindController controller;

  /// 关闭并把焦点还给编辑器（X / Esc 共用；缺省仅关闭不还焦点）。
  final VoidCallback? onClose;

  bool get _open => controller.value != null;

  @override
  // 2026-12-03：关闭态（value==null）整条隐藏——re_editor 的 findBuilder
  // 返回值常驻渲染，此前查找条永远挂在编辑器顶部（"默认启用"），
  // X 点了也没变化（"关不掉"）。
  Size get preferredSize => _open ? const Size.fromHeight(42) : Size.zero;

  void _close() => onClose != null ? onClose!() : controller.close();

  // U2.1：查找/替换输入框接全应用统一装饰——inputFill 底、8px 圆角、
  // enabled 描边 border / focused 描边 accent、hint textMuted 12px；
  // 查找条为紧凑条，contentPadding 比常规面板（h12 v10）收窄为 h10 v6。
  InputDecoration _fieldDeco(IdeColors colors, String hint) {
    return InputDecoration(
      hintText: hint,
      isDense: true,
      filled: true,
      fillColor: colors.inputFill,
      contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      hintStyle: TextStyle(color: colors.textMuted, fontSize: 12),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: BorderSide(color: colors.border),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: BorderSide(color: colors.border),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: BorderSide(color: colors.accent, width: 1.2),
      ),
    );
  }

  // U2.1：条内图标按钮——常规 iconIdle、禁用 textMuted（不再掉回 M3
  // 纯白），hover/highlight 用 panelHover 提亮，显式 click 光标；
  // 收紧尺寸让整条维持 preferredSize 的 42 高。
  IconButton _barButton(
    IdeColors colors, {
    required String tooltip,
    required IconData icon,
    VoidCallback? onPressed,
  }) {
    return IconButton(
      tooltip: tooltip,
      icon: Icon(icon, size: 18),
      onPressed: onPressed,
      color: colors.iconIdle,
      disabledColor: colors.textMuted,
      hoverColor: colors.panelHover,
      highlightColor: colors.panelHover,
      focusColor: colors.accentSoft,
      mouseCursor: SystemMouseCursors.click,
      visualDensity: VisualDensity.compact,
      padding: const EdgeInsets.all(4),
      constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
    );
  }

  // U3.5：Aa/.* 文字开关（VS Code find widget 同款）——区分大小写/正则，
  // 激活态 accent 描边+Soft 底。click 区 26x26，与图标按钮紧凑档对齐。
  Widget _barToggle(
    IdeColors colors, {
    required String label,
    required bool active,
    required String tooltip,
    required VoidCallback onPressed,
  }) {
    return Tooltip(
      message: tooltip,
      waitDuration: const Duration(milliseconds: 500),
      child: InkWell(
        onTap: onPressed,
        borderRadius: BorderRadius.circular(6),
        child: Container(
          constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 4),
          decoration: BoxDecoration(
            color: active ? colors.accentSoft : Colors.transparent,
            borderRadius: BorderRadius.circular(6),
            border: active
                ? Border.all(color: colors.accent.withValues(alpha: 0.4))
                : null,
          ),
          child: Text(
            label,
            style: TextStyle(
              color: active ? colors.accent : colors.iconIdle,
              fontSize: 11,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ),
    );
  }

  // U2.1：命中计数（"当前/总数"，textSecondary 11px）；无结果提示
  // statusWarn。随查找 controller 的 result 实时刷新。
  Widget _matchCount(IdeColors colors) {
    return ValueListenableBuilder<CodeFindValue?>(
      valueListenable: controller,
      builder: (context, value, _) {
        final result = value?.result;
        if (result == null || result.option.pattern.isEmpty) {
          return const SizedBox.shrink();
        }
        final count = result.matches.length;
        final String text;
        if (count == 0) {
          text = '无结果';
        } else if (result.index >= 0) {
          text = '${result.index + 1}/$count';
        } else {
          text = '$count';
        }
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: Text(
            text,
            style: TextStyle(
              color: count == 0 ? colors.statusWarn : colors.textSecondary,
              fontSize: 11,
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    // 2026-12-03：关闭态整条隐藏（re_editor 的 findBuilder 返回值常驻
    // 渲染，不隐藏就"关不掉/默认启用"）。preferredSize 同步归零， overlay
    // 不占编辑器顶部空间。
    if (!_open) return const SizedBox.shrink();
    final colors = IdeColors.of(context);
    final value = controller.value;
    final replaceMode = value?.replaceMode == true;
    final option = value?.option;
    return Container(
      // U2.1：查找条底色显式接 IdeColors（原 colorScheme.surface 间接映射），
      // 底部 divider 分隔线把浮层与编辑器内容区分开。
      decoration: BoxDecoration(
        color: colors.panel,
        border: Border(bottom: BorderSide(color: colors.divider)),
      ),
      child: Material(
        color: Colors.transparent,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          // Esc 关条：焦点在查找/替换输入框内时，re_editor 的 Esc 快捷键
          // 够不着（焦点已离开编辑器节点，CodeShortcutEscIntent 不触发），
          // 由查找条自行消费（与 VS Code 一致）。
          child: Focus(
              // 非占焦点祖先：只接收输入框冒泡上来的按键（自身不进 Tab
              // 序列、不抢焦点）。
              canRequestFocus: false,
              skipTraversal: true,
              onKeyEvent: (node, event) {
                if (event is KeyDownEvent &&
                    event.logicalKey == LogicalKeyboardKey.escape) {
                  _close();
                  return KeyEventResult.handled;
                }
                return KeyEventResult.ignored;
              },
            child: Row(
              children: [
                // 替换行展开/收起（VS Code find widget 同款前置 chevron）——
                // 修复"切到替换两个输入框后切不回来"：re_editor 的
                // findMode() 的 copyWith 不透传 replaceMode，只能显式
                // toggleMode；工具栏再点"查找"也不会收起替换行。
                _barButton(
                  colors,
                  tooltip: replaceMode ? '收起替换' : '展开替换',
                  icon: replaceMode
                      ? Icons.keyboard_arrow_down_rounded
                      : Icons.keyboard_arrow_right_rounded,
                  onPressed: controller.toggleMode,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: TextField(
                    controller: controller.findInputController,
                    focusNode: controller.findInputFocusNode,
                    autofocus: true,
                    style: TextStyle(color: colors.textPrimary, fontSize: 12.5),
                    decoration: _fieldDeco(colors, '查找'),
                    onSubmitted: (_) => controller.nextMatch(),
                  ),
                ),
                if (replaceMode) ...[
                  const SizedBox(width: 6),
                  SizedBox(
                    width: 130,
                    child: TextField(
                      controller: controller.replaceInputController,
                      focusNode: controller.replaceInputFocusNode,
                      style: TextStyle(
                        color: colors.textPrimary,
                        fontSize: 12.5,
                      ),
                      decoration: _fieldDeco(colors, '替换为'),
                    ),
                  ),
                ],
                // 尾部控件簇：窄编辑器（分屏/窄窗口）下超宽时条内横向滚动，
                // 绝不 RenderFlex 溢出（E1 窄面板同款口径）。
                Flexible(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        _matchCount(colors),
                        _barToggle(
                          colors,
                          label: 'Aa',
                          active: option?.caseSensitive ?? false,
                          tooltip: '区分大小写',
                          onPressed: controller.toggleCaseSensitive,
                        ),
                        _barToggle(
                          colors,
                          label: '.*',
                          active: option?.regex ?? false,
                          tooltip: '正则表达式',
                          onPressed: controller.toggleRegex,
                        ),
                        _barButton(
                          colors,
                          tooltip: '上一个',
                          icon: Icons.keyboard_arrow_up_rounded,
                          onPressed: controller.previousMatch,
                        ),
                        _barButton(
                          colors,
                          tooltip: '下一个',
                          icon: Icons.keyboard_arrow_down_rounded,
                          onPressed: controller.nextMatch,
                        ),
                        if (replaceMode) ...[
                          _barButton(
                            colors,
                            tooltip: '替换当前匹配',
                            icon: Icons.find_replace,
                            onPressed: controller.replaceMatch,
                          ),
                          _barButton(
                            colors,
                            tooltip: '全部替换',
                            icon: Icons.done_all_rounded,
                            onPressed: controller.replaceAllMatches,
                          ),
                        ],
                        _barButton(
                          colors,
                          tooltip: '关闭',
                          icon: Icons.close_rounded,
                          onPressed: _close,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DiagnosticGutterPainter extends CustomPainter {
  // repaints 只触发重绘不触发重建：re_editor 的 indicator notifier 在
  // 布局期通知，AnimatedBuilder 的 setState 会报 "Build scheduled during
  // frame"。经 CustomPainter 的 repaint 监听只走 paint 阶段。
  _DiagnosticGutterPainter({
    required Listenable? repaints,
    required this.notifier,
    required this.severitiesOf,
    // E14：语义状态色由构建处随主题传入（换主题必整树重建，painter
    // 拿到的是新一套取值），不再用不随亮暗的裸字面量。
    required this.colors,
  }) : super(repaint: repaints);

  final ValueNotifier<CodeIndicatorValue?> notifier;
  final Map<int, DiagnosticSeverity> Function() severitiesOf;
  final IdeColors colors;

  @override
  void paint(Canvas canvas, Size size) {
    final value = notifier.value;
    final severities = severitiesOf();
    if (value == null || severities.isEmpty) return;
    final paint = Paint()..style = PaintingStyle.fill;
    for (final para in value.paragraphs) {
      final severity = severities[para.index];
      if (severity == null) continue;
      paint.color = _colorOf(severity);
      final cy = para.top + para.height / 2;
      canvas.drawCircle(Offset(size.width / 2, cy), 3, paint);
    }
  }

  Color _colorOf(DiagnosticSeverity severity) {
    switch (severity) {
      case DiagnosticSeverity.error:
        return colors.statusError;
      case DiagnosticSeverity.warning:
        return colors.statusWarn;
      case DiagnosticSeverity.info:
        return colors.statusInfo;
      case DiagnosticSeverity.hint:
        return colors.textMuted;
    }
  }

  @override
  bool shouldRepaint(covariant _DiagnosticGutterPainter oldDelegate) {
    // 内容变化经 repaint listenable 驱动；此处仅在 painter 语义变化时重建。
    return oldDelegate.notifier != notifier;
  }
}
