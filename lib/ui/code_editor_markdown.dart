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
    required this.markBg,
    required this.html,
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
      // `==高亮==` 的底色（半透明黄，亮暗都压得住正文色）；正文/预览同口径。
      markBg: dark ? const Color(0x33FFD54F) : const Color(0x33FFC107),
      // 内联 HTML / 注释：淡灰，与引用（textMuted）区分开。
      html: dark ? const Color(0xFF9AA4B2) : const Color(0xFF6B7280),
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
  final Color markBg;
  final Color html;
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
    final flags = _mdFenceFlags ??= _mdFenceFlagsOf(<String>[
      for (var i = 0; i < _controller.codeLines.length; i++)
        _controller.codeLines[i].text,
    ]);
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
      out.add(MdHeading(line: i, level: m.group(2)!.length, text: trimmed));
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

/// 围栏分隔行拆分：缩进 + 反引号/波浪串 + 语言标识（含空格，` ```dart `）。
final RegExp _mdFenceRe = RegExp(r'^(\s*)(`{3,}|~{3,})(.*)$');

/// 集合标题下划线：`====`（`----` 归分隔线，与 CommonMark 二义时按线处理）。
final RegExp _mdSetextRe = RegExp(r'^\s{0,3}={2,}\s*$');

/// 表格行：行首行尾都有竖线（允许少量缩进）。
final RegExp _mdTableRowRe = RegExp(r'^\s{0,3}\|.*\|\s*$');

/// 表格分隔行：`|---|:--:|` 这类只有竖线/冒号/短横的行。
final RegExp _mdTableSepRe = RegExp(r'^\s{0,3}\|?\s*:?-{2,}[\s:|\-]*$');

/// 脚注定义 `[^1]: 说明`。
final RegExp _mdFootnoteDefRe = RegExp(r'^(\s*)(\[\^[^\]]+\])(:)(\s*)(.*)$');

/// 引用式链接定义 `[id]: url "title"`。
final RegExp _mdRefDefRe = RegExp(r'^(\s{0,3})(\[[^\]]+\])(:)(\s*)(\S.*)$');

/// 行首内联 HTML 标签或注释。
final RegExp _mdHtmlLineRe = RegExp(r'^\s{0,3}(<!--|<[A-Za-z!/])');

/// 标题行尾闭合井号串（`###`）。
final RegExp _mdHeadingCloseSuffixRe = RegExp(r'\s+#+\s*$');

/// 去掉标题正文尾部的装饰井号（保留中间的空格以外的内容原样）。
String _mdStripHeadingClose(String text) =>
    text.replaceFirst(_mdHeadingCloseSuffixRe, '');

/// 可被反斜杠转义的 ASCII 标点（CommonMark 口径的子集）。
const _kMdPunct = r'\\`*_{}[]()#+-.!~=|>';

/// 测试可见：单行 markdown 源码着色（与编辑器渲染同一入口）。
@visibleForTesting
TextSpan mdLineSpanForTest(String text, IdeColors colors) => _mdLineSpan(
  text: text,
  base: TextStyle(color: colors.textPrimary, fontSize: 13),
  pal: _MdPalette.of(colors),
  fenceFlag: 0,
);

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
    return TextSpan(
      text: text,
      style: base.copyWith(color: pal.codeFg),
    );
  }
  if (fenceFlag == 1) {
    // ```lang：反引号是标记灰，语言标识用代码色（对齐 VS Code/Trae 观感）。
    final m = _mdFenceRe.firstMatch(text);
    if (m == null) {
      return TextSpan(
        text: text,
        style: base.copyWith(color: pal.marker),
      );
    }
    return TextSpan(
      style: base,
      children: [
        TextSpan(
          text: m.group(1)! + m.group(2)!,
          style: base.copyWith(color: pal.marker),
        ),
        if ((m.group(3) ?? '').isNotEmpty)
          TextSpan(
            text: m.group(3)!,
            style: base.copyWith(color: pal.codeFg),
          ),
      ],
    );
  }

  if (_mdHrRe.hasMatch(text)) {
    return TextSpan(
      text: text,
      style: base.copyWith(color: pal.marker),
    );
  }

  // 集合标题下划线（标题正文的下一行 `====`）：与 ATX 标题同色。
  if (_mdSetextRe.hasMatch(text)) {
    return TextSpan(
      text: text,
      style: base.copyWith(color: pal.heading, fontWeight: FontWeight.w700),
    );
  }

  // 脚注定义 `[^1]: 说明`：标签用链接色，说明按行内词法。
  final footnote = _mdFootnoteDefRe.firstMatch(text);
  if (footnote != null) {
    return TextSpan(
      style: base,
      children: [
        TextSpan(text: footnote.group(1)!, style: base),
        TextSpan(
          text: footnote.group(2)!,
          style: base.copyWith(color: pal.link),
        ),
        TextSpan(
          text: footnote.group(3)!,
          style: base.copyWith(color: pal.marker),
        ),
        // group(4) 是冒号后的空白，必须原样输出（此前被吞掉半格）。
        TextSpan(text: footnote.group(4)!, style: base),
        ..._mdInlineSpans(footnote.group(5)!, base, pal),
      ],
    );
  }

  // 引用式链接定义 `[id]: https://… "title"`：标签灰色、URL 链接色。
  final refDef = _mdRefDefRe.firstMatch(text);
  if (refDef != null) {
    return TextSpan(
      style: base,
      children: [
        TextSpan(text: refDef.group(1)!, style: base),
        TextSpan(
          text: refDef.group(2)!,
          style: base.copyWith(color: pal.marker),
        ),
        TextSpan(text: refDef.group(3)!, style: base),
        TextSpan(text: refDef.group(4)!, style: base),
        // group(5) 是 URL 与可选标题：此前整段丢失（源码行少字）。
        TextSpan(
          text: refDef.group(5)!,
          style: base.copyWith(
            color: pal.link,
            decoration: TextDecoration.underline,
            decorationColor: pal.link,
          ),
        ),
      ],
    );
  }

  // 表格：竖线是标记灰，单元格内仍走行内词法（单元格可以有代码/链接）。
  // 分隔行 `|---|:--:|` 整行标记灰，视觉上把表头切开。
  if (_mdTableSepRe.hasMatch(text) && text.contains('|')) {
    return TextSpan(
      text: text,
      style: base.copyWith(color: pal.marker),
    );
  }
  if (_mdTableRowRe.hasMatch(text)) {
    final parts = text.split('|');
    final children = <InlineSpan>[];
    for (var i = 0; i < parts.length; i++) {
      if (i > 0) {
        children.add(
          TextSpan(
            text: '|',
            style: base.copyWith(color: pal.marker),
          ),
        );
      }
      children.addAll(_mdInlineSpans(parts[i], base, pal));
    }
    return TextSpan(style: base, children: children);
  }

  // 行首内联 HTML / 注释：整行淡灰（渲染端会当 HTML 直通或忽略）。
  if (_mdHtmlLineRe.hasMatch(text)) {
    return TextSpan(
      text: text,
      style: base.copyWith(color: pal.html),
    );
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
          style: base.copyWith(color: pal.heading, fontWeight: FontWeight.w700),
        ),
        TextSpan(text: heading.group(3)!, style: headingStyle),
        ..._mdInlineSpans(
          _mdStripHeadingClose(heading.group(4)!),
          headingStyle,
          pal,
        ),
        if (_mdHeadingCloseSuffixRe.firstMatch(heading.group(4)!) != null)
          TextSpan(
            // `# 标题 ###` 结尾的井号只是装饰：灰色，不跟标题变蓝变粗。
            text: _mdHeadingCloseSuffixRe
                .firstMatch(heading.group(4)!)!
                .group(0)!,
            style: base.copyWith(color: pal.marker),
          ),
      ],
    );
  }

  final quote = _mdQuoteRe.firstMatch(text);
  if (quote != null) {
    final quoteStyle = base.copyWith(
      color: pal.quote,
      fontStyle: FontStyle.italic,
    );
    return TextSpan(
      style: base,
      children: [
        TextSpan(
          text: quote.group(1)!,
          style: base.copyWith(color: pal.marker),
        ),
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
            style: base.copyWith(
              color: pal.checkbox,
              fontWeight: FontWeight.w700,
            ),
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

  /// 语法标记（`**`、`==`、`~~`、`[`/`]`/`(`/`)`、尖括号等）一律原样输出，
  /// 只着灰色：源码视图是「纯文本 + 着色」，不吞字符。
  /// 此前加粗/斜体/删除线/高亮/链接把标记整个丢掉——用户输入 `**1111:**`
  /// 看到的是 `1111:`，变成「半渲染」，比纯文本还怪。
  void markerSpan(String s) {
    if (s.isEmpty) return;
    spans.add(
      TextSpan(
        text: s,
        style: base.copyWith(color: pal.marker),
      ),
    );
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
        spans.add(
          TextSpan(
            text: tick,
            style: base.copyWith(color: pal.marker),
          ),
        );
        spans.add(
          TextSpan(
            text: text.substring(i + run, close),
            style: base.copyWith(
              color: pal.codeFg,
              backgroundColor: pal.codeBg,
            ),
          ),
        );
        spans.add(
          TextSpan(
            text: tick,
            style: base.copyWith(color: pal.marker),
          ),
        );
        i = close + run;
        continue;
      }
    }

    // ==highlight==（与预览端 MarkInlineSyntax 同口径：单行内配对，
    // 底色半透明黄，落单的 `==` 原样输出）。
    if (ch == '=' && i + 1 < text.length && text[i + 1] == '=') {
      final close = text.indexOf('==', i + 2);
      if (close > i + 2) {
        flush();
        markerSpan('==');
        spans.add(
          TextSpan(
            text: text.substring(i + 2, close),
            style: base.copyWith(backgroundColor: pal.markBg),
          ),
        );
        markerSpan('==');
        i = close + 2;
        continue;
      }
    }

    // 反斜杠转义：`\*` 等标点原样输出（灰色标记，不参与强调配对）。
    if (ch == '\\' && i + 1 < text.length && _kMdPunct.contains(text[i + 1])) {
      flush();
      spans.add(
        TextSpan(
          text: text.substring(i, i + 2),
          style: base.copyWith(color: pal.marker),
        ),
      );
      i += 2;
      continue;
    }

    // 脚注引用 `[^1]`（定义行由 _mdFootnoteDefRe 处理）。
    if (ch == '[' && i + 1 < text.length && text[i + 1] == '^') {
      final close = text.indexOf(']', i + 2);
      if (close > i + 2 && !text.substring(i + 2, close).contains(' ')) {
        flush();
        spans.add(
          TextSpan(
            text: text.substring(i, close + 1),
            style: base.copyWith(color: pal.link),
          ),
        );
        i = close + 1;
        continue;
      }
    }

    // 裸自动链接（http(s):// 与 www.）到空白或右括号为止。
    if (ch == 'h' || ch == 'w') {
      final rest = text.substring(i);
      final scheme = rest.startsWith('https://')
          ? 'https://'
          : (rest.startsWith('http://')
                ? 'http://'
                : (rest.startsWith('www.') ? 'www.' : null));
      if (scheme != null) {
        var end = i + scheme.length;
        while (end < text.length && !' \t)）]>,、。；;'.contains(text[end])) {
          end++;
        }
        if (end > i + scheme.length) {
          flush();
          spans.add(
            TextSpan(
              text: text.substring(i, end),
              style: base.copyWith(
                color: pal.link,
                decoration: TextDecoration.underline,
                decorationColor: pal.link,
              ),
            ),
          );
          i = end;
          continue;
        }
      }
    }

    // **strong** / __strong__
    if (ch == '*' || ch == '_') {
      final double = i + 1 < text.length && text[i + 1] == ch;
      final marker = double ? '$ch$ch' : ch;
      final close = text.indexOf(marker, i + marker.length);
      // 强调内容不能为空、不能以空白开头（CommonMark 口径）
      if (close > i + marker.length && text[i + marker.length] != ' ') {
        flush();
        final openMarker = marker;
        markerSpan(openMarker);
        spans.addAll(
          _mdInlineSpans(
            text.substring(i + openMarker.length, close),
            double
                ? base.copyWith(fontWeight: FontWeight.w700, color: pal.bold)
                : base.copyWith(fontStyle: FontStyle.italic),
            pal,
          ),
        );
        markerSpan(openMarker);
        i = close + openMarker.length;
        continue;
      }
    }

    // ~~strike~~
    if (ch == '~' && i + 1 < text.length && text[i + 1] == '~') {
      final close = text.indexOf('~~', i + 2);
      if (close > i + 2) {
        flush();
        markerSpan('~~');
        spans.add(
          TextSpan(
            text: text.substring(i + 2, close),
            style: base.copyWith(decoration: TextDecoration.lineThrough),
          ),
        );
        markerSpan('~~');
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
          if (bang) markerSpan('!');
          markerSpan('[');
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
          markerSpan('<');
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
          markerSpan('>');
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
