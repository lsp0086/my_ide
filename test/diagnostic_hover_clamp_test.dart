import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ui/code_editor.dart';

/// C3：诊断 hover 卡近编辑器右/下边缘被硬裁——clampDiagnosticHoverPosition
/// 按 Stack 视口与卡片实测尺寸钳制（右/下溢出向左/上收），不溢出时锚点不变。
void main() {
  group('clampDiagnosticHoverPosition', () {
    test('右下溢出时向左上收，卡片完全落在视口内（8px 边距）', () {
      const viewport = Size(300, 200);
      const card = Size(100, 50);
      final pos = clampDiagnosticHoverPosition(
        viewport,
        card,
        const Offset(280, 180),
      );
      // 右/下贴视口边距：300-100-8=192，200-50-8=142。
      expect(pos, const Offset(192, 142));
      expect(pos.dx + card.width, lessThanOrEqualTo(viewport.width - 8));
      expect(pos.dy + card.height, lessThanOrEqualTo(viewport.height - 8));
      expect(pos.dx, greaterThanOrEqualTo(0));
      expect(pos.dy, greaterThanOrEqualTo(0));
    });

    test('不溢出时锚点原样返回（0,0 不被移动）', () {
      const viewport = Size(300, 200);
      const card = Size(100, 50);
      final pos = clampDiagnosticHoverPosition(
        viewport,
        card,
        Offset.zero,
      );
      expect(pos, Offset.zero);
    });

    test('卡片大于视口翻转目标为负时贴硬边 0，不负偏移', () {
      const viewport = Size(200, 120);
      const card = Size(420, 300);
      final pos = clampDiagnosticHoverPosition(
        viewport,
        card,
        const Offset(150, 90),
      );
      expect(pos.dx, 0);
      expect(pos.dy, 0);
    });
  });
}
