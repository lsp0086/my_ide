part of 'code_editor.dart';

/// 编辑器私有子组件：小地图（窗口签名缓存）、查找条、诊断 gutter painter。

/// R-MINIMAP-THROTTLE：小地图从"每次击键全量重拼 240 行文本"改为
/// 按 (start, end, revision) 三元组缓存——同一窗口内光标在同一行移动
/// 或文本微调不重拼字符串，只有窗口滑动/行集变化才重建。
/// 实现为 StatefulWidget：build 外持有上帧签名，key 相同时跳过重拼。
class _EditorMinimap extends StatefulWidget {
  const _EditorMinimap({required this.controller, required this.textColor});

  final CodeLineEditingController controller;
  final Color textColor;

  @override
  State<_EditorMinimap> createState() => _EditorMinimapState();
}

class _EditorMinimapState extends State<_EditorMinimap> {
  String? _cachedText;
  int _cachedStart = -1;
  int _cachedEnd = -1;
  // 行集版本：controller 无现成 revision，用"扩展窗首行+末行+光标行"
  // 长度指纹做弱校验（E7：此前先按 (start,end,total) 短路，行内编辑
  // 不改行数/首末行时指纹校验成死代码，小地图永不刷新）。
  String _cachedFingerprint = '';

  String _buildText(int start, int end) {
    final lines = widget.controller.codeLines;
    final total = lines.length;
    // A20：索引访问统一 clamp(0, total-1)——此前 s/e 允许 == total，
    // lines[s]/lines[e-1] 潜在越界（第三处 fp 访问已同口径，前两处漏改）。
    final s = (start - 80).clamp(0, total == 0 ? 0 : total - 1);
    final e = (end + 160).clamp(0, total);
    // E7：指纹统一判定——首行/末行/光标行长度任一变化即重建文本，
    // 行内编辑（通常发生在光标行）不再被 (s,e,total) 短路吞掉。
    final fp = total == 0
        ? ''
        : '${lines[s].text.length}|${lines[e - 1].text.length}'
              '|${lines[start.clamp(0, total - 1)].text.length}';
    if (s == _cachedStart && e == _cachedEnd && fp == _cachedFingerprint) {
      return _cachedText ?? _join(s, e);
    }
    final text = _join(s, e);
    _cachedText = text;
    _cachedStart = s;
    _cachedEnd = e;
    _cachedFingerprint = fp;
    return text;
  }

  String _join(int start, int end) {
    final lines = widget.controller.codeLines;
    final buf = StringBuffer();
    for (var i = start; i < end; i++) {
      if (i > start) buf.write('\n');
      buf.write(lines[i].text);
    }
    return buf.toString();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final cursor = widget.controller.selection.extentIndex;
        return Container(
          // U2.2：小地图底色接 IdeColors——原 M3 surfaceContainerHighest
          // 暗色下带紫灰调；panelHover 同为相对编辑器底(panelElevated)
          // 的"抬升"灰阶，与原 35% 叠加后的视觉最接近。
          color: IdeColors.of(context).panelHover,
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
          child: SingleChildScrollView(
            child: Text(
              _buildText(cursor, cursor),
              style: TextStyle(
                color: widget.textColor,
                fontSize: 5,
                height: 1.1,
              ),
            ),
          ),
        );
      },
    );
  }
}

class _CodeFindBar extends StatelessWidget implements PreferredSizeWidget {
  const _CodeFindBar({required this.controller});

  final CodeFindController controller;

  @override
  Size get preferredSize => const Size.fromHeight(42);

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
    final colors = IdeColors.of(context);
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
          child: Row(
            children: [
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
              if (controller.value?.replaceMode == true) ...[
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
              _matchCount(colors),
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
              if (controller.value?.replaceMode == true)
                _barButton(
                  colors,
                  tooltip: '全部替换',
                  icon: Icons.find_replace,
                  onPressed: controller.replaceAllMatches,
                ),
              _barButton(
                colors,
                tooltip: '关闭',
                icon: Icons.close_rounded,
                onPressed: controller.close,
              ),
            ],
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
