part of 'code_editor.dart';

/// markdown 源码着色（对齐 Trae / VS Code 的 md 源码口径）。
///
/// 为什么不复用 re_highlight 的 markdown 语法：它按「行块」配对行内强调，
/// 正文里落单的 `*` 会一路斜到几十行后（U3 已因此在 markdown 上禁用斜体/
/// 字重）。这里改成逐行词法：行内强调天然不会跨行，同时能给出标题层级、
/// 行内代码底纹、链接下划线、引用/围栏/表格这些语法高亮做不到的观感。
class _MdPalette {
  const _MdPalette({
    required this.body,
    required this.marker,
    required this.heading,
    required this.codeFg,
    required this.codeBg,
    required this.link,
    required this.quote,
    required this.bold,
    required this.checkbox,
    required this.dark,
  });

  /// 取值对齐 Trae CN 实际渲染（不是 theme-defaults 的经典栗色 #800000）：
  /// 在用户提供的 Trae md 源码截图上逐像素取样得到——标题 `#xxx` 为
  /// #175CE6 蓝且 `#` 号同色、行内代码正文为 #4DA621 绿（反引号仍是
  /// 灰色标记）、正文 #31353A、列表/围栏符号 #8E9093。加粗沿用正文色
  /// 只加字重（Trae 里 `**xx**` 不换色）。暗色主题取同色相提亮值。
  factory _MdPalette.of(IdeColors colors) {
    final dark = colors.canvas.computeLuminance() < 0.4;
    return _MdPalette(
      body: dark ? const Color(0xFFD7D9DC) : const Color(0xFF31353A),
      marker: dark ? const Color(0xFF8A8F98) : const Color(0xFF8E9093),
      heading: dark ? const Color(0xFF6CA4FF) : const Color(0xFF175CE6),
      codeFg: dark ? const Color(0xFF7EC46B) : const Color(0xFF4DA621),
      // Trae 的行内代码不带底色，只有颜色区分；这里保持同口径。
      codeBg: Colors.transparent,
      bold: dark ? const Color(0xFFE6E8EB) : const Color(0xFF31353A),
      // Trae 的 md 源码里链接与标题同蓝，带下划线。
      link: dark ? const Color(0xFF6CA4FF) : const Color(0xFF175CE6),
      quote: colors.textMuted,
      checkbox: colors.accent,
      dark: dark,
    );
  }

  /// 正文色（Trae md 源码实测 #31353A，比通用 textPrimary 偏灰一档）。
  final Color body;
  final Color marker;
  final Color heading;
  final Color codeFg;
  final Color codeBg;
  final Color link;
  final Color quote;
  final Color bold;
  final Color checkbox;
  final bool dark;
}

/// 编辑器接线：按 pane 的围栏缓存给出本行 span。
extension CodeEditorMarkdown on CodeEditorPaneState {
  TextSpan _mdLineSpanFor({
    required BuildContext context,
    required int index,
    required CodeLine codeLine,
    required TextStyle style,
    required TextSpan fallback,
  }) {
    final palette = _MdPalette.of(IdeColors.of(context));
    final flags = _mdFenceFlags ??= _mdFenceFlagsOf(
      <String>[
        for (var i = 0; i < _controller.codeLines.length; i++)
          _controller.codeLines[i].text,
      ],
    );
    final flag = index >= 0 && index < flags.length ? flags[index] : 0;
    if (codeLine.text.isEmpty) return fallback;
    return _mdLineSpan(
      text: codeLine.text,
      // 正文色统一换成 Trae 实测的 #31353A（调用方 style 是通用 textPrimary）。
      base: style.copyWith(color: palette.body),
      pal: palette,
      fenceFlag: flag,
    );
  }

  /// 面包屑末段：光标所在小节最近的上方标题行原文（含 `#` 前缀，如
  /// `# 迭代规则`）。Trae 的 md 头部就是这么跟着光标走的。无标题返回 null。
  String? get mdHeadingAtCursor {
    final text = _controller.text;
    if (text.isEmpty) return null;
    final lines = text.split('\n');
    var line = lines.length - 1;
    // re_editor 的选区直接给行号（extentIndex），不必按字符偏移换算。
    final sel = _controller.selection;
    if (sel.extentIndex >= 0 && sel.extentIndex < lines.length) {
      line = sel.extentIndex;
    }
    for (var i = line; i >= 0; i--) {
      final t = lines[i].trim();
      if (t.isEmpty) continue;
      if (_mdHeadingRe.hasMatch(t)) return t;
    }
    return null;
  }

  /// 面包屑重建信号：controller 在文本与选区变化时都会 notify。
  Listenable get mdRevision => _controller;

  /// 文档内全部 ATX 标题（`#`~`######`，跳过代码围栏内部），按行号升序。
  /// 面包屑末段的下拉从这里取；返回原文（含 `#` 前缀），层级单列出来做缩进。
  List<MdHeading> get mdHeadings {
    final text = _controller.text;
    if (text.isEmpty) return const [];
    final lines = text.split('\n');
    final flags = _mdFenceFlagsOf(lines);
    final out = <MdHeading>[];
    for (var i = 0; i < lines.length; i++) {
      // 围栏内部（flag 2）的 `# 注释` 不是标题，跳过。
      if (i < flags.length && flags[i] == 2) continue;
      final trimmed = lines[i].trim();
      final m = _mdHeadingRe.firstMatch(trimmed);
      if (m == null) continue;
      out.add(
        MdHeading(
          line: i,
          level: m.group(2)!.length,
          text: trimmed,
        ),
      );
    }
    return out;
  }
}

/// Markdown 一级标题条目：行号（0 起）、层级（1~6）、标题原文。
class MdHeading {
  const MdHeading({
    required this.line,
    required this.level,
    required this.text,
  });

  final int line;
  final int level;
  final String text;
}

/// 逐行围栏状态：0 普通行、1 围栏分隔符、2 围栏内部（内容按代码色）。
///
/// 行级 spanBuilder 拿不到跨行上下文，这里按整篇文本一次性扫出标记，由
/// pane 在文本变化时失效重算（[CodeEditorPaneState._mdFenceFlags]）。
List<int> _mdFenceFlagsOf(List<String> lines) {
  final flags = List<int>.filled(lines.length, 0);
  String? fence;
  for (var i = 0; i < lines.length; i++) {
    final trimmed = lines[i].trimLeft();
    final match = RegExp(r'^(`{3,}|~{3,})').firstMatch(trimmed);
    if (fence == null) {
      if (match != null) {
        fence = match.group(1)!.substring(0, 1);
        flags[i] = 1;
      }
    } else {
      if (match != null && match.group(1)!.startsWith(fence)) {
        flags[i] = 1;
        fence = null;
      } else {
        flags[i] = 2;
      }
    }
  }
  return flags;
}

final RegExp _mdHeadingRe = RegExp(r'^(\s{0,3})(#{1,6})(\s+)(.*)$');
final RegExp _mdListRe = RegExp(r'^(\s*)([-*+]|\d{1,9}[.)])(\s+)(.*)$');
final RegExp _mdQuoteRe = RegExp(r'^(\s*(?:>\s?)+)(.*)$');
final RegExp _mdHrRe = RegExp(r'^\s{0,3}([-*_])(?:\s*\1){2,}\s*$');
final RegExp _mdTaskRe = RegExp(r'^\[([ xX])\]\s+');

/// 单行 markdown 源码 → 彩色 TextSpan。
TextSpan _mdLineSpan({
  required String text,
  required TextStyle base,
  required _MdPalette pal,
  required int fenceFlag,
}) {
  if (text.isEmpty) return TextSpan(text: text, style: base);

  // 围栏内部整行按代码色（不再做行内解析，代码里的 * _ # 都是字面量）。
  if (fenceFlag == 2) {
    return TextSpan(text: text, style: base.copyWith(color: pal.codeFg));
  }
  if (fenceFlag == 1) {
    return TextSpan(text: text, style: base.copyWith(color: pal.marker));
  }

  if (_mdHrRe.hasMatch(text)) {
    return TextSpan(text: text, style: base.copyWith(color: pal.marker));
  }

  final heading = _mdHeadingRe.firstMatch(text);
  if (heading != null) {
    final headingStyle = base.copyWith(
      color: pal.heading,
      fontWeight: FontWeight.w700,
    );
    return TextSpan(
      style: base,
      children: [
        TextSpan(
          text: heading.group(1)! + heading.group(2)!,
          // Trae 的 `#` 号与标题同色（不是灰色标记），缩进空格保持无色。
          style: base.copyWith(
            color: pal.heading,
            fontWeight: FontWeight.w700,
          ),
        ),
        TextSpan(text: heading.group(3)!, style: headingStyle),
        ..._mdInlineSpans(heading.group(4)!, headingStyle, pal),
      ],
    );
  }

  final quote = _mdQuoteRe.firstMatch(text);
  if (quote != null) {
    final quoteStyle = base.copyWith(color: pal.quote, fontStyle: FontStyle.italic);
    return TextSpan(
      style: base,
      children: [
        TextSpan(text: quote.group(1)!, style: base.copyWith(color: pal.marker)),
        ..._mdInlineSpans(quote.group(2)!, quoteStyle, pal),
      ],
    );
  }

  final list = _mdListRe.firstMatch(text);
  if (list != null) {
    final rest = list.group(4)!;
    final children = <InlineSpan>[
      TextSpan(text: list.group(1)!, style: base),
      TextSpan(
        text: list.group(2)!,
        style: base.copyWith(color: pal.marker, fontWeight: FontWeight.w600),
      ),
      TextSpan(text: list.group(3)!, style: base),
    ];
    final task = _mdTaskRe.firstMatch(rest);
    if (task != null) {
      children
        ..add(
          TextSpan(
            text: '[${task.group(1)}]',
            style: base.copyWith(color: pal.checkbox, fontWeight: FontWeight.w700),
          ),
        )
        ..addAll(_mdInlineSpans(rest.substring(3), base, pal));
    } else {
      children.addAll(_mdInlineSpans(rest, base, pal));
    }
    return TextSpan(style: base, children: children);
  }

  return TextSpan(style: base, children: _mdInlineSpans(text, base, pal));
}

/// 行内词法：反引号代码、双星加粗、单星斜体、双波浪删除线、方括号链接、尖括号裸链接。
///
/// 所有配对都限制在本行内，落单的标记符原样输出（不再出现跨行变斜）。
List<InlineSpan> _mdInlineSpans(String text, TextStyle base, _MdPalette pal) {
  final spans = <InlineSpan>[];
  final buf = StringBuffer();

  void flush() {
    if (buf.isEmpty) return;
    spans.add(TextSpan(text: buf.toString(), style: base));
    buf.clear();
  }

  var i = 0;
  while (i < text.length) {
    final ch = text[i];

    // `code`
    if (ch == '`') {
      var run = 0;
      while (i + run < text.length && text[i + run] == '`') {
        run++;
      }
      final tick = List<String>.filled(run, '`').join();
      final close = text.indexOf(tick, i + run);
      if (close > 0) {
        flush();
        spans.add(TextSpan(text: tick, style: base.copyWith(color: pal.marker)));
        spans.add(
          TextSpan(
            text: text.substring(i + run, close),
            style: base.copyWith(
              color: pal.codeFg,
              backgroundColor: pal.codeBg,
            ),
          ),
        );
        spans.add(TextSpan(text: tick, style: base.copyWith(color: pal.marker)));
        i = close + run;
        continue;
      }
    }

    // **strong** / __strong__
    if (ch == '*' || ch == '_') {
      final double = i + 1 < text.length && text[i + 1] == ch;
      final marker = double ? '$ch$ch' : ch;
      final close = text.indexOf(marker, i + marker.length);
      // 强调内容不能为空、不能以空白开头（CommonMark 口径）
      if (close > i + marker.length &&
          text[i + marker.length] != ' ') {
        flush();
        spans.addAll(
          _mdInlineSpans(
            text.substring(i + marker.length, close),
            double
                ? base.copyWith(
                    fontWeight: FontWeight.w700,
                    color: pal.bold,
                  )
                : base.copyWith(fontStyle: FontStyle.italic),
            pal,
          ),
        );
        i = close + marker.length;
        continue;
      }
    }

    // ~~strike~~
    if (ch == '~' && i + 1 < text.length && text[i + 1] == '~') {
      final close = text.indexOf('~~', i + 2);
      if (close > i + 2) {
        flush();
        spans.add(
          TextSpan(
            text: text.substring(i + 2, close),
            style: base.copyWith(decoration: TextDecoration.lineThrough),
          ),
        );
        i = close + 2;
        continue;
      }
    }

    // [text](url) / ![alt](url)
    if (ch == '[' || (ch == '!' && i + 1 < text.length && text[i + 1] == '[')) {
      final bang = ch == '!';
      final open = bang ? i + 1 : i;
      final closeText = text.indexOf('](', open);
      if (closeText > 0) {
        final closeUrl = text.indexOf(')', closeText + 2);
        if (closeUrl > 0) {
          flush();
          if (bang) {
            buf.write('!');
          }
          spans.add(
            TextSpan(
              text: text.substring(open + 1, closeText),
              style: base.copyWith(
                color: pal.link,
                decoration: TextDecoration.underline,
                decorationColor: pal.link,
              ),
            ),
          );
          spans.add(
            TextSpan(
              text: text.substring(closeText, closeUrl + 1),
              style: base.copyWith(color: pal.marker),
            ),
          );
          i = closeUrl + 1;
          continue;
        }
      }
    }

    // 尖括号裸链接（<url>）
    if (ch == '<') {
      final close = text.indexOf('>', i + 1);
      if (close > i + 1) {
        final inner = text.substring(i + 1, close);
        if (inner.contains('://') || inner.contains('@')) {
          flush();
          spans.add(
            TextSpan(
              text: inner,
              style: base.copyWith(
                color: pal.link,
                decoration: TextDecoration.underline,
                decorationColor: pal.link,
              ),
            ),
          );
          i = close + 1;
          continue;
        }
      }
    }

    buf.write(ch);
    i++;
  }
  flush();
  return spans;
}
