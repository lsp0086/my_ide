import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/theme/app_colors.dart';

/// U1：全局主题收口回归——buildIdeTheme 亮暗两套都必须把 M3 默认漏配
/// （SnackBar/Tooltip/PopupMenu/按钮族/ListTile/colorScheme）接到 IdeColors，
/// 防止后续重构再让裸 Material 组件掉回默认样式穿帮。
void main() {
  for (final brightness in Brightness.values) {
    final theme = buildIdeTheme(brightness);
    final colors = theme.extension<IdeColors>()!;
    final label = brightness == Brightness.dark ? 'dark' : 'light';

    group('buildIdeTheme($label) 主题令牌接线', () {
      testWidgets('colorScheme 映射 IdeColors', (tester) async {
        final scheme = theme.colorScheme;
        expect(scheme.surface, colors.panel);
        expect(scheme.primary, colors.accent);
        expect(scheme.secondaryContainer, colors.accentSoft);
        expect(scheme.onSecondaryContainer, colors.accent);
        expect(scheme.outline, colors.borderStrong);
        expect(scheme.outlineVariant, colors.border);
        expect(scheme.onSurfaceVariant, colors.textSecondary);
        expect(scheme.error, colors.statusError);
      });

      testWidgets('snackBarTheme 浮层接 panelElevated + 描边', (tester) async {
        final snackBar = theme.snackBarTheme;
        expect(snackBar.behavior, SnackBarBehavior.floating);
        expect(snackBar.backgroundColor, colors.panelElevated);
        final shape = snackBar.shape;
        expect(shape, isA<RoundedRectangleBorder>());
        expect((shape as RoundedRectangleBorder).side.color,
            colors.borderStrong);
      });

      testWidgets('tooltipTheme 接 panelElevated 底', (tester) async {
        final tooltip = theme.tooltipTheme;
        expect(tooltip.decoration, isA<BoxDecoration>());
        expect((tooltip.decoration! as BoxDecoration).color,
            colors.panelElevated);
        expect(tooltip.textStyle?.color, colors.textSecondary);
      });

      testWidgets('popupMenuTheme 接 panelElevated + 描边', (tester) async {
        final popup = theme.popupMenuTheme;
        expect(popup.color, colors.panelElevated);
        expect(popup.shape, isA<RoundedRectangleBorder>());
        expect(
            (popup.shape! as RoundedRectangleBorder).side.color,
            colors.borderStrong);
      });

      testWidgets('按钮族统一圆角与 IdeColors 配色', (tester) async {
        final filled = theme.filledButtonTheme.style!;
        expect(filled.backgroundColor!.resolve({}), colors.accent);
        expect(filled.foregroundColor!.resolve({}), colors.sendIcon);
        expect(filled.shape!.resolve({}), isA<RoundedRectangleBorder>());

        final outlined = theme.outlinedButtonTheme.style!;
        expect(outlined.foregroundColor!.resolve({}), colors.textPrimary);
        expect(outlined.side!.resolve({})!.color, colors.borderStrong);

        final text = theme.textButtonTheme.style!;
        expect(text.foregroundColor!.resolve({}), colors.accent);
      });

      testWidgets('listTileTheme 标题/副标题/图标接色', (tester) async {
        final listTile = theme.listTileTheme;
        expect(listTile.titleTextStyle?.color, colors.textPrimary);
        expect(listTile.subtitleTextStyle?.color, colors.textSecondary);
        expect(listTile.iconColor, colors.textSecondary);
      });

      testWidgets('亮暗两套取值不同（防单色硬编码回归）', (tester) async {
        final other = buildIdeTheme(
          brightness == Brightness.dark ? Brightness.light : Brightness.dark,
        );
        final otherColors = other.extension<IdeColors>()!;
        expect(otherColors.panelElevated, isNot(colors.panelElevated));
        expect(other.snackBarTheme.backgroundColor,
            isNot(theme.snackBarTheme.backgroundColor));
      });
    });
  }
}
