import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/chat_code_block.dart';
import 'package:my_ide/ui/markdown_extensions.dart';
import 'package:my_ide/ui/markdown_skin.dart';

/// Markdown 视觉层：
///  1) 皮肤目录至少 12 套，label/description 齐全且唯一，每套都能生成样式表；
///  2) `==高亮==` 是扩展语法，预览端渲染成带底色文字、源码端（编辑器）
///     由 `code_editor_markdown.dart` 同口径着色；
///  3) 渲染与皮肤解耦：不同皮肤 `highlightBg/Fg` 有差异，靠皮肤决定观感。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Widget host(Widget child) => MaterialApp(
    theme: buildIdeTheme(Brightness.dark),
    home: ThemeScope(
      controller: ThemeController(),
      child: Scaffold(body: child),
    ),
  );

  test('皮肤目录至少 12 套，label/description 不重复', () {
    expect(MarkdownSkin.values.length, greaterThanOrEqualTo(12));
    final labels = <String>{};
    final descs = <String>{};
    for (final skin in MarkdownSkin.values) {
      expect(skin.label.trim(), isNotEmpty, reason: '${skin.name} 缺 label');
      expect(skin.description.trim(), isNotEmpty, reason: '${skin.name} 缺描述');
      expect(labels.add(skin.label), isTrue, reason: '${skin.name} label 重复');
      expect(descs.add(skin.description), isTrue, reason: '${skin.name} 描述重复');
      // fromName 反查能回到自己（设置持久化键）。
      expect(MarkdownSkin.fromName(skin.name), skin);
    }
  });

  test('每套皮肤在亮/暗主题下都能取值且高亮色可用', () {
    for (final colors in [IdeColors.dark, IdeColors.light]) {
      for (final skin in MarkdownSkin.values) {
        final t = MarkdownSkinTheme.of(skin, colors);
        expect(t.highlightFg, isNotNull, reason: '${skin.name} 高亮前景为空');
        expect(t.highlightBg, isNotNull, reason: '${skin.name} 高亮底色为空');
        // 分隔线/引用/表格边框这类装饰至少有一处非全透明，否则"皮肤"等于没生效。
        expect(t.rule.border, isNotNull, reason: '${skin.name} 分隔线缺失');
      }
    }
  });

  testWidgets('==高亮== 渲染成带底色文字，== 不残留', (tester) async {
    await tester.pumpWidget(
      host(
        Builder(
          builder: (context) {
            final colors = IdeColors.of(context);
            return MarkdownBody(
              data: '前面 ==重点结论== 后面',
              styleSheet: appMarkdownStyleSheet(context, colors),
              builders: appMarkdownBuilders(context, colors),
              inlineSyntaxes: appInlineSyntaxes(),
            );
          },
        ),
      ),
    );
    await tester.pump();

    // 渲染结果是一条 RichText：递归找带底色的 TextSpan，且它的文字就是
    // 高亮内容（markdown 的 inline 文本不会生成独立 Text widget）。
    bool hasHighlightedSpan(InlineSpan span, String needle) {
      if (span is TextSpan) {
        if (span.text != null &&
            span.text!.contains(needle) &&
            span.style?.backgroundColor != null) {
          return true;
        }
        for (final child in span.children ?? const <InlineSpan>[]) {
          if (hasHighlightedSpan(child, needle)) return true;
        }
      }
      return false;
    }

    final anyHighlighted = tester
        .widgetList<RichText>(find.byType(RichText))
        .any((w) => hasHighlightedSpan(w.text, '重点结论'));
    expect(anyHighlighted, isTrue, reason: '高亮语法没有底色');
    // 标记符本身不能漏出来。
    expect(find.textContaining('==重点结论==', findRichText: true), findsNothing);
  });

  testWidgets('没有扩展语法时 == 原样保留（不误伤普通文本）', (tester) async {
    await tester.pumpWidget(
      host(
        Builder(
          builder: (context) {
            final colors = IdeColors.of(context);
            return MarkdownBody(
              data: '比较 a == b 的结果',
              styleSheet: appMarkdownStyleSheet(context, colors),
              builders: appMarkdownBuilders(context, colors),
            );
          },
        ),
      ),
    );
    await tester.pump();
    expect(find.textContaining('a == b', findRichText: true), findsOneWidget);
  });
}
