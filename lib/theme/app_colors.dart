import 'package:flutter/material.dart';

/// Soft block palette inspired by Trae / Codex style IDEs.
@immutable
class IdeColors extends ThemeExtension<IdeColors> {
  const IdeColors({
    required this.canvas,
    required this.panel,
    required this.panelElevated,
    required this.panelHover,
    required this.border,
    required this.borderStrong,
    required this.textPrimary,
    required this.textSecondary,
    required this.textMuted,
    required this.accent,
    required this.accentSoft,
    required this.accentMuted,
    required this.activityBar,
    required this.iconIdle,
    required this.iconActive,
    required this.inputFill,
    required this.divider,
    required this.shadow,
    required this.userBubbleBorder,
    required this.sendIcon,
    required this.danger,
    required this.dangerStrong,
    required this.onDanger,
    required this.statusError,
    required this.statusWarn,
    required this.statusOk,
    required this.statusInfo,
  });

  final Color canvas;
  final Color panel;
  final Color panelElevated;
  final Color panelHover;
  final Color border;
  final Color borderStrong;
  final Color textPrimary;
  final Color textSecondary;
  final Color textMuted;
  final Color accent;
  final Color accentSoft;
  final Color accentMuted;
  final Color activityBar;
  final Color iconIdle;
  final Color iconActive;
  final Color inputFill;
  final Color divider;
  final Color shadow;
  final Color userBubbleBorder;
  final Color sendIcon;

  /// 危险语义：danger 为实心危险底（白字按钮/红色回退气泡，亮暗两主题
  /// 均保白字可读）；dangerStrong 为更深的容器底（错误横幅，配白字）。
  /// F9：onDanger 为配对前景色——此前横幅文字裸 Colors.white 依赖
  /// dangerStrong 恒深底，后续调色即失去对比。
  final Color danger;
  final Color dangerStrong;

  /// F9：dangerStrong 容器上的前景色（当前两主题 dangerStrong 均为深底，
  /// 取白；调浅底色时同步调此字段）。
  final Color onDanger;

  /// E14：语义状态色（错误/警告/成功/信息）——此前散布 15+ 处裸 0xFF
  /// 字面量，仅错误红就有 4 种取值且 info/warn 不随亮暗切换。取值对齐
  /// GitHub Primer 语义色（亮暗两套各自保证可读对比度），回归断言要求
  /// 亮暗取值不同。豁免点（不改）：_ThemePreview、stats_panel 双色阶、
  /// diff_view 亮暗对。
  final Color statusError;
  final Color statusWarn;
  final Color statusOk;
  final Color statusInfo;

  static const dark = IdeColors(
    canvas: Color(0xFF0E0E10),
    panel: Color(0xFF17171A),
    panelElevated: Color(0xFF1F1F23),
    panelHover: Color(0xFF26262B),
    border: Color(0x1AFFFFFF),
    borderStrong: Color(0x28FFFFFF),
    textPrimary: Color(0xFFE8E8EA),
    textSecondary: Color(0xFF9A9AA0),
    // A5-5：#6B6B72 对暗面板 #161618 仅 ≈3.4:1（11-12px 小字低于 WCAG
    // AA 4.5:1）→ 提亮至 #8E8E96（对 panel ≈5.6:1、panelElevated/canvas
    // 均 ≥5.2:1）；刻意低于 textSecondary（#9A9AA0 ≈6.5:1）保持
    // primary > secondary > muted 的视觉层级（任务建议的 #9E9EA6 ≈6.8:1
    // 会反超 secondary）。
    textMuted: Color(0xFF8E8E96),
    accent: Color(0xFF6C8CFF),
    accentSoft: Color(0x306C8CFF),
    accentMuted: Color(0xFF4A5F99),
    activityBar: Color(0xFF121214),
    iconIdle: Color(0xFF7A7A82),
    iconActive: Color(0xFFE8E8EA),
    inputFill: Color(0xFF1A1A1D),
    divider: Color(0x12FFFFFF),
    shadow: Color(0x33000000),
    userBubbleBorder: Color(0x4D6C8CFF),
    sendIcon: Color(0xFFFFFFFF),
    danger: Color(0xFFE03131),
    dangerStrong: Color(0xFF5C2B2B),
    onDanger: Color(0xFFFFFFFF),
    statusError: Color(0xFFF85149),
    statusWarn: Color(0xFFE3B341),
    statusOk: Color(0xFF3FB950),
    statusInfo: Color(0xFF539BF5),
  );

  /// Trae-like light palette from the reference screenshot.
  static const light = IdeColors(
    canvas: Color(0xFFF2F2F4),
    panel: Color(0xFFF7F7F8),
    panelElevated: Color(0xFFFFFFFF),
    panelHover: Color(0xFFECECEF),
    border: Color(0x18000000),
    borderStrong: Color(0x24000000),
    textPrimary: Color(0xFF1C1C1E),
    textSecondary: Color(0xFF6B6B70),
    // A5-5：#9A9AA0 对白卡（panelElevated #FFFFFF）仅 ≈2.8:1（11-12px
    // 小字低于 WCAG AA 4.5:1）→ 加深至 #6E6E76（对白卡 ≈5.1:1、panel/
    // canvas ≈4.7/4.5:1）；仍弱于 textSecondary（#6B6B70 ≈5.3:1）保持
    // primary > secondary > muted 的视觉层级。
    textMuted: Color(0xFF6E6E76),
    accent: Color(0xFF5B7CFF),
    accentSoft: Color(0x245B7CFF),
    accentMuted: Color(0xFF7A8FC9),
    activityBar: Color(0xFFF7F7F8),
    iconIdle: Color(0xFF8A8A90),
    iconActive: Color(0xFF1C1C1E),
    inputFill: Color(0xFFFFFFFF),
    divider: Color(0x14000000),
    shadow: Color(0x14000000),
    userBubbleBorder: Color(0x4D5B7CFF),
    sendIcon: Color(0xFFFFFFFF),
    danger: Color(0xFFD03A3A),
    dangerStrong: Color(0xFF8A1F1F),
    onDanger: Color(0xFFFFFFFF),
    statusError: Color(0xFFCF222E),
    statusWarn: Color(0xFF9A6700),
    statusOk: Color(0xFF1A7F37),
    statusInfo: Color(0xFF0969DA),
  );

  static IdeColors of(BuildContext context) {
    final colors = Theme.of(context).extension<IdeColors>();
    // F4：缺主题扩展属接线错误（ThemeData 必须经 buildIdeTheme 构建）。
    // 此前静默回落 dark 掩盖了裸 MaterialApp 宿主的漏配；测试/调试期
    // 直接断言暴露。生产（assert 关闭）仍回落 dark 保证不崩。
    assert(() {
      if (colors != null) return true;
      throw FlutterError(
        'IdeColors.of 找不到 IdeColors 主题扩展：请用 '
        'buildIdeTheme(brightness) 构建 ThemeData（或给测试宿主的 '
        'MaterialApp 传 theme: buildIdeTheme(...)）。',
      );
    }());
    return colors ?? dark;
  }

  @override
  IdeColors copyWith({
    Color? canvas,
    Color? panel,
    Color? panelElevated,
    Color? panelHover,
    Color? border,
    Color? borderStrong,
    Color? textPrimary,
    Color? textSecondary,
    Color? textMuted,
    Color? accent,
    Color? accentSoft,
    Color? accentMuted,
    Color? activityBar,
    Color? iconIdle,
    Color? iconActive,
    Color? inputFill,
    Color? divider,
    Color? shadow,
    Color? userBubbleBorder,
    Color? sendIcon,
    Color? danger,
    Color? dangerStrong,
    Color? onDanger,
    Color? statusError,
    Color? statusWarn,
    Color? statusOk,
    Color? statusInfo,
  }) {
    return IdeColors(
      canvas: canvas ?? this.canvas,
      panel: panel ?? this.panel,
      panelElevated: panelElevated ?? this.panelElevated,
      panelHover: panelHover ?? this.panelHover,
      border: border ?? this.border,
      borderStrong: borderStrong ?? this.borderStrong,
      textPrimary: textPrimary ?? this.textPrimary,
      textSecondary: textSecondary ?? this.textSecondary,
      textMuted: textMuted ?? this.textMuted,
      accent: accent ?? this.accent,
      accentSoft: accentSoft ?? this.accentSoft,
      accentMuted: accentMuted ?? this.accentMuted,
      activityBar: activityBar ?? this.activityBar,
      iconIdle: iconIdle ?? this.iconIdle,
      iconActive: iconActive ?? this.iconActive,
      inputFill: inputFill ?? this.inputFill,
      divider: divider ?? this.divider,
      shadow: shadow ?? this.shadow,
      userBubbleBorder: userBubbleBorder ?? this.userBubbleBorder,
      sendIcon: sendIcon ?? this.sendIcon,
      danger: danger ?? this.danger,
      dangerStrong: dangerStrong ?? this.dangerStrong,
      onDanger: onDanger ?? this.onDanger,
      statusError: statusError ?? this.statusError,
      statusWarn: statusWarn ?? this.statusWarn,
      statusOk: statusOk ?? this.statusOk,
      statusInfo: statusInfo ?? this.statusInfo,
    );
  }

  @override
  IdeColors lerp(ThemeExtension<IdeColors>? other, double t) {
    if (other is! IdeColors) return this;
    return IdeColors(
      canvas: Color.lerp(canvas, other.canvas, t)!,
      panel: Color.lerp(panel, other.panel, t)!,
      panelElevated: Color.lerp(panelElevated, other.panelElevated, t)!,
      panelHover: Color.lerp(panelHover, other.panelHover, t)!,
      border: Color.lerp(border, other.border, t)!,
      borderStrong: Color.lerp(borderStrong, other.borderStrong, t)!,
      textPrimary: Color.lerp(textPrimary, other.textPrimary, t)!,
      textSecondary: Color.lerp(textSecondary, other.textSecondary, t)!,
      textMuted: Color.lerp(textMuted, other.textMuted, t)!,
      accent: Color.lerp(accent, other.accent, t)!,
      accentSoft: Color.lerp(accentSoft, other.accentSoft, t)!,
      accentMuted: Color.lerp(accentMuted, other.accentMuted, t)!,
      activityBar: Color.lerp(activityBar, other.activityBar, t)!,
      iconIdle: Color.lerp(iconIdle, other.iconIdle, t)!,
      iconActive: Color.lerp(iconActive, other.iconActive, t)!,
      inputFill: Color.lerp(inputFill, other.inputFill, t)!,
      divider: Color.lerp(divider, other.divider, t)!,
      shadow: Color.lerp(shadow, other.shadow, t)!,
      userBubbleBorder: Color.lerp(
        userBubbleBorder,
        other.userBubbleBorder,
        t,
      )!,
      sendIcon: Color.lerp(sendIcon, other.sendIcon, t)!,
      danger: Color.lerp(danger, other.danger, t)!,
      dangerStrong: Color.lerp(dangerStrong, other.dangerStrong, t)!,
      onDanger: Color.lerp(onDanger, other.onDanger, t)!,
      statusError: Color.lerp(statusError, other.statusError, t)!,
      statusWarn: Color.lerp(statusWarn, other.statusWarn, t)!,
      statusOk: Color.lerp(statusOk, other.statusOk, t)!,
      statusInfo: Color.lerp(statusInfo, other.statusInfo, t)!,
    );
  }
}

ThemeData buildIdeTheme(Brightness brightness) {
  final colors = brightness == Brightness.dark
      ? IdeColors.dark
      : IdeColors.light;
  final base = brightness == Brightness.dark
      ? ThemeData.dark(useMaterial3: true)
      : ThemeData.light(useMaterial3: true);

  // F4：组件级主题一次性补齐。此前 Card/Dialog/Chip/Divider/选区等默认
  // 落到 Material 默认色（亮色灰卡、暗色刺眼空格/对话框），与 30+ 自绘
  // 面板割裂；这里统一走 IdeColors（亮暗两套同源）。
  final cardShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(12),
    side: BorderSide(color: colors.border),
  );

  return base.copyWith(
    brightness: brightness,
    scaffoldBackgroundColor: colors.canvas,
    // U1.4：colorScheme 全面映射 IdeColors——此前 secondaryContainer/outline/
    // onSurfaceVariant 等落回 M3 默认，FilledButton.tonal 在亮暗主题下均漏出
    // 默认薰衣草紫/灰紫描边，与蓝色 accent 体系撞色。
    colorScheme: base.colorScheme.copyWith(
      brightness: brightness,
      surface: colors.panel,
      primary: colors.accent,
      onPrimary: colors.sendIcon,
      secondary: colors.accentMuted,
      onSecondary: colors.sendIcon,
      secondaryContainer: colors.accentSoft,
      onSecondaryContainer: colors.accent,
      error: colors.statusError,
      onError: colors.onDanger,
      outline: colors.borderStrong,
      outlineVariant: colors.border,
      onSurface: colors.textPrimary,
      onSurfaceVariant: colors.textSecondary,
    ),
    // U1.5：按钮族统一 10px 圆角与 IdeColors 配色，面板内的裸 TextButton/
    // OutlinedButton 不再掉回 M3 默认档位（默认 40 高/64 最小宽）。
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: colors.accent,
        foregroundColor: colors.sendIcon,
        disabledBackgroundColor: colors.panelHover,
        disabledForegroundColor: colors.textMuted,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        textStyle: TextStyle(
          color: colors.sendIcon,
          fontSize: 12.5,
          fontWeight: FontWeight.w600,
        ),
        minimumSize: const Size(0, 32),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: colors.textPrimary,
        disabledForegroundColor: colors.textMuted,
        side: BorderSide(color: colors.borderStrong),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        textStyle: TextStyle(
          color: colors.textPrimary,
          fontSize: 12.5,
          fontWeight: FontWeight.w600,
        ),
        minimumSize: const Size(0, 32),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: colors.accent,
        disabledForegroundColor: colors.textMuted,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        textStyle: TextStyle(
          color: colors.accent,
          fontSize: 12.5,
          fontWeight: FontWeight.w600,
        ),
        minimumSize: const Size(0, 28),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
    ),
    // U1.6：裸 ListTile/SwitchListTile 统一排版（title/subtitle/icon 走
    // IdeColors，字号对齐全应用 13/12 档位）。
    listTileTheme: ListTileThemeData(
      iconColor: colors.textSecondary,
      titleTextStyle: TextStyle(
        color: colors.textPrimary,
        fontSize: 13,
        fontWeight: FontWeight.w500,
      ),
      subtitleTextStyle: TextStyle(
        color: colors.textSecondary,
        fontSize: 12,
        height: 1.35,
      ),
    ),
    // U1.1：SnackBar 此前为 M3 默认横条（暗色浅灰块/亮色深蓝块），与自绘
    // 弹层双套体系；统一为 panelElevated 浮层 + borderStrong 描边。
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: colors.panelElevated,
      elevation: 6,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: colors.borderStrong),
      ),
      contentTextStyle: TextStyle(color: colors.textPrimary, fontSize: 12.5),
      actionTextColor: colors.accent,
      closeIconColor: colors.textSecondary,
    ),
    // U1.2：Tooltip 此前为 M3 默认反色块（暗色下白盒穿帮）。
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: colors.panelElevated,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: colors.borderStrong),
        boxShadow: [
          BoxShadow(
            color: colors.shadow,
            blurRadius: 12,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      textStyle: TextStyle(
        color: colors.textSecondary,
        fontSize: 11.5,
        height: 1.3,
      ),
      waitDuration: const Duration(milliseconds: 500),
    ),
    // U1.3：showMenu/PopupMenuItem 统一为自绘弹层规格（panelElevated + 描边
    // + 12px 圆角），右键菜单不再掉回 M3 默认。
    popupMenuTheme: PopupMenuThemeData(
      color: colors.panelElevated,
      surfaceTintColor: Colors.transparent,
      elevation: 8,
      shadowColor: colors.shadow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: colors.borderStrong),
      ),
      textStyle: TextStyle(color: colors.textPrimary, fontSize: 12.5),
    ),
    extensions: <ThemeExtension<dynamic>>[colors],
    cardTheme: CardThemeData(
      color: colors.panelElevated,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      shape: cardShape,
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: colors.panelElevated,
      surfaceTintColor: Colors.transparent,
      elevation: 8,
      shadowColor: colors.shadow,
      titleTextStyle: TextStyle(
        color: colors.textPrimary,
        fontSize: 15,
        fontWeight: FontWeight.w600,
      ),
      contentTextStyle: TextStyle(
        color: colors.textSecondary,
        fontSize: 12.5,
        height: 1.45,
      ),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    ),
    chipTheme: base.chipTheme.copyWith(
      backgroundColor: colors.panelHover,
      selectedColor: colors.accentSoft,
      checkmarkColor: colors.accent,
      side: BorderSide(color: colors.border),
      labelStyle: TextStyle(color: colors.textPrimary, fontSize: 12),
      secondaryLabelStyle: TextStyle(color: colors.accent, fontSize: 12),
      iconTheme: IconThemeData(color: colors.textSecondary, size: 16),
    ),
    dividerTheme: DividerThemeData(color: colors.divider),
    // U4-SWITCH：6 处裸 Switch / 1 处裸 Checkbox（webdav/skills/mcp/provider）
    // 此前回退 M3 默认档位——默认 48 高轨道、默认紫色系（跟随 colorScheme
    // primary 才勉强变蓝），与面板紧凑视觉脱节；统一 accent 选中 + 紧凑体型。
    switchTheme: base.switchTheme.copyWith(
      thumbColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) return colors.sendIcon;
        return colors.textMuted;
      }),
      trackColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) return colors.accent;
        return colors.panelHover;
      }),
      trackOutlineColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) return Colors.transparent;
        return colors.border;
      }),
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
    ),
    checkboxTheme: base.checkboxTheme.copyWith(
      fillColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) return colors.accent;
        return colors.panelHover;
      }),
      checkColor: WidgetStateProperty.resolveWith((_) => colors.sendIcon),
      side: BorderSide(color: colors.border),
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      visualDensity: VisualDensity.compact,
    ),
    sliderTheme: base.sliderTheme.copyWith(
      activeTrackColor: colors.accent,
      inactiveTrackColor: colors.panelHover,
      thumbColor: colors.accent,
      overlayColor: colors.accentSoft,
      valueIndicatorColor: colors.panelElevated,
      valueIndicatorTextStyle: TextStyle(
        color: colors.textPrimary,
        fontSize: 11,
      ),
    ),
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: colors.accent,
      selectionColor: colors.accentSoft,
      selectionHandleColor: colors.accent,
    ),
  );
}

/// 第6轮-D11：GitHub diff 四色单一定义处——此前 diff_view.dart 与
/// git_staging_panel.dart 各自就地复制同一套底色/前景色（含亮暗分支），
/// 改一处漏一处即两侧观感漂移。所有 diff 渲染统一经本类取色。
@immutable
class IdeDiffColors {
  const IdeDiffColors({
    required this.addBg,
    required this.delBg,
    required this.hunkBg,
    required this.addFg,
    required this.delFg,
    required this.metaFg,
    required this.gutterBg,
    required this.gutterFg,
  });

  factory IdeDiffColors.of(BuildContext context, IdeColors colors) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return IdeDiffColors(
      addBg: (isDark ? const Color(0xFF1B4332) : const Color(0xFFE6FFEC))
          .withValues(alpha: isDark ? 0.55 : 1),
      delBg: (isDark ? const Color(0xFF4A1C24) : const Color(0xFFFFEBE9))
          .withValues(alpha: isDark ? 0.55 : 1),
      hunkBg: (isDark ? const Color(0xFF1F2A44) : const Color(0xFFDDF4FF))
          .withValues(alpha: isDark ? 0.7 : 1),
      addFg: isDark ? const Color(0xFF7EE787) : const Color(0xFF116329),
      delFg: isDark ? const Color(0xFFFF7B72) : const Color(0xFFCF222E),
      metaFg: colors.accent,
      gutterBg: colors.panel,
      gutterFg: colors.textMuted,
    );
  }

  final Color addBg;
  final Color delBg;
  final Color hunkBg;
  final Color addFg;
  final Color delFg;
  final Color metaFg;
  final Color gutterBg;
  final Color gutterFg;
}
