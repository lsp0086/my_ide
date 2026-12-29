import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/ui/code_editor.dart';

/// markdown 源码着色：列表项里的加粗必须真的加粗（`**标签**：内容` 与
/// `- **1111:** 内容` 同口径），否则用户会看到「一行加粗一行不加粗」。
void main() {
  const colors = IdeColors.light;

  /// 收集一段 span 树里字重为 w700 的文本片段。
  List<String> boldTexts(InlineSpan span, [List<String>? out]) {
    final acc = out ?? <String>[];
    if (span is TextSpan) {
      if ((span.style?.fontWeight ?? FontWeight.w400) == FontWeight.w700 &&
          span.text != null) {
        acc.add(span.text!);
      }
      for (final c in span.children ?? const <InlineSpan>[]) {
        boldTexts(c, acc);
      }
    }
    return acc;
  }

  test('列表项里 **粗体**：中文标签与纯数字标签都加粗', () {
    final label = mdLineSpanForTest('- **Agent 稳定性**：模型重试', colors);
    expect(boldTexts(label).join(), contains('Agent 稳定性'));

    final digits = mdLineSpanForTest('- **1111:** 测试', colors);
    expect(
      boldTexts(digits).join(),
      contains('1111:'),
      reason: '数字+冒号的标签同样要加粗，不能只有中文标签生效',
    );

    // 全角冒号在 ** 内也要加粗（中文输入法默认冒号）。
    final fullWidth = mdLineSpanForTest('- **1111：** 测试', colors);
    expect(boldTexts(fullWidth).join(), contains('1111：'));

    // 星号紧贴中文冒号（** 在冒号外）同口径。
    final outside = mdLineSpanForTest('- **1111**：测试', colors);
    expect(boldTexts(outside).join(), contains('1111'));
  });

  test('未写 ** 的列表项不伪造加粗（语法如实着色）', () {
    final plain = mdLineSpanForTest('- 1111: 测试', colors);
    expect(boldTexts(plain), isEmpty, reason: '没写 ** 就不该显示成加粗');
  });
}
