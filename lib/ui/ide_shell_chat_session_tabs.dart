part of 'ide_shell.dart';

/// 会话标签（AI 面板顶部「会话标签条」）——重设计版。
///
/// 原形态是「描边药丸」：每个会话一个圆角矩形，未选中也有 borderStrong
/// 整圈描边，选中再加 accent 整圈描边 + accentSoft 底色。在窄面板里
/// 一排药丸像一排输入框，描边噪声重、与消息气泡抢视觉层级。
///
/// 现改为 IDE 标签页形态（VS Code / Trae 标签条口径）：
/// - 选中：文字提为主色 + 半粗，底部 2px accent 指示线（贴标签条基线）；
/// - 未选中：次级文字，悬停才出浅底（panelHover），平时完全透明；
/// - 不再有任何整圈描边。
class _SessionTabChip extends StatelessWidget {
  const _SessionTabChip({
    required this.label,
    required this.selected,
    required this.hover,
  });

  /// 标签条高度——标签铺满整高，指示线与标签条底部基线对齐。
  static const double stripHeight = 40;

  final String label;
  final bool selected;
  final bool hover;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return SizedBox(
      height: stripHeight,
      child: Stack(
        alignment: Alignment.center,
        children: [
          // 悬停底：只包文字高度（上下留白 7），不铺满整条标签条。
          Container(
            margin: const EdgeInsets.symmetric(vertical: 7),
            padding: const EdgeInsets.symmetric(horizontal: 8),
            decoration: BoxDecoration(
              color: (!selected && hover) ? colors.panelHover : Colors.transparent,
              borderRadius: BorderRadius.circular(6),
            ),
            child: Text(
              label,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: selected ? colors.textPrimary : colors.textSecondary,
                fontSize: 12,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ),
          // 选中指示线：贴标签条底部基线，两端内缩 8 后恰好覆盖文字宽度。
          if (selected)
            Positioned(
              left: 8,
              right: 8,
              bottom: 0,
              child: Container(height: 2, color: colors.accent),
            ),
        ],
      ),
    );
  }
}
