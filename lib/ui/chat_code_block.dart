import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:markdown/markdown.dart' as md;

import '../theme/app_colors.dart';
import '../theme/theme_controller.dart';
import '../workspace/code_language.dart';
import 'code_highlight.dart';
import 'markdown_skin.dart';

/// 聊天代码块（参考 TRAE markdown-code-block 工具条）：语言感知语法高亮 +
/// 一键复制。
///
/// 接线方式：给 [MarkdownBody] 的 `builders` 注册 'pre' 自定义构建器，
/// 整体接管围栏/缩进代码块的渲染——builder 在文本节点处先按
/// `_blocks.last.tag` 查 builders 并调 [MarkdownElementBuilder.visitText]，
/// 默认 `formatText`（无语言信息的纯文本）分支即被绕过；行内代码
/// （`code`）不受影响。气泡/流式/悬浮窗三处 MarkdownBody 必须共用
/// [chatCodeBlockBuilders]，否则流式期与完成态的代码块观感割裂。
// D3（2026-12-22 轮）：builders Map 提为共享常量——此前每个 MarkdownBody
// 每次 build 新建 Map+builder。ChatCodeElementBuilder 的语言状态只在单次
// 同步构建内消费（markdown 遍历深度优先顺序执行，visitElementBefore 先于
// visitText 且同树内不交错），跨 build/跨实例复用安全。
final Map<String, MarkdownElementBuilder> _kChatCodeBlockBuilders =
    <String, MarkdownElementBuilder>{'pre': ChatCodeElementBuilder()};

Map<String, MarkdownElementBuilder> chatCodeBlockBuilders() =>
    _kChatCodeBlockBuilders;

/// 'pre' 元素构建器：visitElementBefore 解析围栏语言，visitText 构建代码块。
///
/// 每次 build 新建实例；语言状态在同一次同步构建内消费，多个代码块之间
/// 无状态串扰（markdown 遍历是深度优先顺序执行）。
class ChatCodeElementBuilder extends MarkdownElementBuilder {
  CodeLanguage _language = CodeLanguage.plaintext;

  @override
  void visitElementBefore(md.Element element) {
    _language = chatCodeLanguageOf(element);
  }

  @override
  Widget? visitText(md.Text text, TextStyle? preferredStyle) {
    // 围栏代码文本以换行结尾（渲染器补的），与默认 formatText 同口径去掉。
    final code = text.text.replaceAll(RegExp(r'\n$'), '');
    return ChatCodeBlock(code: code, language: _language);
  }
}

/// pre > code[class="language-xxx"] → 语言。见 [chatCodeLanguageFromFence]。
CodeLanguage chatCodeLanguageOf(md.Element pre) {
  String? raw;
  final children = pre.children;
  if (children != null) {
    for (final child in children) {
      if (child is md.Element && child.tag == 'code') {
        raw = child.attributes['class'];
        break;
      }
    }
  }
  return chatCodeLanguageFromFence(raw ?? '');
}

/// 围栏语言串（可带 language- 前缀）→ 语言。
///
/// 常见别名先归一（js/ts/shell 等），再查 re_highlight 语法表；别名命中
/// 与否最终都要过支持检查，未注册语言回落 plaintext（原样渲染不套引擎，
/// 避免 AssertionError）。
CodeLanguage chatCodeLanguageFromFence(String raw) {
  var id = raw.trim().toLowerCase();
  if (id.startsWith('language-')) {
    id = id.substring('language-'.length).trim();
  }
  if (id.isEmpty) return CodeLanguage.plaintext;
  final candidate =
      _fenceAliases[id] ??
      CodeLanguage.fromLanguageId(id) ??
      CodeLanguage(id: id, label: id);
  return CodeHighlighter.instance.isSupportedLanguage(candidate.id)
      ? candidate
      : CodeLanguage.plaintext;
}

/// 常见围栏别名 → 语言（键一律小写、不带 language- 前缀）。
/// 未列出的合法语言 ID（dart/python/go 等）直接按原 ID 命中语法表。
const _fenceAliases = <String, CodeLanguage>{
  'js': CodeLanguage(id: 'javascript', label: 'JavaScript'),
  'mjs': CodeLanguage(id: 'javascript', label: 'JavaScript'),
  'cjs': CodeLanguage(id: 'javascript', label: 'JavaScript'),
  'jsx': CodeLanguage(id: 'javascript', label: 'JSX'),
  'ts': CodeLanguage(id: 'typescript', label: 'TypeScript'),
  'tsx': CodeLanguage(id: 'typescript', label: 'TSX'),
  'node': CodeLanguage(id: 'javascript', label: 'JavaScript'),
  'golang': CodeLanguage(id: 'go', label: 'Go'),
  'rs': CodeLanguage(id: 'rust', label: 'Rust'),
  'c++': CodeLanguage(id: 'cpp', label: 'C++'),
  'cpp': CodeLanguage(id: 'cpp', label: 'C++'),
  'cc': CodeLanguage(id: 'cpp', label: 'C++'),
  'cxx': CodeLanguage(id: 'cpp', label: 'C++'),
  'c-header': CodeLanguage(id: 'c', label: 'C Header'),
  'obj-c': CodeLanguage(id: 'objectivec', label: 'Objective-C'),
  'objc': CodeLanguage(id: 'objectivec', label: 'Objective-C'),
  'objective-c': CodeLanguage(id: 'objectivec', label: 'Objective-C'),
  'csharp': CodeLanguage(id: 'csharp', label: 'C#'),
  'cs': CodeLanguage(id: 'csharp', label: 'C#'),
  'f#': CodeLanguage(id: 'fsharp', label: 'F#'),
  'shell': CodeLanguage(id: 'bash', label: 'Bash'),
  'sh': CodeLanguage(id: 'bash', label: 'Bash'),
  'console': CodeLanguage(id: 'bash', label: 'Bash'),
  'zsh': CodeLanguage(id: 'bash', label: 'Bash'),
  'bat': CodeLanguage(id: 'dos', label: 'Batch'),
  'cmd': CodeLanguage(id: 'dos', label: 'Batch'),
  'dos': CodeLanguage(id: 'dos', label: 'Batch'),
  'ps1': CodeLanguage(id: 'powershell', label: 'PowerShell'),
  'pwsh': CodeLanguage(id: 'powershell', label: 'PowerShell'),
  'yml': CodeLanguage(id: 'yaml', label: 'YAML'),
  'kt': CodeLanguage(id: 'kotlin', label: 'Kotlin'),
  'kts': CodeLanguage(id: 'kotlin', label: 'Kotlin'),
  'html': CodeLanguage(id: 'xml', label: 'HTML'),
  'htm': CodeLanguage(id: 'xml', label: 'HTML'),
  'svg': CodeLanguage(id: 'xml', label: 'SVG'),
  'vue': CodeLanguage(id: 'xml', label: 'Vue'),
  'svelte': CodeLanguage(id: 'xml', label: 'Svelte'),
  'jsonc': CodeLanguage(id: 'json', label: 'JSON'),
  'json5': CodeLanguage(id: 'json', label: 'JSON'),
  'gql': CodeLanguage(id: 'graphql', label: 'GraphQL'),
  'proto': CodeLanguage(id: 'protobuf', label: 'Protobuf'),
  'make': CodeLanguage(id: 'makefile', label: 'Makefile'),
  'md': CodeLanguage(id: 'markdown', label: 'Markdown'),
  'mdx': CodeLanguage(id: 'markdown', label: 'MDX'),
  'postgres': CodeLanguage(id: 'pgsql', label: 'PostgreSQL'),
  'patch': CodeLanguage(id: 'diff', label: 'Patch'),
  'txt': CodeLanguage.plaintext,
  'text': CodeLanguage.plaintext,
  'plain': CodeLanguage.plaintext,
};

/// 聊天内代码块：头部（语言名 + 复制钮）+ 横向滚动高亮正文。
///
/// 外层 'pre' 的 Container 已带 codeblockDecoration（底色/描边/圆角），
/// 本组件只负责内容与自身留白。高亮主题跟随 ThemeScope 的全局高亮风格
/// 设置，与代码编辑器同源。
class ChatCodeBlock extends StatefulWidget {
  const ChatCodeBlock({super.key, required this.code, required this.language});

  final String code;
  final CodeLanguage language;

  @override
  State<ChatCodeBlock> createState() => _ChatCodeBlockState();
}

class _ChatCodeBlockState extends State<ChatCodeBlock> {
  bool _copied = false;
  Timer? _copiedTimer;

  // D2（2026-12-22 轮）：高亮单条记忆——此前每次 build（列表滚动、流式
  // setState 波及可见气泡）都全量重跑 highlight+_enrichLanguageTokens
  //（~50 次子串扫描+正则二次着色），长代码块被反复全量高亮。现按
  // (code, language.id, 高亮风格, 亮暗, baseStyle 色) 记忆 span，未变即
  // 复用；代码变化/主题切换/风格切换自然失效。TextSpan 树不可变，复用安全。
  ({
    String code,
    String langId,
    String styleId,
    bool isDark,
    Color baseColor,
    TextSpan span,
  })?
  _highlightMemo;

  @override
  void dispose() {
    _copiedTimer?.cancel();
    super.dispose();
  }

  Future<void> _copy() async {
    if (widget.code.isEmpty) return;
    // 反馈先行（命令块复制同口径）：剪贴板通道应答时机不定，不挡「已复制」。
    _copiedTimer?.cancel();
    setState(() => _copied = true);
    _copiedTimer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted) setState(() => _copied = false);
    });
    await Clipboard.setData(ClipboardData(text: widget.code));
  }

  Widget _copyButton(IdeColors colors) => Tooltip(
    message: _copied ? '已复制' : '复制代码',
    child: InkWell(
      onTap: _copy,
      borderRadius: BorderRadius.circular(6),
      child: Padding(
        padding: const EdgeInsets.all(5),
        child: Icon(
          _copied ? Icons.check_rounded : Icons.copy_rounded,
          size: 14,
          color: _copied ? colors.statusOk : colors.textMuted,
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final language = widget.language;
    final themeController = ThemeScope.of(context);
    final baseStyle = TextStyle(
      color: colors.textPrimary,
      fontSize: 12.5,
      height: 1.5,
      fontFamily: 'Menlo',
    );
    final highlightable = CodeHighlighter.instance.isSupportedLanguage(
      language.id,
    );
    // D2：高亮单条记忆——(code, language, 风格, 亮暗, baseStyle 色) 全同
    // 即复用 span，未变不重跑引擎+二次着色。
    TextSpan span;
    if (!highlightable) {
      span = TextSpan(text: widget.code, style: baseStyle);
    } else {
      final memo = _highlightMemo;
      if (memo != null &&
          memo.code == widget.code &&
          memo.langId == language.id &&
          memo.styleId == themeController.highlightStyleId &&
          memo.isDark == themeController.isDark &&
          memo.baseColor == colors.textPrimary) {
        span = memo.span;
      } else {
        span = CodeHighlighter.instance.highlight(
          source: widget.code,
          language: language,
          theme: themeController.highlightTheme,
          baseStyle: baseStyle,
        );
        _highlightMemo = (
          code: widget.code,
          langId: language.id,
          styleId: themeController.highlightStyleId,
          isDark: themeController.isDark,
          baseColor: colors.textPrimary,
          span: span,
        );
      }
    }
    final showLabel = language.id != 'plaintext';
    // 单行短代码块（如单个计数 `397`）：不铺头部行、不撑高，代码与复制钮
    // 同行紧凑排列；多行/长内容保持原有头部 + 限高滚动布局。
    // 只压缩「无语言标注」的单行短代码（如模型随口给的计数 `397`）；
    // 有语言标注（```dart 单行）仍保留头部：语言标签是判断代码用途的
    // 关键信息，压掉会让单行围栏看起来像正文行内码。
    final compact =
        language.id == 'plaintext' &&
        widget.code.split('\n').length <= 1 &&
        widget.code.trim().length <= 60;
    if (compact) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(
              child: _codeText(
                context,
                widget.code.trim(),
                TextStyle(
                  color: colors.accent,
                  fontSize: 11.5,
                  height: 1.3,
                  fontFamily: 'Menlo',
                ),
              ),
            ),
            const SizedBox(width: 4),
            _copyButton(colors),
          ],
        ),
      );
    }
    return Container(
      decoration: BoxDecoration(
        color: colors.panelHover,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: colors.border),
      ),
      clipBehavior: Clip.hardEdge,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 6, 0),
              child: Row(
                children: [
                  if (showLabel)
                    Expanded(
                      child: Text(
                        language.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: colors.textMuted,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          fontFamily: 'Menlo',
                        ),
                      ),
                    )
                  else
                    const Spacer(),
                  _copyButton(colors),
                ],
              ),
            ),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
              child: _codeText(context, span, baseStyle, rich: true),
            ),
          ],
        ),
      ),
    );
  }

  /// 代码正文的可选性：外层有 SelectionArea（文件预览）时退化成普通 Text，
  /// 让拖选能跨段落/代码块连续；否则（聊天气泡内）保持自带 SelectableText，
  /// 行为与此前完全一致。
  ///
  /// 为什么必须换掉：SelectionArea 内部嵌 SelectableText 时，拖选一进代码块
  /// 就被后者自己的选区接管，跨块选择在边界处断开——复制出来只剩代码块那一片。
  Widget _codeText(
    BuildContext context,
    Object data,
    TextStyle style, {
    bool rich = false,
  }) {
    final inSelectionArea = SelectionContainer.maybeOf(context) != null;
    if (rich) {
      final span = data as TextSpan;
      return inSelectionArea
          ? Text.rich(span, style: style)
          : SelectableText.rich(span, style: style);
    }
    final text = data as String;
    return inSelectionArea
        ? Text(text, style: style)
        : SelectableText(text, style: style);
  }
}

/// Markdown 只读预览的排版档位。
///
/// 仅文件 / HTML / CSV / 文档预览面的读者切换；聊天气泡 / 流式区 / 悬浮窗
/// 固定 [standard]（见 my_ide_readme/任务清单.md ## 不做项 2026-12-19）。
/// [standard] 与历史固定样式逐值一致，默认观感与既有测试零回归。
enum MarkdownPreviewStyle { compact, standard, reading }

/// 各排版档位的字号 / 间距度量。颜色不在此层——一律走 [IdeColors]，随亮暗切换。
class _MarkdownMetrics {
  const _MarkdownMetrics({
    required this.pFont,
    required this.pHeight,
    required this.h1,
    required this.h2,
    required this.h3,
    required this.h4,
    required this.h5,
    required this.h6,
    required this.codeFont,
    required this.tableFont,
    required this.blockSpacing,
    required this.listIndent,
    required this.cellPadding,
    required this.codeblockPadding,
    required this.quotePadding,
  });

  final double pFont;
  final double pHeight;
  final double h1;
  final double h2;
  final double h3;
  final double h4;
  final double h5;
  final double h6;
  final double codeFont;
  final double tableFont;
  final double blockSpacing;
  final double listIndent;
  final EdgeInsets cellPadding;
  final EdgeInsets codeblockPadding;
  final EdgeInsets quotePadding;

  static _MarkdownMetrics of(MarkdownPreviewStyle preset) {
    return switch (preset) {
      MarkdownPreviewStyle.compact => const _MarkdownMetrics(
        pFont: 12.5,
        pHeight: 1.35,
        h1: 16,
        h2: 14.5,
        h3: 13.5,
        h4: 12.5,
        h5: 12,
        h6: 11.5,
        codeFont: 11.5,
        tableFont: 12,
        blockSpacing: 5,
        listIndent: 18,
        cellPadding: EdgeInsets.fromLTRB(10, 5, 10, 5),
        codeblockPadding: EdgeInsets.all(8),
        quotePadding: EdgeInsets.fromLTRB(8, 4, 6, 4),
      ),
      MarkdownPreviewStyle.reading => const _MarkdownMetrics(
        pFont: 14.5,
        pHeight: 1.7,
        h1: 22,
        h2: 19,
        h3: 16.5,
        h4: 15,
        h5: 14,
        h6: 13.5,
        codeFont: 13,
        tableFont: 13.5,
        blockSpacing: 14,
        listIndent: 28,
        cellPadding: EdgeInsets.fromLTRB(14, 10, 14, 10),
        codeblockPadding: EdgeInsets.all(14),
        quotePadding: EdgeInsets.fromLTRB(14, 10, 10, 10),
      ),
      MarkdownPreviewStyle.standard => const _MarkdownMetrics(
        pFont: 13,
        pHeight: 1.45,
        h1: 18,
        h2: 16,
        h3: 14.5,
        h4: 13.5,
        h5: 13,
        h6: 12.5,
        codeFont: 12,
        tableFont: 12.5,
        blockSpacing: 8,
        listIndent: 24,
        cellPadding: EdgeInsets.fromLTRB(12, 8, 12, 8),
        codeblockPadding: EdgeInsets.all(10),
        quotePadding: EdgeInsets.fromLTRB(10, 6, 8, 6),
      ),
    };
  }
}

/// 聊天气泡 / 流式区 / 悬浮窗与文件预览共用的 Markdown 样式表。
///
/// 从 ide_shell_chat_turn.dart 原私有 `_chatMarkdownStyle` 平移为公开单一
/// 来源：聊天三处 MarkdownBody 与文件 MarkdownEditorPane 必须同口径，否则会
/// 出现气泡与文件预览观感割裂。色值全部取 [IdeColors]，随亮暗主题切换。
///
/// [preset] 仅文件 / 文档只读预览的读者排版切换使用；聊天调用不传，固定
/// [MarkdownPreviewStyle.standard]。
// D3（2026-12-22 轮）：样式表按 (IdeColors 实例, preset) 缓存——此前每个
// MarkdownBody 每次 build 新建完整 MarkdownStyleSheet（~25 个 TextStyle
// copyWith）+ Map，流式期/滚动期反复重建。IdeColors.of 恒返回 dark/light
// 两个规范 const 实例（buildIdeTheme 接线，lib 内无 copyWith 派生），
// 主题切换即换实例、缓存自然失效；Expando 随实例回收无泄漏。
/// 缓存键 = 档位 × 皮肤。两者正交组合有限（3 × 4），Expando 随主题实例回收。
final Expando<Map<String, MarkdownStyleSheet>> _kMarkdownStyleCache =
    Expando<Map<String, MarkdownStyleSheet>>();

/// 聊天 / 文件预览 / 悬浮窗共用的 Markdown 样式表。
///
/// 两个维度：
/// - [preset]：排版档位（字号、行高、间距），聊天固定 standard，预览可切；
/// - [skin]：视觉皮肤（标题配色、表格斑马纹、引用块、分隔线、行内码），
///   全局设置项，聊天与预览跟随同一套，避免两边观感割裂。
MarkdownStyleSheet appMarkdownStyleSheet(
  BuildContext context,
  IdeColors colors, {
  MarkdownPreviewStyle preset = MarkdownPreviewStyle.standard,
  MarkdownSkin skin = MarkdownSkin.trae,
}) {
  final cacheKey = '${preset.name}|${skin.name}';
  final byPreset = _kMarkdownStyleCache[colors];
  final cached = byPreset?[cacheKey];
  if (cached != null) return cached;
  final m = _MarkdownMetrics.of(preset);
  final t = MarkdownSkinTheme.of(skin, colors);
  TextStyle heading(double size, Color color) => TextStyle(
    color: color,
    fontSize: size,
    fontWeight: t.headingWeight,
    letterSpacing: t.headingLetterSpacing,
    height: 1.3,
  );
  final quoteSide = skin == MarkdownSkin.vivid ? 4.0 : 3.0;
  final sheet = MarkdownStyleSheet.fromTheme(Theme.of(context)).copyWith(
    p: TextStyle(
      color: colors.textPrimary,
      fontSize: m.pFont,
      height: m.pHeight,
    ),
    h1: heading(m.h1, t.h1),
    h2: heading(m.h2, t.h2),
    h3: heading(m.h3, t.h3),
    h4: heading(m.h4, t.h4),
    h5: heading(m.h5, colors.textSecondary),
    h6: heading(m.h6, colors.textSecondary),
    strong: TextStyle(color: colors.textPrimary, fontWeight: t.strongWeight),
    em: TextStyle(color: colors.textPrimary, fontStyle: FontStyle.italic),
    code: TextStyle(
      color: t.inlineCodeFg,
      backgroundColor: t.inlineCodeBg,
      fontFamily: 'Menlo',
      fontSize: m.codeFont,
    ),
    // 外层 pre 装饰统一透明：单行短块（如单个计数）不铺底；长代码块由
    // ChatCodeBlock 非紧凑分支在组件内自补底色/描边/圆角，避免全局底把
    // 一个数字也撑成小气泡。
    codeblockDecoration: BoxDecoration(color: Colors.transparent),
    codeblockPadding: EdgeInsets.zero,
    // 引用块：皮肤决定「左侧色条 + 平角」还是「圆角浅色块 + 无条」。
    blockquoteDecoration: BoxDecoration(
      color: t.quoteFill,
      borderRadius: t.quoteRadius,
      border: t.quoteBorder == Colors.transparent
          ? null
          : Border(
              left: BorderSide(color: t.quoteBorder, width: quoteSide),
            ),
    ),
    blockquotePadding: m.quotePadding,
    blockquote: TextStyle(
      color: t.quoteItalic ? colors.textSecondary : colors.textPrimary,
      fontSize: m.pFont,
      fontStyle: t.quoteItalic ? FontStyle.italic : FontStyle.normal,
      height: m.pHeight,
    ),
    listBullet: TextStyle(color: t.listBullet, fontSize: 13),
    a: TextStyle(
      color: t.link,
      decoration: t.linkUnderline
          ? TextDecoration.underline
          : TextDecoration.none,
      decorationColor: t.link.withValues(alpha: 0.6),
    ),
    tableHead: TextStyle(
      color: t.tableHeadFg,
      fontWeight: t.strongWeight,
      fontSize: m.tableFont,
    ),
    tableBody: TextStyle(color: colors.textPrimary, fontSize: m.tableFont),
    // 圆角网格由皮肤在构造 TableBorder 时自带（库会按 borderRadius 裁切）。
    tableBorder: t.tableBorder,
    checkbox: TextStyle(color: colors.accent),
    // GFM 删除线 ~~x~~：默认样式仅 lineThrough 无前景色，补 muted 弱化色。
    del: TextStyle(
      color: colors.textSecondary,
      decoration: TextDecoration.lineThrough,
    ),
    // 分隔线 ---：皮肤决定粗细/颜色（trae 细灰线、vivid 强调色更粗）。
    horizontalRuleDecoration: t.rule,
    // 表头底色 + 斑马纹（只有 github / vivid 给交替行铺色）。
    tableHeadCellsDecoration: BoxDecoration(
      color: t.tableHeadFill,
      borderRadius: t.tableRadius,
    ),
    tableCellsDecoration: t.tableZebraFill == null
        ? null
        : BoxDecoration(color: t.tableZebraFill),
    tableHeadCellsPadding: m.cellPadding + t.tableCellBoost,
    tableCellsPadding: m.cellPadding + t.tableCellBoost,
    // 显式参数化（standard 取 fromTheme 历史默认 8/24），紧凑/阅读随档位变化；
    // blockSpacing 再乘皮肤系数（书卷风段落更松）。
    blockSpacing: m.blockSpacing * t.blockSpacingScale,
    listIndent: m.listIndent,
  );
  // 扩展语法 `==高亮==`：flutter_markdown 的 inline 元素样式只从
  // MarkdownStyleSheet.styles 里按 tag 取，标准样式表没有 `mark` 这一档
  // （类上也没有对应字段），这里直接往它的 styles 表补一条。该表是可变
  // Map、本函数结果又按 colors|preset|skin 缓存，补一次即复用。
  sheet.styles['mark'] = TextStyle(
    color: t.highlightFg,
    backgroundColor: t.highlightBg,
    fontWeight: FontWeight.w600,
  );
  if (byPreset != null) {
    byPreset[cacheKey] = sheet;
  } else {
    _kMarkdownStyleCache[colors] = {cacheKey: sheet};
  }
  return sheet;
}
