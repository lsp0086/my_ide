part of 'ide_shell.dart';

/// 对话附件 chip

class _PendingImage {
  _PendingImage({
    required this.bytes,
    required this.mime,
    required this.dataUrl,
  });
  final Uint8List bytes;
  final String mime;
  final String dataUrl;
}

enum _AttachmentKind { file, folder, selection }

class _PendingAttachment {
  _PendingAttachment({
    required this.path,
    required this.name,
    required this.kind,
    required this.displayPath,
    required this.insideWorkspace,
    this.sizeBytes,
    this.selection,
  });

  final String path;
  final String name;
  final _AttachmentKind kind;
  final String displayPath;
  final bool insideWorkspace;
  final int? sizeBytes;

  /// kind == selection 时的选区快照（行号区间 + 选中原文）。
  final EditorSelectionRef? selection;

  /// 编辑器选区 → 附件块（与文件块同一个列表、同一个 chip 视觉）。
  static _PendingAttachment fromSelection(EditorSelectionRef ref) {
    final segs = ref.displayPath.split('/').where((s) => s.isNotEmpty);
    return _PendingAttachment(
      path: ref.path,
      name: segs.isEmpty ? ref.displayPath : segs.last,
      kind: _AttachmentKind.selection,
      displayPath: ref.displayPath,
      insideWorkspace: ref.insideWorkspace,
      selection: ref,
    );
  }

  String get dedupeKey => kind == _AttachmentKind.selection
      ? 'sel:${selection!.refId}'
      : '${kind.name}:$path';
}

class _ComposerAttachmentChip extends StatelessWidget {
  const _ComposerAttachmentChip({
    required this.attachment,
    required this.onRemove,
    this.sizeLabel,
  });

  final _PendingAttachment attachment;
  final VoidCallback onRemove;
  final String? sizeLabel;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final isFolder = attachment.kind == _AttachmentKind.folder;
    final sel = attachment.selection;
    if (sel != null) return _selectionChip(context, colors, sel);
    return Container(
      constraints: const BoxConstraints(maxWidth: 260),
      padding: const EdgeInsets.fromLTRB(8, 6, 4, 6),
      decoration: BoxDecoration(
        color: colors.panelElevated,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.borderStrong),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            isFolder ? Icons.folder_rounded : Icons.insert_drive_file_rounded,
            size: 14,
            color: colors.textMuted,
          ),
          const SizedBox(width: 6),
          Flexible(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  attachment.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  [
                    attachment.displayPath,
                    ?sizeLabel,
                    if (!attachment.insideWorkspace) '区外',
                  ].join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: colors.textMuted, fontSize: 10.5),
                ),
              ],
            ),
          ),
          const SizedBox(width: 2),
          Semantics(
            label: '移除附件',
            button: true,
            child: InkWell(
              onTap: onRemove,
              borderRadius: BorderRadius.circular(10),
              child: Padding(
                padding: const EdgeInsets.all(4),
                child: Icon(
                  Icons.close_rounded,
                  size: 13,
                  color: colors.textMuted,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 选区块：一行小 chip——`文件名:行号`，宽度封 160，点一下跳到该文件那一行。
  ///
  /// 不展示选中原文：一段文字的原样在输入区既占宽又没用（真要核对就点开
  /// 文件看），这里只当「可点击的定位标签」。整条路径、行区间放悬停提示。
  /// 文件名让位、行号固定可见——省略的必须是名字，`…` 后面看不到行号就失去
  /// 定位意义。文件在添加之后被删/改名时点击给一次性提示，不静默失败。
  Widget _selectionChip(
    BuildContext context,
    IdeColors colors,
    EditorSelectionRef sel,
  ) {
    final range = sel.startLine == sel.endLine
        ? ':${sel.startLine}'
        : ':${sel.startLine}–${sel.endLine}';
    return Tooltip(
      waitDuration: const Duration(milliseconds: 300),
      message: '${sel.displayPath} 第 ${sel.startLine}–${sel.endLine} 行'
          '（${sel.lineCount} 行）\n点击跳到该文件',
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: () => _openSelectionTarget(context, sel),
          child: Container(
            constraints: const BoxConstraints(maxWidth: 160),
            padding: const EdgeInsets.fromLTRB(8, 5, 4, 5),
            decoration: BoxDecoration(
              color: colors.panelElevated,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: colors.borderStrong),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.text_snippet_outlined,
                  size: 13,
                  color: colors.textMuted,
                ),
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                    sel.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: colors.textPrimary,
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                Text(
                  range,
                  maxLines: 1,
                  style: TextStyle(
                    color: colors.textMuted,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(width: 2),
                Semantics(
                  label: '移除选中内容',
                  button: true,
                  child: InkWell(
                    onTap: onRemove,
                    borderRadius: BorderRadius.circular(10),
                    child: Padding(
                      padding: const EdgeInsets.all(4),
                      child: Icon(
                        Icons.close_rounded,
                        size: 13,
                        color: colors.textMuted,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 选区块点击：落到该文件的那一行；文件已不在了给一次性提示。
  void _openSelectionTarget(BuildContext context, EditorSelectionRef sel) {
    final abs = sel.path;
    if (!File(abs).existsSync() || FileSystemEntity.isDirectorySync(abs)) {
      _selectionHint(context, '找不到文件：${sel.displayPath}');
      return;
    }
    final ws = WorkspaceScope.maybeOf(context);
    if (ws == null) {
      _selectionHint(context, '未打开项目，打不开 ${sel.displayPath}');
      return;
    }
    ws.openFileAt(abs, line: sel.startLine - 1, character: 0);
  }

  void _selectionHint(BuildContext context, String message) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message, style: const TextStyle(fontSize: 12)),
          duration: const Duration(seconds: 2),
        ),
      );
  }
}

/// 输入区 chip 条：横向一行、放不下就横向滚，而不是像 Wrap 那样换行堆叠
/// 把输入框越顶越高（多个附件/选区时尤其明显）。
///
/// 三条输入通道与标签条同口径：鼠标竖向滚轮转横向、按住左右拖、常显细滚动条。
class _ComposerChipStrip extends StatefulWidget {
  const _ComposerChipStrip({required this.children});

  final List<Widget> children;

  @override
  State<_ComposerChipStrip> createState() => _ComposerChipStripState();
}

class _ComposerChipStripState extends State<_ComposerChipStrip> {
  final ScrollController _ctrl = ScrollController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _scrollBy(double delta) {
    if (!_ctrl.hasClients || delta == 0) return;
    final pos = _ctrl.position;
    final target = (pos.pixels + delta).clamp(0.0, pos.maxScrollExtent);
    if ((target - pos.pixels).abs() < 0.01) return;
    _ctrl.jumpTo(target);
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerSignal: (event) {
        if (event is! PointerScrollEvent) return;
        // 竖向滚轮的 dy 转成横向位移；触摸板横向双指给的 dx 一并吸收，
        // 避免两套滚动源打架。
        final delta = event.scrollDelta.dy != 0
            ? event.scrollDelta.dy
            : event.scrollDelta.dx;
        _scrollBy(delta);
      },
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onHorizontalDragUpdate: (d) => _scrollBy(-d.delta.dx),
        child: Scrollbar(
          controller: _ctrl,
          thickness: 3,
          thumbVisibility: true,
          child: SingleChildScrollView(
            controller: _ctrl,
            scrollDirection: Axis.horizontal,
            physics: const ClampingScrollPhysics(),
            child: Row(
              children: [
                for (var i = 0; i < widget.children.length; i++) ...[
                  if (i > 0) const SizedBox(width: 8),
                  widget.children[i],
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 历史消息气泡里的附件索引（只读，无移除钮）。
class _HistoryAttachment {
  _HistoryAttachment({
    required this.name,
    required this.path,
    required this.isFolder,
    required this.outsideWorkspace,
    this.sizeLabel,
    this.rangeLabel,
  });

  final String name;
  final String path;
  final bool isFolder;
  final bool outsideWorkspace;
  final String? sizeLabel;

  /// 片段（编辑器选区）chip 的行号区间文案，如「第 12–20 行 · 9 行」。
  final String? rangeLabel;

  bool get isSelection => rangeLabel != null;
}

/// 从用户消息文本里剥离【用户附件】块：返回清洗后的正文与附件索引清单。
/// 仅用于展示——送模型的上下文与落盘原文不变，模型历史仍读原始 text。
({String text, List<_HistoryAttachment> attachments}) splitUserAttachments(
  String raw,
) {
  final marker = raw.indexOf('【用户附件】');
  if (marker < 0) return (text: raw, attachments: const []);
  final cleanText = raw.substring(0, marker).trimRight();
  final block = raw.substring(marker);
  final chips = <_HistoryAttachment>[];
  final lineRe = RegExp(r'^\s*-\s*(文件夹|文件|片段)：\s*`([^`]+)`\s*(.*)$');
  for (final line in const LineSplitter().convert(block)) {
    final m = lineRe.firstMatch(line);
    if (m == null) continue;
    final kind = m.group(1)!;
    final p = m.group(2)!;
    final rest = (m.group(3) ?? '').trim();
    final segs = p.split('/').where((s) => s.isNotEmpty).toList();
    final name = segs.isEmpty ? p : segs.last;
    if (kind == '片段') {
      // 片段行尾跟行号区间文案（去掉外层括号里的「N 行」保留完整展示）。
      chips.add(
        _HistoryAttachment(
          name: name,
          path: p,
          isFolder: false,
          outsideWorkspace: p.startsWith('/'),
          sizeLabel: null,
          rangeLabel: rest.isEmpty ? '选中片段' : rest,
        ),
      );
      continue;
    }
    final size = rest.isEmpty ? null : rest;
    chips.add(
      _HistoryAttachment(
        name: name,
        path: p,
        isFolder: kind == '文件夹',
        outsideWorkspace: p.startsWith('/'),
        sizeLabel: (size == null || size.isEmpty)
            ? null
            : size.replaceAll(RegExp(r'^（|）$'), ''),
      ),
    );
  }
  return (text: cleanText, attachments: chips);
}

/// 历史气泡内的只读附件 chip：图标 + 文件名 + 路径/体积/区外副标题。
class _HistoryAttachmentChip extends StatelessWidget {
  const _HistoryAttachmentChip({required this.attachment});

  final _HistoryAttachment attachment;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final sub = [
      if (attachment.isSelection) ?attachment.rangeLabel else attachment.path,
      if (!attachment.isSelection) attachment.sizeLabel,
      if (attachment.outsideWorkspace) '区外',
    ].whereType<String>().join(' · ');
    return Container(
      constraints: const BoxConstraints(maxWidth: 260),
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
      decoration: BoxDecoration(
        color: colors.panelElevated,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.borderStrong),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            attachment.isSelection
                ? Icons.text_snippet_outlined
                : (attachment.isFolder
                      ? Icons.folder_rounded
                      : Icons.insert_drive_file_rounded),
            size: 14,
            color: colors.textMuted,
          ),
          const SizedBox(width: 6),
          Flexible(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  attachment.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (sub.isNotEmpty)
                  Text(
                    sub,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: colors.textMuted, fontSize: 10.5),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

Future<void> _openTurnFilesDialog(
  BuildContext context, {
  required List<String> files,
  required String? versionId,
  String? sessionId,
  String? messageId,
  bool canRevertHunk = false,
  bool isLastFileInTurn = false,
  ValueChanged<String>? onRevertFile,
  List<String> keptFiles = const [],
  ValueChanged<String>? onKeepFile,
}) async {
  await showDialog<void>(
    context: context,
    builder: (context) => _ChatTurnFilesDialog(
      files: files,
      versionId: versionId,
      sessionId: sessionId,
      messageId: messageId,
      canRevertHunk: canRevertHunk,
      isLastFileInTurn: isLastFileInTurn,
      onRevertFile: onRevertFile,
      keptFiles: keptFiles,
      onKeepFile: onKeepFile,
    ),
  );
}

/// 本轮文件改动总览：多文件时折叠，避免单个气泡过长。

extension _AiPanelAttachmentsExt on _AiPanelState {
  bool _isImagePath(String path) {
    final lower = path.toLowerCase();
    return lower.endsWith('.png') ||
        lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.webp') ||
        lower.endsWith('.gif') ||
        lower.endsWith('.bmp');
  }

  String _mimeFromPath(String path) {
    final lower = path.toLowerCase();
    if (lower.endsWith('.png')) return 'image/png';
    if (lower.endsWith('.webp')) return 'image/webp';
    if (lower.endsWith('.gif')) return 'image/gif';
    if (lower.endsWith('.bmp')) return 'image/bmp';
    return 'image/jpeg';
  }

  String _formatBytes(int n) {
    if (n < 1024) return '$n B';
    if (n < 1024 * 1024) return '${(n / 1024).toStringAsFixed(1)} KB';
    return '${(n / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  String _displayPath(String absPath, String? rootPath) {
    if (rootPath == null || rootPath.isEmpty) return absPath;
    final root = p.normalize(rootPath);
    final abs = p.normalize(absPath);
    if (abs == root || p.isWithin(root, abs)) {
      return p.relative(abs, from: root);
    }
    return abs;
  }

  Future<void> _addDroppedPaths(List<String> rawPaths) async {
    if (rawPaths.isEmpty) return;
    final rootPath = WorkspaceScope.of(context).rootPath;
    final nextImages = <_PendingImage>[];
    final nextAttachments = <_PendingAttachment>[];
    for (final raw in rawPaths) {
      final path = raw.trim();
      if (path.isEmpty) continue;
      final abs = p.normalize(path);
      final dir = Directory(abs);
      final file = File(abs);
      if (await dir.exists()) {
        if (_attachments.any((a) => a.path == abs) ||
            nextAttachments.any((a) => a.path == abs)) {
          continue;
        }
        nextAttachments.add(
          _PendingAttachment(
            path: abs,
            name: p.basename(abs),
            kind: _AttachmentKind.folder,
            displayPath: _displayPath(abs, rootPath),
            insideWorkspace:
                rootPath != null &&
                (abs == p.normalize(rootPath) ||
                    p.isWithin(p.normalize(rootPath), abs)),
          ),
        );
        continue;
      }
      if (!await file.exists()) continue;
      if (_isImagePath(abs)) {
        try {
          // R10-A4 先判大小再读：拖拽图片此前readAsBytes后才判8MB。
          try {
            if (await file.length() > 8 * 1024 * 1024) continue;
          } catch (_) {}
          final bytes = await file.readAsBytes();
          if (bytes.isEmpty || bytes.length > 8 * 1024 * 1024) continue;
          final mime = _mimeFromPath(abs);
          nextImages.add(
            _PendingImage(
              bytes: Uint8List.fromList(bytes),
              mime: mime,
              dataUrl: 'data:$mime;base64,${base64Encode(bytes)}',
            ),
          );
        } catch (_) {}
        continue;
      }
      if (_attachments.any((a) => a.path == abs) ||
          nextAttachments.any((a) => a.path == abs)) {
        continue;
      }
      int? size;
      try {
        size = await file.length();
      } catch (_) {}
      nextAttachments.add(
        _PendingAttachment(
          path: abs,
          name: p.basename(abs),
          kind: _AttachmentKind.file,
          displayPath: _displayPath(abs, rootPath),
          sizeBytes: size,
          insideWorkspace:
              rootPath != null && p.isWithin(p.normalize(rootPath), abs),
        ),
      );
    }
    if (!mounted) return;
    if (nextImages.isEmpty && nextAttachments.isEmpty) return;
    panelSetState(() {
      _images.addAll(nextImages);
      _attachments.addAll(nextAttachments);
      // 拖入图片同样限 5 张，与粘贴上限一致，避免堆积爆内存。
      while (_images.length > 5) {
        _images.removeAt(0);
      }
    });
  }

  Future<void> _onComposerDrop(DropDoneDetails details) async {
    if (!WorkspaceScope.of(context).hasWorkspace) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('请先打开项目后再拖入附件')));
      return;
    }
    final paths = details.files
        .map((f) => f.path)
        .where((path) => path.isNotEmpty)
        .toList();
    await _addDroppedPaths(paths);
  }

  Future<String> _composeAttachmentContext(
    List<_PendingAttachment> attachments,
  ) async {
    if (attachments.isEmpty) return '';
    final buf = StringBuffer();
    final hasSelection = attachments.any((a) => a.selection != null);
    buf.writeln('【用户附件】');
    buf.writeln('说明：区内路径用相对路径调用工具；区外路径用绝对路径（read_file/list_files 需审批）。');
    if (hasSelection) {
      buf.writeln(
        '说明：带行号的「片段」是用户在编辑器里选中的原文，按这里的内容回答/修改，'
        '不要假设该文件其它部分，也不要整文件重写。',
      );
    }
    for (final a in attachments) {
      final sel = a.selection;
      if (sel != null) {
        buf.writeln(
          '- 片段：`${sel.displayPath}` ${sel.lineLabel}（${sel.lineCount} 行）',
        );
        buf.writeln('  ```');
        buf.writeln(sel.contextText);
        buf.writeln('  ```');
        continue;
      }
      final toolPath = a.insideWorkspace ? a.displayPath : a.path;
      if (a.kind == _AttachmentKind.folder) {
        buf.writeln('- 文件夹：`$toolPath`');
        buf.writeln(
          a.insideWorkspace
              ? '  请用 list_files / search_text 读取。'
              : '  位于工作区外，请用绝对路径 list_files（需审批）。',
        );
        continue;
      }
      buf.writeln(
        '- 文件：`$toolPath`'
        '${a.sizeBytes == null ? '' : '（${_formatBytes(a.sizeBytes!)}）'}',
      );
      try {
        final file = File(a.path);
        if (!await file.exists()) {
          buf.writeln('  （文件不存在）');
          continue;
        }
        // 先判大小再读：此前 readAsBytes 全量进内存，大附件直接爆内存。
        final size = await file.length();
        if (size > _AiPanelState._inlineTextLimit) {
          buf.writeln(
            a.insideWorkspace
                ? '  内容过大，未内联；请用 read_file 读取 `$toolPath`。'
                : '  内容过大，未内联；请用绝对路径 read_file `$toolPath`（需审批）。',
          );
          continue;
        }
        final bytes = await file.readAsBytes();
        final text = utf8.decode(bytes, allowMalformed: true);
        final looksBinary =
            text.contains('\u0000') ||
            text.codeUnits.where((c) => c < 9).length > 8;
        if (looksBinary) {
          buf.writeln('  疑似二进制，未内联内容。');
          continue;
        }
        buf.writeln('  ```');
        buf.writeln(text);
        buf.writeln('  ```');
      } catch (e) {
        buf.writeln('  读取失败：$e');
      }
    }
    return buf.toString().trimRight();
  }
}

class _PastePathFormatter extends TextInputFormatter {
  _PastePathFormatter(this._state);

  final _AiPanelState _state;

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    return _state._formatPastePathEdit(oldValue, newValue);
  }
}

extension _AiPanelPasteExt on _AiPanelState {
  /// 粘贴路径转附件块：formatter 同步回调。
  ///
  /// 武装标记由 Cmd/Ctrl+V 按下时一次性置位。仅当本次编辑是整段粘贴、插入
  /// 文本 trim 后为单个真实存在的文件/文件夹地址时，返回 [oldValue] 拒绝
  /// 路径文本插入，并异步复用拖入附件管线生成 chip；其余情况原样放行
  /// [newValue]，普通文本粘贴的撤销栈/IME 行为与原生完全一致。
  TextEditingValue _formatPastePathEdit(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    if (!_pastePathArmed) return newValue;
    _pastePathArmed = false;
    final armedAt = _pastePathArmedAt;
    // 陈旧兜底：正常粘贴的 formatter 在剪贴板读取后毫秒级触发；超过 2s
    // 说明本次武装没有对应文本编辑（如剪贴板无变化的空粘贴），丢弃标记，
    // 避免残留到后续普通输入被误判为粘贴。
    if (armedAt != null &&
        DateTime.now().difference(armedAt) > const Duration(seconds: 2)) {
      return newValue;
    }

    final inserted = _pastedFragment(oldValue, newValue);
    if (inserted == null) return newValue;
    final resolved = _resolveExistingSinglePath(inserted);
    if (resolved == null) return newValue;

    // 命中：把附件新增推迟到本次编辑更新完成之后。formatter 内应保持纯转换，
    // 不做 InheritedWidget 依赖注册 / setState / 文件 IO。
    scheduleMicrotask(() {
      if (!mounted) return;
      unawaited(_addDroppedPaths(<String>[resolved]));
    });
    // 返回粘贴前的值即拒绝整段路径插入（框架支持的 formatter 拒绝模式）。
    return oldValue;
  }

  /// 从粘贴前后的值中取出本次替换区间插入的文本；选择区非法或值结构对不上
  /// （非粘贴类编辑）时返回 null。
  String? _pastedFragment(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    final oldText = oldValue.text;
    final newText = newValue.text;
    final sel = oldValue.selection;
    if (!sel.isValid || sel.start < 0 || sel.end < sel.start) return null;
    final start = sel.start;
    final end = sel.end;
    if (start > oldText.length || end > oldText.length) return null;
    final suffixLen = oldText.length - end;
    if (suffixLen < 0 || newText.length < start + suffixLen) return null;
    return newText.substring(start, newText.length - suffixLen);
  }

  /// 判断整段粘贴内容是否为「单个已存在的文件/文件夹地址」：是则返回规范化
  /// 后的绝对路径，否则 null。相对路径先相对工作区根解析（桌面进程 CWD 不
  /// 一定是所打开的项目），随后只做一次同步存在性检查。
  String? _resolveExistingSinglePath(String raw) {
    var s = raw.trim();
    if (s.isEmpty) return null;
    // 单个路径不含换行；多行文本/多段内容不转换。
    if (s.contains('\n') || s.contains('\r')) return null;
    // 去掉一对包裹引号（部分终端/复制来源会给含空格路径加引号）。
    if (s.length >= 2 &&
        ((s.startsWith('"') && s.endsWith('"')) ||
            (s.startsWith("'") && s.endsWith("'")))) {
      s = s.substring(1, s.length - 1).trim();
    }
    // Finder/浏览器复制的文件 URL（file:///...）转本地路径。
    if (s.startsWith('file://')) {
      try {
        s = Uri.parse(s).toFilePath();
      } catch (_) {
        return null;
      }
    }
    if (s.isEmpty) return null;

    // 相对路径相对工作区根解析；无工作区根时退回相对进程 CWD。
    final root = _workspace?.rootPath;
    if (!p.isAbsolute(s) && root != null && root.isNotEmpty) {
      s = p.normalize(p.join(root, s));
    } else {
      s = p.normalize(s);
    }

    try {
      final type = FileSystemEntity.typeSync(s);
      if (type == FileSystemEntityType.file ||
          type == FileSystemEntityType.directory) {
        return s;
      }
    } catch (_) {}
    return null;
  }

  /// F11：仅当剪贴板无文本（大概率是图片）时读取图片附件——文本粘贴
  /// 已交还 TextField 原生通道，此方法只做图片兜底，不再吞文本。
  Future<void> _pasteImageIfClipboardHasNoText() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      if ((data?.text ?? '').isNotEmpty) return; // 原生粘贴已处理文本
      // 无文本剪贴板不会触发文本 formatter 消费武装标记，在此解除，避免
      // 残留到下一次普通输入（纯图片粘贴由下方图片附件兜底处理）。
      _pastePathArmed = false;
      final pasted = await readClipboardImage();
      if (!mounted) return;
      if (pasted == null) return;
      panelSetState(() {
        _images.add(
          _PendingImage(
            bytes: pasted.bytes,
            mime: pasted.mime,
            dataUrl: pasted.dataUrl,
          ),
        );
        // 粘贴堆积上限 5 张：此前无上限，多次粘贴 8MB 叠加爆内存。
        while (_images.length > 5) {
          _images.removeAt(0);
        }
      });
    } catch (_) {}
  }
}
