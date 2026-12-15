import 'dart:io';
import 'dart:isolate';

import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../ai/document_reader.dart';
import '../theme/app_colors.dart';
import '../workspace/workspace_controller.dart';
import 'browser_page_view.dart';
import 'code_editor.dart';

class FilePreviewPane extends StatelessWidget {
  const FilePreviewPane({
    super.key,
    required this.tab,
    this.editorKey,
    this.onSaved,
    this.onClose,
  });

  final OpenEditorTab tab;
  final GlobalKey<CodeEditorPaneState>? editorKey;
  final Future<void> Function(String path)? onSaved;

  /// F11：页面标签页（FileKind.browser）的"关闭该页签"出口，由宿主
  /// （_EditorPanel）接线 WorkspaceController.closeTab。
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    switch (tab.kind) {
      case FileKind.text:
        return CodeEditorPane(key: editorKey, path: tab.path, onSaved: onSaved);
      case FileKind.image:
        return _ImagePreview(path: tab.path);
      case FileKind.svg:
        return _SvgPreview(path: tab.path, editorKey: editorKey);
      case FileKind.document:
        // 文档格式：PDF/DOCX/XLSX/PPTX 抽取纯文本的只读预览。
        return _DocumentPreview(path: tab.path);
      case FileKind.browser:
        // Agent 唤起的页面标签页：CDP screencast 渲染，只读观看窗。
        return BrowserPageView(initialUrl: tab.url ?? '', onClose: onClose);
      case FileKind.unsupported:
        return _SmartUnsupportedPreview(
          path: tab.path,
          name: tab.name,
          editorKey: editorKey,
        );
    }
  }
}

class _ImagePreview extends StatelessWidget {
  const _ImagePreview({required this.path});

  final String path;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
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
              ? _SvgCanvas(path: widget.path)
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
          _SvgModeChip(
            label: '预览',
            selected: mode == _SvgViewMode.preview,
            onTap: () => onChanged(_SvgViewMode.preview),
          ),
          _SvgModeChip(
            label: '代码',
            selected: mode == _SvgViewMode.source,
            onTap: () => onChanged(_SvgViewMode.source),
          ),
        ],
      ),
    );
  }
}

class _SvgModeChip extends StatefulWidget {
  const _SvgModeChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_SvgModeChip> createState() => _SvgModeChipState();
}

class _SvgModeChipState extends State<_SvgModeChip> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    // U5.6：补 MouseRegion hover 反馈（未选中格 hover 面板浮色）+ 点击指针。
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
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
              color: widget.selected ? colors.borderStrong : Colors.transparent,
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

/// 文档只读预览：异步抽取纯文本，失败/空文本给明确提示而非乱码。
class _DocumentPreview extends StatefulWidget {
  const _DocumentPreview({required this.path});

  final String path;

  @override
  State<_DocumentPreview> createState() => _DocumentPreviewState();
}

class _DocumentPreviewState extends State<_DocumentPreview> {
  /// 预览读盘上限：与 read_file 文档通道同口径 8MB，避免一次性读入超大文件。
  static const _cap = 8 * 1024 * 1024;

  late Future<_DocPreviewData> _future;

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
      // E3：文档解析搬出主 isolate——DocumentReader 是纯函数（dart:io +
      // dart:convert，无 Flutter 依赖），8MB 级 PDF/ZIP 解压 + 标签扫描在
      // 主 isolate 上跑会卡住帧回调；Isolate.run 每次析构自带 isolate，
      // 用完即回收，无长驻 worker 泄漏。
      final bytes = await file.readAsBytes();
      final path = widget.path;
      final doc = await Isolate.run(() => DocumentReader.extract(path, bytes));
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
        if (data == null || data.error != null) {
          return _Message(
            icon: Icons.description_rounded,
            title: '暂不支持预览',
            detail: data?.error ?? '未知错误',
          );
        }
        final doc = data.doc!;
        final note = doc.note.isEmpty ? '' : ' · ${doc.note}';
        final truncated = doc.truncated ? ' · 已截断' : '';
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
              alignment: Alignment.centerLeft,
              // F18：note/truncated 较长时横向溢出——补 ellipsis 与
              // maxLines（44px 头部长文本不撑破面板）。
              child: Text(
                '${doc.kind.toUpperCase()} 只读预览$note$truncated',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: colors.textMuted,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            Expanded(
              child: Container(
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

class _SmartUnsupportedPreview extends StatelessWidget {
  const _SmartUnsupportedPreview({
    required this.path,
    required this.name,
    this.editorKey,
  });

  final String path;
  final String name;
  final GlobalKey<CodeEditorPaneState>? editorKey;

  @override
  Widget build(BuildContext context) {
    if (WorkspaceController.looksLikeTextFile(path)) {
      return CodeEditorPane(key: editorKey, path: path);
    }
    return _Message(
      icon: Icons.insert_drive_file_rounded,
      title: '暂不支持预览',
      detail: name,
    );
  }
}

class _Message extends StatelessWidget {
  const _Message({
    required this.icon,
    required this.title,
    required this.detail,
  });

  final IconData icon;
  final String title;
  final String detail;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Center(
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
          ],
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
      child: Column(
        children: [
          Expanded(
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
                    hasWorkspace ? '从左侧文件列表点击文件开始编辑' : '先打开一个本地文件夹，再浏览其中的文件',
                    style: TextStyle(color: colors.textMuted, fontSize: 12.5),
                  ),
                  if (!hasWorkspace && onOpenFolder != null) ...[
                    const SizedBox(height: 16),
                    FilledButton.icon(
                      onPressed: onOpenFolder,
                      icon: const Icon(Icons.folder_open_rounded, size: 16),
                      label: const Text('打开项目'),
                    ),
                    if (onOpenInNewWindow != null) ...[
                      const SizedBox(height: 8),
                      // U5.6：显式 borderStrong 描边 + textPrimary 前景，
                      // 不再依赖主题默认档位兜底。
                      OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          side: BorderSide(color: colors.borderStrong),
                          foregroundColor: colors.textPrimary,
                        ),
                        onPressed: onOpenInNewWindow,
                        icon: const Icon(Icons.open_in_new_rounded, size: 16),
                        label: const Text('新窗口打开'),
                      ),
                    ],
                  ],
                ],
              ),
            ),
          ),
          // UI-2：有工作区但无打开文件时，欢迎区底栏放快捷键速查卡
          // （对标 VS Code Welcome 页快捷键速查口径）——点击行即执行
          // 对应命令（分发到宿主既有处理器），纯引导不再是大片空白。
          if (hasWorkspace && onRunCommand != null)
            _WelcomeShortcutsCard(colors: colors, onRun: onRunCommand!),
          if (!hasWorkspace && recentProjects.isNotEmpty)
            _RecentProjectsBar(
              projects: recentProjects,
              onOpen: onOpenRecent,
              onOpenInNewWindow: onOpenRecentInNewWindow,
              onRemove: onRemoveRecent,
            ),
        ],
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
  });

  final List<String> projects;
  final ValueChanged<String>? onOpen;
  final ValueChanged<String>? onOpenInNewWindow;
  final ValueChanged<String>? onRemove;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Container(
      width: double.infinity,
      constraints: const BoxConstraints(maxHeight: 220),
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
  const _WelcomeShortcutsCard({required this.colors, required this.onRun});

  final IdeColors colors;
  final ValueChanged<WelcomeCommand> onRun;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      constraints: const BoxConstraints(maxHeight: 220),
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
