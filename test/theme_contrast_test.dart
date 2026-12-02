import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/theme/app_colors.dart';

/// A5-5：次级文字对比度回归——textMuted 用于 11-12px 小字（提示行/hint/
/// 弹层副标题），此前亮色 #9A9AA0 对白卡 ≈2.8:1、暗色 #6B6B72 对暗面板
/// ≈3.4:1，均低于 WCAG 2.x AA 正文阈值 4.5:1。按 WCAG 相对亮度公式对
/// 两主题的实际背景色（从 IdeColors 取）断言达标，并保持
/// primary > secondary > muted 的既有视觉层级不反转。
double _linearize(double c) =>
    c <= 0.03928 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4).toDouble();

double _relativeLuminance(Color c) =>
    0.2126 * _linearize(c.r) +
    0.7152 * _linearize(c.g) +
    0.0722 * _linearize(c.b);

double _contrastRatio(Color a, Color b) {
  final la = _relativeLuminance(a);
  final lb = _relativeLuminance(b);
  final hi = math.max(la, lb);
  final lo = math.min(la, lb);
  return (hi + 0.05) / (lo + 0.05);
}

void main() {
  group('A5-5 textMuted 对主背景 ≥ WCAG AA 4.5:1', () {
    test('亮色：对卡/面板/画布全部达标', () {
      const c = IdeColors.light;
      // 亮色卡背景 = _SettingsCard 用的 panelElevated（白）。
      expect(_contrastRatio(c.textMuted, c.panelElevated), greaterThanOrEqualTo(4.5));
      expect(_contrastRatio(c.textMuted, c.panel), greaterThanOrEqualTo(4.5));
      expect(_contrastRatio(c.textMuted, c.canvas), greaterThanOrEqualTo(4.5));
      // 达标值应为任务建议的 #6E6E76（防回归漂回浅值）。
      expect(c.textMuted, const Color(0xFF6E6E76));
    });

    test('暗色：对面板/浮层卡/画布全部达标', () {
      const c = IdeColors.dark;
      // 暗色面板背景 = panel。
      expect(_contrastRatio(c.textMuted, c.panel), greaterThanOrEqualTo(4.5));
      expect(_contrastRatio(c.textMuted, c.panelElevated), greaterThanOrEqualTo(4.5));
      expect(_contrastRatio(c.textMuted, c.canvas), greaterThanOrEqualTo(4.5));
      // 达标值应为 #8E8E96（防回归漂回深值）。
      expect(c.textMuted, const Color(0xFF8E8E96));
    });

    test('muted 弱于 secondary：两主题对比度层级不反转', () {
      for (final c in [IdeColors.light, IdeColors.dark]) {
        for (final bg in [c.panelElevated, c.panel, c.canvas]) {
          expect(
            _contrastRatio(c.textMuted, bg),
            lessThan(_contrastRatio(c.textSecondary, bg)),
            reason: 'muted 必须仍弱于 secondary，否则次级层级反转',
          );
        }
      }
    });
  });
}
