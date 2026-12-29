import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:path/path.dart' as p;

import '../ai/csv_markdown.dart';
import '../ai/document_reader.dart';
import '../ai/html_markdown.dart';
import '../ai/system_opener.dart';
import '../theme/app_colors.dart';
import '../version/checkpoint_store.dart';
import '../workspace/workspace_controller.dart';
import 'browser_page_view.dart';
import 'chat_code_block.dart';
import 'markdown_skin.dart';
import 'chat_file_links.dart';
import 'code_editor.dart';
import 'seti_icon_map.dart';
import 'markdown_extensions.dart';
import 'ui_format.dart';

typedef ExternalFileOpener = Future<bool> Function(String path);

class FilePreviewPane extends StatelessWidget {
  const FilePreviewPane({
    super.key,
    required this.tab,
    this.editorKey,
    this.onSaved,
    this.onClose,
    this.externalOpener,
  });

  final OpenEditorTab tab;
  final GlobalKey<CodeEditorPaneState>? editorKey;
  final Future<void> Function(String path)? onSaved;

  /// F11：页面标签页（FileKind.browser）的"关闭该页签"出口，由宿主
  /// （_EditorPanel）接线 WorkspaceController.closeTab。
  final VoidCallback? onClose;

  /// 系统应用打开回调（可注入测试假实现）；不传时调用真实跨平台 opener。
  final ExternalFileOpener? externalOpener;

  ExternalFileOpener get _openExternal => externalOpener ?? openPathInSystemApp;

  @override
  Widget build(BuildContext context) {
    switch (tab.kind) {
      case FileKind.text:
        // Markdown 与 HTML/CSV/TSV：源码编辑 + 可读预览，IndexedStack 保活编辑器。
        if (isMarkdownFilePath(tab.path)) {
          return MarkdownEditorPane(
            path: tab.path,
            editorKey: editorKey,
            onSaved: onSaved,
            externalOpener: _openExternal,
          );
        }
        if (isHtmlFilePath(tab.path)) {
          return HtmlEditorPane(
            path: tab.path,
            editorKey: editorKey,
            onSaved: onSaved,
            externalOpener: _openExternal,
          );
        }
        if (isDelimitedFilePath(tab.path)) {
          return DelimitedEditorPane(
            path: tab.path,
            editorKey: editorKey,
            onSaved: onSaved,
          );
        }
        return CodeEditorPane(key: editorKey, path: tab.path, onSaved: onSaved);
      case FileKind.image:
        return _ImagePreview(path: tab.path);
      case FileKind.svg:
        return _SvgPreview(path: tab.path, editorKey: editorKey);
      case FileKind.document:
        // OOXML/ODF/RTF 抽取只读文本/排版；旧二进制与专有格式由外部打开兜底。
        return _DocumentPreview(path: tab.path, externalOpener: _openExternal);
      case FileKind.browser:
        // Agent 唤起的页面标签页：CDP screencast 渲染，只读观看窗。
        return BrowserPageView(initialUrl: tab.url ?? '', onClose: onClose);
      case FileKind.unsupported:
        return _SmartUnsupportedPreview(
          path: tab.path,
          name: tab.name,
          editorKey: editorKey,
          externalOpener: _openExternal,
        );
    }
  }
}

/// 文本通道内按扩展名识别 Markdown（.md/.markdown，大小写不敏感）。
///
/// 与 agent_tools_git.dart 的 md 口径一致；`.markdown` 未在 _textExtensions
/// 显式列出时也会经 looksLikeTextFile 兜底为 FileKind.text，这里一并覆盖。
bool isMarkdownFilePath(String path) {
  final lower = path.toLowerCase();
  return lower.endsWith('.md') || lower.endsWith('.markdown');
}

bool isHtmlFilePath(String path) {
  final lower = path.toLowerCase();
  return lower.endsWith('.html') || lower.endsWith('.htm');
}

bool isDelimitedFilePath(String path) {
  final lower = path.toLowerCase();
  return lower.endsWith('.csv') || lower.endsWith('.tsv');
}

/// Markdown 文件的「编辑 / 预览」容器。
///
/// 默认代码编辑（与纯文本打开一致），头部切换到只读渲染预览。用
/// [IndexedStack] 同时保活 [CodeEditorPane] 与预览：切换只改 index/Offstage，
/// 不销毁编辑器，未保存改动、滚动位置、撤销栈与焦点都保留，也不走 SVG 预览
/// 那种条件替换导致的编辑器重建 + 草稿侧车恢复路径。
class MarkdownEditorPane extends StatefulWidget {
  const MarkdownEditorPane({
    super.key,
    required this.path,
    this.editorKey,
    this.onSaved,
    this.externalOpener,
  });

  final String path;
  final GlobalKey<CodeEditorPaneState>? editorKey;
  final Future<void> Function(String path)? onSaved;
  final Future<bool> Function(String target)? externalOpener;

  @override
  State<MarkdownEditorPane> createState() => _MarkdownEditorPaneState();
}

enum _MarkdownViewMode { edit, preview }

class _MarkdownEditorPaneState extends State<MarkdownEditorPane> {
  _MarkdownViewMode _mode = _MarkdownViewMode.edit;

  /// 只读预览排版档位（内存态，与编辑/预览模式一致，不跨标签持久化）。
  MarkdownPreviewStyle _style = MarkdownPreviewStyle.standard;

  /// 进入预览瞬间从编辑器抓取的全文（含未保存改动）。编辑器保活，切回编辑再
  /// 进预览会重新抓取；预览期间为只读快照。key/state 不可用时兜底读盘。
  String? _previewText;
  bool _loading = false;
  String? _loadError;

  Future<void> _showPreview() async {
    // 编辑器在 IndexedStack 中非当前页时不响应命中测试，但焦点可能仍在编辑
    // 器上；切入预览先移交焦点，避免隐藏编辑器继续吃键盘输入。
    FocusManager.instance.primaryFocus?.unfocus();
    final live = widget.editorKey?.currentState?.currentText;
    if (live != null) {
      if (!mounted) return;
      setState(() {
        _previewText = live;
        _loadError = null;
        _mode = _MarkdownViewMode.preview;
      });
      return;
    }
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      // C2（2026-12-22）：兜底读盘门禁——live 窗口文本主路径有界，editorKey
      // 不可用时的整读兜底此前无上限（csv_markdown 注释声称的 UI 上限实为
      // 编辑器窗口化隐式约束）。同 _DocumentPreview 8MB 口径，超限提示
      // 切编辑视图（编辑器大文件窗口化可开）。
      final f = File(widget.path);
      if (await f.length() > 8 * 1024 * 1024) {
        if (!mounted) return;
        setState(() {
          _loading = false;
          _loadError = '文件超过 8MB，暂不支持整页预览，请切到「编辑」视图查看';
        });
        return;
      }
      // 有界读（单 openRead 句柄内判大+读）消除预检后裸 readAsString 的
      // TOCTOU 窗口；null 按既有超限提示分支。
      final bounded = await CheckpointStore.readFileBounded(f, 8 * 1024 * 1024);
      if (bounded == null) {
        if (!mounted) return;
        setState(() {
          _loading = false;
          _loadError = '文件超过 8MB，暂不支持整页预览，请切到「编辑」视图查看';
        });
        return;
      }
      final content = utf8.decode(bounded);
      if (!mounted) return;
      setState(() {
        _previewText = content;
        _loading = false;
        _mode = _MarkdownViewMode.preview;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = '$e';
      });
    }
  }

  void _showEdit() {
    setState(() => _mode = _MarkdownViewMode.edit);
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Trae 口径：头部只有一条 30px 面包屑行——左边 `目录 › 文件 › 当前
        // 标题`，右边「预览 | Markdown」文本分段（选中项带浅底片）。原
        // 「MARKDOWN」大写标签 + 带边框的胶囊分段已按截图移除。
        Container(
          height: 30,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: colors.panelElevated,
            border: Border(bottom: BorderSide(color: colors.border)),
          ),
          child: Row(
            children: [
              Expanded(
                child: _MarkdownBreadcrumb(
                  path: widget.path,
                  editorKey: widget.editorKey,
                  // 预览态里编辑器是只读快照页，直接跳光标看不见效果：
                  // 先切回 Markdown 源再定位（与「点章节看源码」的直觉一致）。
                  onJumpToLine: (line) {
                    if (_mode == _MarkdownViewMode.preview) {
                      _showEdit();
                    }
                    widget.editorKey?.currentState?.jumpToHeadingLine(line);
                  },
                ),
              ),
              const SizedBox(width: 8),
              _MarkdownModeToggle(
                mode: _mode,
                onEdit: _showEdit,
                onPreview: _showPreview,
              ),
              if (_mode == _MarkdownViewMode.preview) ...[
                const SizedBox(width: 4),
                MarkdownStyleMenuButton(
                  style: _style,
                  onChanged: (s) => setState(() => _style = s),
                ),
              ],
            ],
          ),
        ),
        Expanded(
          child: IndexedStack(
            index: _mode == _MarkdownViewMode.edit ? 0 : 1,
            children: [
              CodeEditorPane(
                key: widget.editorKey,
                path: widget.path,
                onSaved: widget.onSaved,
              ),
              if (_loading)
                const Center(
                  child: SizedBox(
                    width: 26,
                    height: 26,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                )
              else if (_loadError != null)
                _Message(
                  icon: Icons.error_outline_rounded,
                  title: '预览读取失败',
                  detail: _loadError!,
                )
              else
                MarkdownPreviewView(
                  content: _previewText ?? '',
                  sourcePath: widget.path,
                  externalOpener: widget.externalOpener,
                  preset: _style,
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _MarkdownModeToggle extends StatelessWidget {
  const _MarkdownModeToggle({
    required this.mode,
    required this.onEdit,
    required this.onPreview,
  });

  final _MarkdownViewMode mode;
  final VoidCallback onEdit;
  final VoidCallback onPreview;

  @override
  Widget build(BuildContext context) {
    // Trae 的头部没有外框胶囊，只有两个并排的文本项，选中项带 6px 圆角
    // 浅底；标签用「预览 / Markdown」，与 Trae 截图逐字一致。
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _MdModeTab(
          label: '预览',
          selected: mode == _MarkdownViewMode.preview,
          onTap: onPreview,
        ),
        const SizedBox(width: 2),
        _MdModeTab(
          label: 'Markdown',
          selected: mode == _MarkdownViewMode.edit,
          onTap: onEdit,
        ),
      ],
    );
  }
}

class _MdModeTab extends StatefulWidget {
  const _MdModeTab({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_MdModeTab> createState() => _MdModeTabState();
}

class _MdModeTabState extends State<_MdModeTab> {
  bool _hover = false;
  bool _focused = false;
  final FocusNode _focusNode = FocusNode(debugLabel: 'md-mode-tab');

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    // a11y 口径与 _PreviewModeChip 一致：button/selected 语义 + Enter/Space
    // 激活，键盘与 VoiceOver 用户也能切换预览/源码。
    return Semantics(
      button: true,
      selected: widget.selected,
      child: FocusableActionDetector(
        focusNode: _focusNode,
        mouseCursor: SystemMouseCursors.click,
        onShowHoverHighlight: (v) {
          if (_hover != v) setState(() => _hover = v);
        },
        onShowFocusHighlight: (v) {
          if (_focused != v) setState(() => _focused = v);
        },
        shortcuts: {
          LogicalKeySet(LogicalKeyboardKey.enter): const ActivateIntent(),
          LogicalKeySet(LogicalKeyboardKey.space): const ActivateIntent(),
        },
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              widget.onTap();
              return null;
            },
          ),
        },
        child: GestureDetector(
          onTap: widget.onTap,
          child: Container(
            height: 22,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: widget.selected
                  ? colors.panelHover
                  : _hover
                  ? colors.panelHover.withValues(alpha: 0.55)
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: _focused ? colors.borderStrong : Colors.transparent,
              ),
            ),
            child: Text(
              widget.label,
              style: TextStyle(
                fontSize: 12.5,
                color: widget.selected ? colors.textPrimary : colors.textMuted,
                fontWeight: widget.selected ? FontWeight.w500 : FontWeight.w400,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 头部面包屑：`目录 › 文件名 › 当前标题`（Trae 口径）。
///
/// 标题段跟光标走（光标所在小节最近的上方标题），由编辑器 controller 的
/// 变更通知驱动重建；文件未含标题时该段省略。
class _MarkdownBreadcrumb extends StatelessWidget {
  const _MarkdownBreadcrumb({
    required this.path,
    this.editorKey,
    this.onJumpToLine,
  });

  final String path;
  final GlobalKey<CodeEditorPaneState>? editorKey;

  /// 章节跳转回调（行号 0 起）；为空时末段只做展示、不可点。
  final ValueChanged<int>? onJumpToLine;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final root = WorkspaceScope.maybeOf(context)?.rootPath;
    final rel = root == null || root.isEmpty
        ? p.basename(path)
        : p.relative(path, from: root);
    final segments = p.split(rel).where((s) => s.isNotEmpty).toList();
    final pane = editorKey?.currentState;

    // 章节段此前是纯 Text——点了没有任何反应，长文档里想跳到某一节只能滚。
    // 现改成下拉：列出全文 ATX 标题（按层级缩进、当前节高亮），选中即跳行。
    final headings = pane?.mdHeadings ?? const <MdHeading>[];
    final current = pane?.mdHeadingAtCursor;

    Widget headingText() {
      if (current == null || current.isEmpty) return const SizedBox.shrink();
      final label = Text(
        current,
        maxLines: 1,
        softWrap: false,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 12.5,
          color: colors.textSecondary,
          fontFamily: 'Menlo',
        ),
      );
      if (headings.isEmpty || onJumpToLine == null) {
        return Flexible(child: label);
      }
      return Flexible(
        child: PopupMenuButton<int>(
          tooltip: '跳转到章节',
          position: PopupMenuPosition.under,
          padding: EdgeInsets.zero,
          onSelected: onJumpToLine,
          itemBuilder: (context) => [
            for (final h in headings)
              PopupMenuItem<int>(
                value: h.line,
                height: 32,
                child: Row(
                  children: [
                    // 层级缩进：H1 贴左、每深一级缩进 10px。
                    SizedBox(width: 10.0 * (h.level - 1).clamp(0, 5)),
                    Flexible(
                      child: Text(
                        h.text,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontFamily: 'Menlo',
                          color: h.text == current
                              ? colors.accent
                              : colors.textSecondary,
                          fontWeight: h.text == current
                              ? FontWeight.w600
                              : FontWeight.w400,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(child: label),
              Icon(
                Icons.arrow_drop_down_rounded,
                size: 16,
                color: colors.textMuted,
              ),
            ],
          ),
        ),
      );
    }

    final crumbs = <Widget>[];
    for (var i = 0; i < segments.length; i++) {
      if (i > 0) {
        crumbs.add(
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Text(
              '›',
              style: TextStyle(fontSize: 12, color: colors.textMuted),
            ),
          ),
        );
      }
      final last = i == segments.length - 1;
      if (last) {
        // Trae 的面包屑在文件名前挂一枚文件类型图标（md 等），与资源管理器
        // 同一套 Seti 字形。
        final glyph = setiGlyphFor(segments[i]);
        if (glyph != null) {
          final dark = colors.canvas.computeLuminance() < 0.4;
          crumbs.add(
            Padding(
              padding: const EdgeInsets.only(right: 4),
              child: Text(
                String.fromCharCode(glyph.code),
                style: TextStyle(
                  fontFamily: 'Seti',
                  fontSize: 13,
                  height: 1.0,
                  color: Color(dark ? glyph.darkColor : glyph.lightColor),
                ),
              ),
            ),
          );
        }
      }
      crumbs.add(
        Flexible(
          child: Text(
            segments[i],
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12.5,
              color: last ? colors.textSecondary : colors.textMuted,
              fontFamily: last ? 'Menlo' : null,
            ),
          ),
        ),
      );
    }

    final row = Row(
      children: [
        ...crumbs,
        if (pane != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Text(
              '›',
              style: TextStyle(fontSize: 12, color: colors.textMuted),
            ),
          ),
        if (pane != null) headingText(),
      ],
    );

    if (pane == null) return row;
    return ListenableBuilder(
      listenable: pane.mdRevision,
      builder: (_, _) => row,
    );
  }
}

/// Markdown 只读渲染预览：复用聊天 MarkdownBody 的代码块构建器、链接分流与
/// 共享样式；外层 SingleChildScrollView 提供长文滚动，内容可选择复制。
///
/// [sourcePath] 为当前预览稿对应的磁盘文件（md/HTML/文档抽取稿均传原文件路径）：
/// 相对图片经 imageDirectory 解析为本地文件，相对链接相对其所在目录打开。
/// [externalOpener] 可注入系统打开回调（测试用假实现），不传走真实跨平台 opener。
class MarkdownPreviewView extends StatelessWidget {
  const MarkdownPreviewView({
    super.key,
    required this.content,
    this.sourcePath,
    this.externalOpener,
    this.preset = MarkdownPreviewStyle.standard,
  });

  final String content;
  final String? sourcePath;
  final Future<bool> Function(String target)? externalOpener;

  /// 排版档位（紧凑/标准/阅读）。默认标准档，聊天外的直接调用零变化。
  final MarkdownPreviewStyle preset;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    // flutter_markdown 默认图片构建器把 imageDirectory 与相对 src 直接字符串拼接，
    // 这里保证目录以分隔符结尾；根目录（dirname('/a.md')='/'）不补成双斜杠。
    final sp = sourcePath;
    String? imageDirectory;
    if (sp != null && sp.isNotEmpty) {
      final dir = p.dirname(sp);
      imageDirectory = dir.endsWith(p.separator) ? dir : '$dir${p.separator}';
    }
    // 可选性交给外层 SelectionArea：MarkdownBody(selectable: true) 会把每个
    // 段落/列表/标题各自渲染成独立 SelectableText，彼此不共享选区——用户
    // 跨段拖选时只有起点那段被选中，粘出来"不是所选的那一片"（实测复制
    // 错位）。SelectionArea 支持跨块连续选择，且能整体复制。
    Widget markdown = MarkdownBody(
      data: content.isEmpty ? ' ' : content,
      selectable: false,
      softLineBreak: true,
      styleSheet: appMarkdownStyleSheet(
        context,
        colors,
        preset: preset,
        skin: currentMarkdownSkin(),
      ),
      builders: appMarkdownBuilders(context, colors),
      inlineSyntaxes: appInlineSyntaxes(),
      imageDirectory: imageDirectory,
      onTapLink: (_, href, _) async {
        if (sp != null && sp.isNotEmpty) {
          await handlePreviewLinkTap(
            context,
            href,
            sourcePath: sp,
            externalOpener: externalOpener,
          );
        } else {
          openChatFileLink(context, href);
        }
      },
    );
    // 跨块选择容器要包在限宽之外：SelectionArea 内所有 Text 共享一个选区，
    // 拖选可从段落第一行一路拖到代码块末行。
    markdown = SelectionArea(child: markdown);
    // 阅读档：限宽居中长文列，避免超宽屏单行过长难读；紧凑/标准保持满宽。
    if (preset == MarkdownPreviewStyle.reading) {
      markdown = Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: markdown,
        ),
      );
    }
    return Container(
      color: colors.panelElevated,
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: markdown,
      ),
    );
  }
}

/// 预览头部的 Markdown 排版档位菜单（紧凑 / 标准 / 阅读）。
///
/// 仅文件 / HTML / CSV / 文档只读预览态由各自头部挂载；聊天气泡不接档位
/// （见 my_ide_readme/任务清单.md ## 不做项 2026-12-19）。
class MarkdownStyleMenuButton extends StatelessWidget {
  const MarkdownStyleMenuButton({
    super.key,
    required this.style,
    required this.onChanged,
  });

  final MarkdownPreviewStyle style;
  final ValueChanged<MarkdownPreviewStyle> onChanged;

  static String labelOf(MarkdownPreviewStyle s) => switch (s) {
    MarkdownPreviewStyle.compact => '紧凑',
    MarkdownPreviewStyle.standard => '标准',
    MarkdownPreviewStyle.reading => '阅读',
  };

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return PopupMenuButton<MarkdownPreviewStyle>(
      tooltip: '排版风格',
      initialValue: style,
      onSelected: onChanged,
      icon: Icon(Icons.text_format_rounded, size: 16, color: colors.textMuted),
      iconSize: 16,
      padding: EdgeInsets.zero,
      itemBuilder: (context) => [
        for (final s in MarkdownPreviewStyle.values)
          PopupMenuItem<MarkdownPreviewStyle>(
            value: s,
            child: Row(
              children: [
                SizedBox(
                  width: 20,
                  child: s == style
                      ? Icon(
                          Icons.check_rounded,
                          size: 15,
                          color: colors.accent,
                        )
                      : null,
                ),
                Text(
                  labelOf(s),
                  style: TextStyle(
                    color: s == style
                        ? colors.textPrimary
                        : colors.textSecondary,
                    fontSize: 12.5,
                    fontWeight: s == style ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

/// HTML 源码编辑 / 常见标签渲染预览。脚本与 CSS 不执行；复杂网页用外部浏览器。
class HtmlEditorPane extends StatelessWidget {
  const HtmlEditorPane({
    super.key,
    required this.path,
    this.editorKey,
    this.onSaved,
    required this.externalOpener,
  });

  final String path;
  final GlobalKey<CodeEditorPaneState>? editorKey;
  final Future<void> Function(String path)? onSaved;
  final ExternalFileOpener externalOpener;

  @override
  Widget build(BuildContext context) => _SourcePreviewPane(
    path: path,
    label: 'HTML',
    editorKey: editorKey,
    onSaved: onSaved,
    toMarkdown: htmlToMarkdown,
    externalOpener: externalOpener,
  );
}

/// CSV/TSV 源码编辑 / 只读 Markdown 表格预览。
class DelimitedEditorPane extends StatelessWidget {
  const DelimitedEditorPane({
    super.key,
    required this.path,
    this.editorKey,
    this.onSaved,
  });

  final String path;
  final GlobalKey<CodeEditorPaneState>? editorKey;
  final Future<void> Function(String path)? onSaved;

  @override
  Widget build(BuildContext context) => _SourcePreviewPane(
    path: path,
    label: path.toLowerCase().endsWith('.tsv') ? 'TSV' : 'CSV',
    editorKey: editorKey,
    onSaved: onSaved,
    toMarkdown: (source) => delimitedTextToMarkdown(
      source,
      delimiter: path.toLowerCase().endsWith('.tsv') ? '\t' : ',',
    ),
  );
}

enum _SourcePreviewMode { edit, preview }

class _SourcePreviewPane extends StatefulWidget {
  const _SourcePreviewPane({
    required this.path,
    required this.label,
    required this.toMarkdown,
    this.editorKey,
    this.onSaved,
    this.externalOpener,
  });

  final String path;
  final String label;
  final String Function(String source) toMarkdown;
  final GlobalKey<CodeEditorPaneState>? editorKey;
  final Future<void> Function(String path)? onSaved;
  final ExternalFileOpener? externalOpener;

  @override
  State<_SourcePreviewPane> createState() => _SourcePreviewPaneState();
}

class _SourcePreviewPaneState extends State<_SourcePreviewPane> {
  _SourcePreviewMode _mode = _SourcePreviewMode.edit;
  MarkdownPreviewStyle _style = MarkdownPreviewStyle.standard;
  String? _preview;
  String? _error;

  Future<void> _showPreview() async {
    FocusManager.instance.primaryFocus?.unfocus();
    final live = widget.editorKey?.currentState?.currentText;
    try {
      // C2（2026-12-22）：HTML/CSV/TSV 兜底读盘同口径 8MB 门禁——live
      // 窗口文本主路径有界，editorKey 不可用时的整读兜底此前无上限。
      String source;
      if (live != null) {
        source = live;
      } else {
        final f = File(widget.path);
        if (await f.length() > 8 * 1024 * 1024) {
          if (!mounted) return;
          setState(() {
            _error = '文件超过 8MB，暂不支持整页预览，请切到「编辑」视图查看';
            _mode = _SourcePreviewMode.preview;
          });
          return;
        }
        // 有界读（单 openRead 句柄内判大+读）消除预检后裸 readAsString 的
        // TOCTOU 窗口；null 按既有超限提示分支。
        final bounded = await CheckpointStore.readFileBounded(
          f,
          8 * 1024 * 1024,
        );
        if (bounded == null) {
          if (!mounted) return;
          setState(() {
            _error = '文件超过 8MB，暂不支持整页预览，请切到「编辑」视图查看';
            _mode = _SourcePreviewMode.preview;
          });
          return;
        }
        source = utf8.decode(bounded);
      }
      final markdown = widget.toMarkdown(source);
      if (!mounted) return;
      setState(() {
        _preview = markdown;
        _error = null;
        _mode = _SourcePreviewMode.preview;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _mode = _SourcePreviewMode.preview;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          height: 44,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: colors.panel,
            border: Border(bottom: BorderSide(color: colors.border)),
          ),
          child: Row(
            children: [
              Text(
                widget.label,
                style: TextStyle(
                  color: colors.textMuted,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const Spacer(),
              _MarkdownModeToggle(
                mode: _mode == _SourcePreviewMode.edit
                    ? _MarkdownViewMode.edit
                    : _MarkdownViewMode.preview,
                onEdit: () => setState(() => _mode = _SourcePreviewMode.edit),
                onPreview: _showPreview,
              ),
              if (_mode == _SourcePreviewMode.preview) ...[
                const SizedBox(width: 6),
                MarkdownStyleMenuButton(
                  style: _style,
                  onChanged: (s) => setState(() => _style = s),
                ),
              ],
              if (widget.externalOpener != null) ...[
                const SizedBox(width: 6),
                _ExternalOpenButton(
                  path: widget.path,
                  opener: widget.externalOpener!,
                ),
              ],
            ],
          ),
        ),
        Expanded(
          child: IndexedStack(
            index: _mode == _SourcePreviewMode.edit ? 0 : 1,
            children: [
              CodeEditorPane(
                key: widget.editorKey,
                path: widget.path,
                onSaved: widget.onSaved,
              ),
              if (_error != null)
                _Message(
                  icon: Icons.error_outline_rounded,
                  title: '预览转换失败',
                  detail: _error!,
                )
              else
                MarkdownPreviewView(
                  content: _preview ?? '',
                  sourcePath: widget.path,
                  externalOpener: widget.externalOpener,
                  preset: _style,
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _ExternalOpenButton extends StatelessWidget {
  const _ExternalOpenButton({required this.path, required this.opener});

  final String path;
  final ExternalFileOpener opener;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: '在系统应用中打开',
    visualDensity: VisualDensity.compact,
    onPressed: () => _openExternally(context, path, opener),
    icon: const Icon(
      Icons.open_in_new_rounded,
      size: 16,
      semanticLabel: '在系统应用中打开',
    ),
  );
}

Future<void> _openExternally(
  BuildContext context,
  String path,
  ExternalFileOpener opener,
) async {
  final opened = await opener(path);
  if (!context.mounted) return;
  ScaffoldMessenger.maybeOf(context)?.showSnackBar(
    SnackBar(
      content: Text(opened ? '已交由系统应用打开' : '无法启动系统应用，请检查文件关联'),
      duration: const Duration(seconds: 2),
    ),
  );
}

/// C1（2026-12-22）：图片/SVG 预览读盘门禁——cacheWidth 只限解码输出位图
/// 尺寸、SvgPicture.file 整文件解析，均不限读入字节；数百 MB 伪装图片仍会
/// 全量读入（同族缺陷：聊天附件/剪贴板/文档预览均已修）。64MB 上限，
/// 超限给明确提示 + 「在系统应用中打开」兜底。stat 失败按未超限处理
/// （后续 Image/SVG 自带 errorBuilder）。
const int _previewMaxImageBytes = 64 * 1024 * 1024;

bool _previewFileTooLarge(String path) {
  try {
    return File(path).lengthSync() > _previewMaxImageBytes;
  } catch (_) {
    return false;
  }
}

/// C1 兜底出口：图片/SVG 超限提示里的「在系统应用中打开」（与
/// FilePreviewPane._openExternal 同一真实 opener）。
Future<bool> _openExternalDefault(String path) => openPathInSystemApp(path);

class _ImagePreview extends StatelessWidget {
  const _ImagePreview({required this.path});

  final String path;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    if (_previewFileTooLarge(path)) {
      return Container(
        color: colors.panelElevated,
        alignment: Alignment.center,
        child: _Message(
          icon: Icons.image_not_supported_outlined,
          title: '图片过大，暂不支持预览',
          detail:
              '文件超过 ${_previewMaxImageBytes ~/ (1024 * 1024)}MB，'
              '可切到系统应用查看',
          action: _ExternalOpenButton(path: path, opener: _openExternalDefault),
        ),
      );
    }
    return Container(
      color: colors.panelElevated,
      alignment: Alignment.center,
      padding: const EdgeInsets.all(24),
      // E15：用 pane 实际宽度而非窗口宽度——此前 MediaQuery.sizeOf 取的是
      // 整个窗口（含侧栏/聊天区），预览面板比窗口窄得多，cacheWidth 按窗口
      // 宽算会放大 2~3 倍解码；LayoutBuilder 拿到的才是本 pane 的可用宽。
      child: LayoutBuilder(
        builder: (context, constraints) {
          final paneWidth = constraints.maxWidth.isFinite
              ? constraints.maxWidth
              : MediaQuery.sizeOf(context).width;
          return InteractiveViewer(
            minScale: 0.4,
            maxScale: 8,
            child: Image.file(
              File(path),
              fit: BoxFit.contain,
              // R-PREVIEW-CACHE：按 pane 宽×DPR 限解码——数十 MP 大图全尺寸
              // 解码内存峰值高；缩放交互由 InteractiveViewer 在已解码位图上
              // 完成（pane 宽×DPR 已覆盖 1:1 像素，再放大只是插值）。
              cacheWidth:
                  ((paneWidth * MediaQuery.devicePixelRatioOf(context)).round())
                      .clamp(1, 4096),
              errorBuilder: (context, error, stackTrace) {
                return _Message(
                  icon: Icons.broken_image_rounded,
                  title: '图片加载失败',
                  detail: '$error',
                );
              },
            ),
          );
        },
      ),
    );
  }
}

enum _SvgViewMode { preview, source }

class _SvgPreview extends StatefulWidget {
  const _SvgPreview({required this.path, this.editorKey});

  final String path;
  final GlobalKey<CodeEditorPaneState>? editorKey;

  @override
  State<_SvgPreview> createState() => _SvgPreviewState();
}

class _SvgPreviewState extends State<_SvgPreview> {
  _SvgViewMode _mode = _SvgViewMode.preview;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          height: 44,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: colors.panel,
            border: Border(bottom: BorderSide(color: colors.border)),
          ),
          child: Row(
            children: [
              Text(
                'SVG',
                style: TextStyle(
                  color: colors.textMuted,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const Spacer(),
              _SvgModeToggle(
                mode: _mode,
                onChanged: (mode) => setState(() => _mode = mode),
              ),
            ],
          ),
        ),
        Expanded(
          child: _mode == _SvgViewMode.preview
              // C1（2026-12-22）：超大 SVG 门禁——超限不整文件解析，
              // 给提示 + 系统应用打开兜底；「代码」视图仍可用。
              ? (_previewFileTooLarge(widget.path)
                    ? _Message(
                        icon: Icons.image_not_supported_outlined,
                        title: 'SVG 过大，暂不支持预览',
                        detail:
                            '文件超过 ${_previewMaxImageBytes ~/ (1024 * 1024)}MB，'
                            '可切到「代码」视图或系统应用查看',
                        action: _ExternalOpenButton(
                          path: widget.path,
                          opener: _openExternalDefault,
                        ),
                      )
                    : _SvgCanvas(path: widget.path))
              : CodeEditorPane(key: widget.editorKey, path: widget.path),
        ),
      ],
    );
  }
}

class _SvgModeToggle extends StatelessWidget {
  const _SvgModeToggle({required this.mode, required this.onChanged});

  final _SvgViewMode mode;
  final ValueChanged<_SvgViewMode> onChanged;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Container(
      height: 28,
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: colors.panelHover,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: colors.border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _PreviewModeChip(
            label: '预览',
            selected: mode == _SvgViewMode.preview,
            onTap: () => onChanged(_SvgViewMode.preview),
          ),
          _PreviewModeChip(
            label: '代码',
            selected: mode == _SvgViewMode.source,
            onTap: () => onChanged(_SvgViewMode.source),
          ),
        ],
      ),
    );
  }
}

class _PreviewModeChip extends StatefulWidget {
  const _PreviewModeChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_PreviewModeChip> createState() => _PreviewModeChipState();
}

class _PreviewModeChipState extends State<_PreviewModeChip> {
  bool _hover = false;
  bool _focused = false;
  final FocusNode _focusNode = FocusNode(debugLabel: 'PreviewModeChip');

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    // U5.6：hover 反馈；同时暴露 button/selected 语义与键盘激活，键盘和
    // VoiceOver 用户可切换编辑/预览，不再只能鼠标点击。
    return Semantics(
      button: true,
      selected: widget.selected,
      child: FocusableActionDetector(
        focusNode: _focusNode,
        mouseCursor: SystemMouseCursors.click,
        onShowHoverHighlight: (v) {
          if (_hover != v) setState(() => _hover = v);
        },
        onShowFocusHighlight: (v) {
          if (_focused != v) setState(() => _focused = v);
        },
        shortcuts: {
          LogicalKeySet(LogicalKeyboardKey.enter): const ActivateIntent(),
          LogicalKeySet(LogicalKeyboardKey.space): const ActivateIntent(),
        },
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              widget.onTap();
              return null;
            },
          ),
        },
        child: GestureDetector(
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            padding: const EdgeInsets.symmetric(horizontal: 10),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: widget.selected
                  ? colors.panelElevated
                  : _hover
                  ? colors.panelHover
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: widget.selected || _focused
                    ? colors.borderStrong
                    : Colors.transparent,
              ),
            ),
            child: Text(
              widget.label,
              style: TextStyle(
                color: widget.selected ? colors.textPrimary : colors.textMuted,
                fontSize: 12,
                fontWeight: widget.selected ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SvgCanvas extends StatelessWidget {
  const _SvgCanvas({required this.path});

  final String path;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Container(
      color: colors.panelElevated,
      alignment: Alignment.center,
      padding: const EdgeInsets.all(24),
      child: InteractiveViewer(
        minScale: 0.4,
        maxScale: 8,
        child: SvgPicture.file(
          File(path),
          fit: BoxFit.contain,
          placeholderBuilder: (context) {
            return const SizedBox(
              width: 28,
              height: 28,
              child: CircularProgressIndicator(strokeWidth: 2),
            );
          },
          // E4：坏 SVG（标签残缺/非 SVG 内容）此前无 errorBuilder，
          // flutter_svg 内部异常直接冒泡成红屏；复用 _Message 给明确提示，
          // 用户可切到"代码"视图手工修。
          errorBuilder: (context, error, stackTrace) {
            return _Message(
              icon: Icons.broken_image_rounded,
              title: 'SVG 解析失败',
              detail: '$error\n可切到「代码」视图查看原文',
            );
          },
        ),
      ),
    );
  }
}

class _DocPreviewData {
  _DocPreviewData({this.doc, this.error});
  final DocumentText? doc;
  final String? error;
}

enum _DocumentViewMode { layout, text }

/// 文档只读预览：支持时可切「排版 / 文本」；不能抽取的格式保留系统应用出口。
class _DocumentPreview extends StatefulWidget {
  const _DocumentPreview({required this.path, required this.externalOpener});

  final String path;
  final ExternalFileOpener externalOpener;

  @override
  State<_DocumentPreview> createState() => _DocumentPreviewState();
}

class _DocumentPreviewState extends State<_DocumentPreview> {
  /// 预览读盘上限：与 read_file 文档通道同口径 8MB，避免一次性读入超大文件。
  static const _cap = 8 * 1024 * 1024;

  late Future<_DocPreviewData> _future;
  _DocumentViewMode _mode = _DocumentViewMode.layout;
  MarkdownPreviewStyle _style = MarkdownPreviewStyle.standard;

  @override
  void initState() {
    super.initState();
    _future = _load();
  }

  @override
  void didUpdateWidget(covariant _DocumentPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path) _future = _load();
  }

  Future<_DocPreviewData> _load() async {
    try {
      final file = File(widget.path);
      if (!await file.exists()) {
        return _DocPreviewData(error: '文件不存在');
      }
      if (await file.length() > _cap) {
        return _DocPreviewData(error: '文档超过 8MB，暂不支持预览');
      }
      // U4：已知内置不抽取的旧版/专有格式（external 且非 supported），不必
      // readAsBytes 读满 + 起 Isolate 解析才回退——直接给外部打开兜底态，
      // 文案准确。supported 扩展名（含损坏/加密/扫描件，extract 返 null）仍走
      // 下面 read+isolate 尝试抽取。
      if (DocumentReader.isExternalOpenExt(widget.path) &&
          !DocumentReader.isSupported(widget.path)) {
        return _DocPreviewData(error: '该旧版/专有格式暂不支持内置预览，请使用系统应用打开');
      }
      // E3：文档解析搬出主 isolate——DocumentReader 是纯函数（dart:io +
      // dart:convert，无 Flutter 依赖），8MB 级 PDF/ZIP 解压 + 标签扫描在
      // 主 isolate 上跑会卡住帧回调；Isolate.run 每次析构自带 isolate，
      // 用完即回收，无长驻 worker 泄漏。
      // 有界读（单 openRead 句柄内判大+读）消除预检后裸 readAsBytes 的
      // TOCTOU 窗口；null（超限/换链）按读取失败返回。
      final bytes = await CheckpointStore.readFileBounded(file, _cap);
      if (bytes == null) {
        return _DocPreviewData(error: '读取失败：文档超过 8MB');
      }
      final payload = Uint8List.fromList(bytes);
      final path = widget.path;
      final doc = await Isolate.run(
        () => DocumentReader.extract(path, payload),
      );
      if (doc == null || !doc.hasText) {
        return _DocPreviewData(error: doc?.note ?? '无法提取文档文本');
      }
      return _DocPreviewData(doc: doc);
    } catch (e) {
      return _DocPreviewData(error: '读取失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return FutureBuilder<_DocPreviewData>(
      future: _future,
      builder: (context, snap) {
        if (snap.connectionState != ConnectionState.done) {
          return const Center(
            child: SizedBox(
              width: 26,
              height: 26,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          );
        }
        final data = snap.data;
        final doc = data?.doc;
        final canLayout = doc?.markdown?.trim().isNotEmpty ?? false;
        final note = doc == null || doc.note.isEmpty ? '' : ' · ${doc.note}';
        final truncated = doc?.truncated == true ? ' · 已截断' : '';
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              height: 44,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              decoration: BoxDecoration(
                color: colors.panel,
                border: Border(bottom: BorderSide(color: colors.border)),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      doc == null
                          ? '文档预览 · ${widget.path.split(RegExp(r'[/\\\\]')).last}'
                          : '${doc.kind.toUpperCase()} 只读预览$note$truncated',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: colors.textMuted,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (canLayout) ...[
                    _DocumentModeToggle(
                      mode: _mode,
                      onLayout: () =>
                          setState(() => _mode = _DocumentViewMode.layout),
                      onText: () =>
                          setState(() => _mode = _DocumentViewMode.text),
                    ),
                    // 排版档位只作用于「排版」Markdown 视图；纯文本视图不显示。
                    if (_mode == _DocumentViewMode.layout) ...[
                      const SizedBox(width: 2),
                      MarkdownStyleMenuButton(
                        style: _style,
                        onChanged: (s) => setState(() => _style = s),
                      ),
                    ],
                  ],
                  const SizedBox(width: 4),
                  _ExternalOpenButton(
                    path: widget.path,
                    opener: widget.externalOpener,
                  ),
                ],
              ),
            ),
            Expanded(
              child: doc == null
                  ? _Message(
                      icon: Icons.description_rounded,
                      title: DocumentReader.isExternalOpenExt(widget.path)
                          ? '暂不支持内置预览'
                          : '无法提取文档文本',
                      detail: [
                        data?.error ?? '可能是扫描件、图片或加密文档',
                        '可点击右上角在系统应用中打开',
                      ].join(Platform.lineTerminator),
                    )
                  : _mode == _DocumentViewMode.layout && canLayout
                  ? MarkdownPreviewView(
                      content: doc.markdown!,
                      sourcePath: widget.path,
                      externalOpener: widget.externalOpener,
                      preset: _style,
                    )
                  : Container(
                      color: colors.panelElevated,
                      padding: const EdgeInsets.all(16),
                      child: SingleChildScrollView(
                        child: SelectableText(
                          doc.text,
                          style: TextStyle(
                            color: colors.textPrimary,
                            fontSize: 13,
                            height: 1.5,
                          ),
                        ),
                      ),
                    ),
            ),
          ],
        );
      },
    );
  }
}

class _DocumentModeToggle extends StatelessWidget {
  const _DocumentModeToggle({
    required this.mode,
    required this.onLayout,
    required this.onText,
  });

  final _DocumentViewMode mode;
  final VoidCallback onLayout;
  final VoidCallback onText;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Container(
      height: 28,
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: colors.panelHover,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: colors.border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _PreviewModeChip(
            label: '排版',
            selected: mode == _DocumentViewMode.layout,
            onTap: onLayout,
          ),
          _PreviewModeChip(
            label: '文本',
            selected: mode == _DocumentViewMode.text,
            onTap: onText,
          ),
        ],
      ),
    );
  }
}

class _SmartUnsupportedPreview extends StatelessWidget {
  const _SmartUnsupportedPreview({
    required this.path,
    required this.name,
    this.editorKey,
    this.externalOpener,
  });

  final String path;
  final String name;
  final GlobalKey<CodeEditorPaneState>? editorKey;

  /// 系统应用打开回调；FilePreviewPane 注入真实 opener，测试可注入假实现。
  final ExternalFileOpener? externalOpener;

  @override
  Widget build(BuildContext context) {
    if (WorkspaceController.looksLikeTextFile(path)) {
      return CodeEditorPane(key: editorKey, path: path);
    }
    final opener = externalOpener ?? openPathInSystemApp;
    String? sizeLabel;
    try {
      sizeLabel = formatFileSize(File(path).lengthSync());
    } catch (_) {
      // 文件不可读/已被删除时不显示大小，外部打开仍交由系统侧报错。
    }
    final ext = p.extension(name).toLowerCase();
    final detail = <String>[
      name,
      if (sizeLabel != null) '大小 $sizeLabel',
      if (ext.isNotEmpty) '类型 $ext',
      '该格式无法在编辑器内预览，可交由系统应用打开',
    ].join('\n');
    return _Message(
      icon: Icons.insert_drive_file_rounded,
      title: '暂不支持预览',
      detail: detail,
      action: OutlinedButton.icon(
        onPressed: () => _openExternally(context, path, opener),
        icon: const Icon(Icons.open_in_new_rounded, size: 16),
        label: const Text('在系统应用中打开'),
      ),
    );
  }
}

class _Message extends StatelessWidget {
  const _Message({
    required this.icon,
    required this.title,
    required this.detail,
    this.action,
  });

  final IconData icon;
  final String title;
  final String detail;

  /// 可选操作区（如「在系统应用中打开」按钮），显示在详情文案下方。
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    // A11：detail 可能很长，矮预览区此前直接溢出；改为整块可滚动，
    // 高度充足时仍保持垂直居中。
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: constraints.maxHeight),
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 56,
                    height: 56,
                    decoration: BoxDecoration(
                      color: colors.panelHover,
                      shape: BoxShape.circle,
                    ),
                    child: Icon(icon, size: 26, color: colors.textMuted),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    title,
                    style: TextStyle(
                      color: colors.textPrimary,
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    detail,
                    textAlign: TextAlign.center,
                    style: TextStyle(color: colors.textMuted, fontSize: 12.5),
                  ),
                  if (action != null) ...[const SizedBox(height: 14), action!],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// UI-2：欢迎页快捷键速查卡可执行的动作（全部落到 IdeShell 既有处理器，
/// 不新建平行机制——命令面板/保存/新建对话/底部面板切换均为现成入口）。
enum WelcomeCommand {
  /// 打开命令面板（与 Ctrl/⌘+K 同一入口）。
  palette,

  /// 保存当前文件（与 ShortcutAction.saveFile 同一入口）。
  save,

  /// 快速打开文件（与 ⌘P 同一入口）。
  quickOpen,

  /// 切换下一个标签（与 ⌃Tab 同一入口）。
  nextTab,

  /// 新建对话（与命令面板 chat:new 同一入口）。
  newChat,

  /// 切换底部面板到终端页签。
  terminal,

  /// 切换底部面板到浏览器控制台页签。
  console,
}

class EmptyEditorPane extends StatelessWidget {
  const EmptyEditorPane({
    super.key,
    this.hasWorkspace = false,
    this.onOpenFolder,
    this.onOpenInNewWindow,
    this.recentProjects = const [],
    this.onOpenRecent,
    this.onOpenRecentInNewWindow,
    this.onRemoveRecent,
    this.onRunCommand,
  });

  final bool hasWorkspace;
  final VoidCallback? onOpenFolder;
  final VoidCallback? onOpenInNewWindow;
  final List<String> recentProjects;
  final ValueChanged<String>? onOpenRecent;
  final ValueChanged<String>? onOpenRecentInNewWindow;
  final ValueChanged<String>? onRemoveRecent;

  /// UI-2：速查卡行动回调（宿主 IdeShell 分发到既有命令处理器）。
  final ValueChanged<WelcomeCommand>? onRunCommand;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Container(
      color: colors.panelElevated,
      child: LayoutBuilder(
        builder: (context, constraints) {
          // A10：矮视口压缩底部卡并让欢迎区可滚动——此前固定 220 底部卡
          // + 不滚动 Column 在 <380px 高度直接 RenderFlex overflow。
          final compact = constraints.maxHeight < 420;
          final bottomMax = compact
              ? (constraints.maxHeight * 0.35).clamp(80.0, 180.0).toDouble()
              : 220.0;
          return Column(
            children: [
              Expanded(
                child: LayoutBuilder(
                  builder: (context, inner) => SingleChildScrollView(
                    child: ConstrainedBox(
                      constraints: BoxConstraints(minHeight: inner.maxHeight),
                      child: Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 56,
                              height: 56,
                              decoration: BoxDecoration(
                                color: colors.panelHover,
                                shape: BoxShape.circle,
                              ),
                              child: Icon(
                                hasWorkspace
                                    ? Icons.description_rounded
                                    : Icons.folder_open_rounded,
                                size: 26,
                                color: colors.textMuted,
                              ),
                            ),
                            const SizedBox(height: 12),
                            Text(
                              hasWorkspace ? '未打开文件' : '未打开项目',
                              style: TextStyle(
                                color: colors.textPrimary,
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              hasWorkspace
                                  ? '从左侧文件列表点击文件开始编辑'
                                  : '先打开一个本地文件夹，再浏览其中的文件',
                              style: TextStyle(
                                color: colors.textMuted,
                                fontSize: 12.5,
                              ),
                            ),
                            if (!hasWorkspace && onOpenFolder != null) ...[
                              const SizedBox(height: 16),
                              FilledButton.icon(
                                onPressed: onOpenFolder,
                                icon: const Icon(
                                  Icons.folder_open_rounded,
                                  size: 16,
                                ),
                                label: const Text('打开项目'),
                              ),
                              if (onOpenInNewWindow != null) ...[
                                const SizedBox(height: 8),
                                // U5.6：显式 borderStrong 描边 + textPrimary
                                // 前景，不再依赖主题默认档位兜底。
                                OutlinedButton.icon(
                                  style: OutlinedButton.styleFrom(
                                    side: BorderSide(
                                      color: colors.borderStrong,
                                    ),
                                    foregroundColor: colors.textPrimary,
                                  ),
                                  onPressed: onOpenInNewWindow,
                                  icon: const Icon(
                                    Icons.open_in_new_rounded,
                                    size: 16,
                                  ),
                                  label: const Text('新窗口打开'),
                                ),
                              ],
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              // UI-2：有工作区但无打开文件时，欢迎区底栏放快捷键速查卡
              // （对标 VS Code Welcome 页快捷键速查口径）——点击行即执行
              // 对应命令（分发到宿主既有处理器），纯引导不再是大片空白。
              if (hasWorkspace && onRunCommand != null)
                _WelcomeShortcutsCard(
                  colors: colors,
                  onRun: onRunCommand!,
                  maxHeight: bottomMax,
                ),
              if (!hasWorkspace && recentProjects.isNotEmpty)
                _RecentProjectsBar(
                  projects: recentProjects,
                  onOpen: onOpenRecent,
                  onOpenInNewWindow: onOpenRecentInNewWindow,
                  onRemove: onRemoveRecent,
                  maxHeight: bottomMax,
                ),
            ],
          );
        },
      ),
    );
  }
}

class _RecentProjectsBar extends StatelessWidget {
  const _RecentProjectsBar({
    required this.projects,
    this.onOpen,
    this.onOpenInNewWindow,
    this.onRemove,
    this.maxHeight = 220,
  });

  final List<String> projects;
  final ValueChanged<String>? onOpen;
  final ValueChanged<String>? onOpenInNewWindow;
  final ValueChanged<String>? onRemove;
  final double maxHeight;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Container(
      width: double.infinity,
      constraints: BoxConstraints(maxHeight: maxHeight),
      decoration: BoxDecoration(
        color: colors.panel,
        border: Border(top: BorderSide(color: colors.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
            child: Text(
              '最近项目',
              style: TextStyle(
                color: colors.textMuted,
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 10),
              itemCount: projects.length,
              itemBuilder: (context, index) {
                final path = projects[index];
                final name = path.split(RegExp(r'[/\\]')).last;
                return Material(
                  color: Colors.transparent,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: onOpen == null ? null : () => onOpen!(path),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 8,
                      ),
                      child: Row(
                        children: [
                          Icon(
                            Icons.folder_rounded,
                            size: 16,
                            color: colors.accent,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  name,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: colors.textPrimary,
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                Text(
                                  path,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: colors.textMuted,
                                    fontSize: 11,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (onOpenInNewWindow != null)
                            IconButton(
                              tooltip: '新窗口打开',
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints.tightFor(
                                width: 28,
                                height: 28,
                              ),
                              onPressed: () => onOpenInNewWindow!(path),
                              icon: Icon(
                                Icons.open_in_new_rounded,
                                size: 14,
                                semanticLabel: '新窗口打开',
                                color: colors.textMuted,
                              ),
                            ),
                          if (onRemove != null)
                            IconButton(
                              tooltip: '从历史移除',
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints.tightFor(
                                width: 28,
                                height: 28,
                              ),
                              onPressed: () => onRemove!(path),
                              icon: Icon(
                                Icons.close_rounded,
                                size: 14,
                                semanticLabel: '从历史移除',
                                color: colors.textMuted,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// UI-2：欢迎页快捷键速查卡——5 条常用命令，图标+名称+键位提示，
/// 点击整行即执行（分发到 [WelcomeCommand] 对应的宿主处理器）。
/// 高度上限 220px，与「最近项目」栏同档位，不挤占主内容区。
class _WelcomeShortcutsCard extends StatelessWidget {
  const _WelcomeShortcutsCard({
    required this.colors,
    required this.onRun,
    this.maxHeight = 220,
  });

  final IdeColors colors;
  final ValueChanged<WelcomeCommand> onRun;
  final double maxHeight;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      constraints: BoxConstraints(maxHeight: maxHeight),
      decoration: BoxDecoration(
        color: colors.panel,
        border: Border(top: BorderSide(color: colors.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
            child: Text(
              '快捷键速查',
              style: TextStyle(
                color: colors.textMuted,
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 10),
              children: [
                _WelcomeShortcutRow(
                  colors: colors,
                  icon: Icons.keyboard_command_key_rounded,
                  label: '命令面板',
                  hint: 'Ctrl/⌘ + K',
                  onTap: () => onRun(WelcomeCommand.palette),
                ),
                _WelcomeShortcutRow(
                  colors: colors,
                  icon: Icons.save_rounded,
                  label: '保存当前文件',
                  hint: 'Ctrl/⌘ + S',
                  onTap: () => onRun(WelcomeCommand.save),
                ),
                _WelcomeShortcutRow(
                  colors: colors,
                  icon: Icons.description_outlined,
                  label: '快速打开文件',
                  hint: 'Ctrl/⌘ + P',
                  onTap: () => onRun(WelcomeCommand.quickOpen),
                ),
                _WelcomeShortcutRow(
                  colors: colors,
                  icon: Icons.tab_rounded,
                  label: '切换标签页',
                  hint: '⌃ + Tab',
                  onTap: () => onRun(WelcomeCommand.nextTab),
                ),
                _WelcomeShortcutRow(
                  colors: colors,
                  icon: Icons.add_comment_rounded,
                  label: '新建对话',
                  // D6：这三行原本 hint 也写"命令面板"，与同行真实快捷键列
                  // （Ctrl/⌘ + K）混排，看起来像它们也有快捷键——实际只能从
                  // 命令面板执行。改为明确的入口路径描述，不虚构快捷键。
                  hint: '命令面板 → chat:new',
                  onTap: () => onRun(WelcomeCommand.newChat),
                ),
                _WelcomeShortcutRow(
                  colors: colors,
                  icon: Icons.terminal_rounded,
                  label: '切换终端面板',
                  hint: '命令面板 → terminal:toggle',
                  onTap: () => onRun(WelcomeCommand.terminal),
                ),
                _WelcomeShortcutRow(
                  colors: colors,
                  icon: Icons.public_rounded,
                  label: '切换浏览器控制台',
                  hint: '命令面板 → console:toggle',
                  onTap: () => onRun(WelcomeCommand.console),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _WelcomeShortcutRow extends StatelessWidget {
  const _WelcomeShortcutRow({
    required this.colors,
    required this.icon,
    required this.label,
    required this.hint,
    required this.onTap,
  });

  final IdeColors colors;
  final IconData icon;
  final String label;
  final String hint;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
          child: Row(
            children: [
              Icon(icon, size: 14, color: colors.accent),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              // D6：hint 从"命令面板"改为真实入口路径（如
              // "命令面板 → console:toggle"）后变长，窄面板下与 label 争空间
              // 会 RenderFlex 溢出——hint 与 label 同按可收缩分配，
              // 超出即省略（label 本来就是这个口径）。
              Expanded(
                flex: 2,
                child: Text(
                  hint,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.right,
                  style: TextStyle(color: colors.textMuted, fontSize: 11),
                ),
              ),
              const SizedBox(width: 4),
              Icon(Icons.play_arrow_rounded, size: 12, color: colors.textMuted),
            ],
          ),
        ),
      ),
    );
  }
}
