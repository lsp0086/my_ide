// U1：悬浮对话在小视口下按约束收敛尺寸，不再固定 400x540 溢出。
// 校验：正常窗口保持默认尺寸；360x420、300x300 等矮/窄视口最多占视口
// 减 16 边距且不低于最小可用边长；无穷约束（未布局）回默认。
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ui/ide_shell.dart';

void main() {
  group('U1 悬浮对话尺寸自适应', () {
    test('正常窗口保持 400x540', () {
      expect(floatChatSizeFor(const Size(800, 600)), const Size(400, 540));
      expect(floatChatSizeFor(const Size(1280, 800)), const Size(400, 540));
    });

    test('矮/窄视口最多占视口减 16，不溢出', () {
      final s1 = floatChatSizeFor(const Size(360, 420));
      expect(s1.width, lessThanOrEqualTo(360 - 16));
      expect(s1.height, lessThanOrEqualTo(420 - 16));
      expect(s1.width, greaterThanOrEqualTo(160));
      expect(s1.height, greaterThanOrEqualTo(160));

      final s2 = floatChatSizeFor(const Size(300, 300));
      expect(s2.width, lessThanOrEqualTo(300 - 16));
      expect(s2.height, lessThanOrEqualTo(300 - 16));
      expect(s2.width, greaterThanOrEqualTo(160));
      expect(s2.height, greaterThanOrEqualTo(160));
    });

    test('极小视口保底 160，不缩到不可用', () {
      final s = floatChatSizeFor(const Size(120, 100));
      expect(s.width, 160);
      expect(s.height, 160);
    });

    test('无穷约束（未布局）回默认尺寸', () {
      expect(
        floatChatSizeFor(const Size(double.infinity, double.infinity)),
        const Size(400, 540),
      );
    });
  });
}
