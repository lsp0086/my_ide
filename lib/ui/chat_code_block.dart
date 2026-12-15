import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:markdown/markdown.dart' as md;

import '../theme/app_colors.dart';
import '../theme/theme_controller.dart';
import '../workspace/code_language.dart';
import 'code_highlight.dart';

/// 聊天代码块（参考 TRAE markdown-code-block 工具条）：语言感知语法高亮 +
/// 一键复制。
///
/// 接线方式：给 [MarkdownBody] 的 `builders` 注册 'pre' 自定义构建器，
/// 整体接管围栏/缩进代码块的渲染——builder 在文本节点处先按
/// `_blocks.last.tag` 查 builders 并调 [MarkdownElementBuilder.visitText]，
/// 默认 `formatText`（无语言信息的纯文本）分支即被绕过；行内代码
/// （`code`）不受影响。气泡/流式/悬浮窗三处 MarkdownBody 必须共用
/// [chatCodeBlockBuilders]，否则流式期与完成态的代码块观感割裂。
Map<String, MarkdownElementBuilder> chatCodeBlockBuilders() =>
    <String, MarkdownElementBuilder>{'pre': ChatCodeElementBuilder()};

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
  const ChatCodeBlock({
    super.key,
    required this.code,
    required this.language,
  });

  final String code;
  final CodeLanguage language;

  @override
  State<ChatCodeBlock> createState() => _ChatCodeBlockState();
}

class _ChatCodeBlockState extends State<ChatCodeBlock> {
  bool _copied = false;
  Timer? _copiedTimer;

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

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final language = widget.language;
    final baseStyle = TextStyle(
      color: colors.textPrimary,
      fontSize: 12.5,
      height: 1.5,
      fontFamily: 'Menlo',
    );
    final highlightable = CodeHighlighter.instance
        .isSupportedLanguage(language.id);
    final span = highlightable
        ? CodeHighlighter.instance.highlight(
            source: widget.code,
            language: language,
            theme: ThemeScope.of(context).highlightTheme,
            baseStyle: baseStyle,
          )
        : TextSpan(text: widget.code, style: baseStyle);
    final showLabel = language.id != 'plaintext';
    return Column(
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
              Tooltip(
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
              ),
            ],
          ),
        ),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
          child: SelectableText.rich(span, style: baseStyle),
        ),
      ],
    );
  }
}