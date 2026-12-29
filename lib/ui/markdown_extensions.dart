import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:markdown/markdown.dart' as md;

import '../theme/app_colors.dart';
import 'chat_code_block.dart';
import 'markdown_skin.dart';

/// 在 flutter_markdown_plus / markdown 之上补齐的语法扩展。
///
/// 为什么不用现成库的高亮语法：`markdown` 包的扩展集（gitHubFlavored /
/// gitHubWeb）只有删除线、表格、任务框、脚注、alert 这一档，没有 `==高亮==`
/// （GitHub 的 mark 只是网页端渲染，源码方言里并无统一文法）。这里自己写
/// 一个 [md.InlineSyntax]，解析与渲染两端共用一套口径：编辑器源码着色也在
/// `code_editor_markdown.dart` 里认同一对 `==`，所以"源码里看到什么色，
/// 预览出来就是什么色"。

/// `==高亮==` → `<mark>`。配对限制在单行内（`[^=\n]`），落单的 `==`
/// 原样输出，不会像强调那样跨行吞掉几十行。
class MarkInlineSyntax extends md.InlineSyntax {
  MarkInlineSyntax() : super(r'==([^=\n]+)==');

  @override
  bool onMatch(md.InlineParser parser, Match match) {
    parser.addNode(md.Element.text('mark', match[1]!));
    return true;
  }
}

/// 所有内置扩展语法（渲染侧统一入口；新增语法加到这里即可全站生效）。
List<md.InlineSyntax> appInlineSyntaxes() => [MarkInlineSyntax()];

/// 渲染用 builders：代码块 + `mark`。
///
/// 为什么必须走 builder 而不是只往样式表里塞 `styles['mark']`：flutter_markdown
/// 的 inline 元素在**收尾**阶段（`visitElementAfterWithContext`）才允许替换
/// 整段内容，`visitText` 只服务块级文本；只补样式表能改颜色，但 `==` 标记
/// 两侧的空白处理与字号都跟着段落走，实测底色会丢。
Map<String, MarkdownElementBuilder> appMarkdownBuilders(
  BuildContext context,
  IdeColors colors,
) => <String, MarkdownElementBuilder>{
  ...chatCodeBlockBuilders(),
  'mark': _MarkElementBuilder(markHighlightStyle(context, colors)),
};

class _MarkElementBuilder extends MarkdownElementBuilder {
  _MarkElementBuilder(this.style);

  final TextStyle style;

  @override
  Widget? visitElementAfterWithContext(
    BuildContext context,
    md.Element element,
    TextStyle? preferredStyle,
    TextStyle? parentStyle,
  ) {
    final text = element.textContent;
    // 字号/行高跟正文，颜色与底色跟皮肤的高亮档（否则高亮块会"跳字号"）。
    return Text(
      text,
      style: style.copyWith(
        fontSize: preferredStyle?.fontSize ?? parentStyle?.fontSize,
        height: parentStyle?.height,
      ),
    );
  }
}

/// `==高亮==` 的前景/底色：取当前皮肤的高亮档（皮肤可单独指定，未指定时
/// 回落行内码配色）。
TextStyle markHighlightStyle(BuildContext context, IdeColors colors) {
  final t = MarkdownSkinTheme.of(currentMarkdownSkin(), colors);
  return TextStyle(
    color: t.highlightFg,
    backgroundColor: t.highlightBg,
    fontWeight: FontWeight.w600,
  );
}
