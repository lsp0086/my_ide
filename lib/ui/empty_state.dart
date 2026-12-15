import 'package:flutter/material.dart';

import '../theme/app_colors.dart';

/// D13：统一空态组件——聊天/文件树/搜索三处此前各写一套手写空态
/// （图标/标题/副文案字号间距互不一致），抽成同一规格：图标 30 + 主文案
/// （textPrimary 13.5 w600）+ 6px + 副文案（textMuted 12.5）+ 可选动作，
/// 外层 padding ≥24 居中。出错态可覆写图标/标题语义色（statusError）。
class EmptyState extends StatelessWidget {
  const EmptyState({
    super.key,
    required this.icon,
    required this.title,
    this.detail,
    this.iconColor,
    this.titleColor,
    this.action,
    this.padding = const EdgeInsets.all(24),
  });

  final IconData icon;
  final String title;
  final String? detail;
  final Color? iconColor;
  final Color? titleColor;
  final Widget? action;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        return SingleChildScrollView(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: constraints.hasBoundedHeight
                  ? constraints.maxHeight
                  : 0.0,
            ),
            child: Center(
              child: Padding(
                padding: padding,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 56,
                      height: 56,
                      decoration: BoxDecoration(
                        color: colors.panelHover,
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        icon,
                        size: 26,
                        color: iconColor ?? colors.textMuted,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      title,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: titleColor ?? colors.textPrimary,
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (detail != null) ...[
                      const SizedBox(height: 6),
                      Text(
                        detail!,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: colors.textMuted,
                          fontSize: 12.5,
                          height: 1.45,
                        ),
                      ),
                    ],
                    if (action != null) ...[
                      const SizedBox(height: 14),
                      action!,
                    ],
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
