part of 'code_editor.dart';

/// H16：LSP documentColor 内联色块——对已打开文件向「已在运行」的语言
/// 服务发 textDocument/documentColor，在颜色字面量所在行内联渲染小色块。
/// 复用 ghost-text 同一套 Stack 覆盖层机制（IgnorePointer，不挡编辑）。
/// 无 LSP（未启动/不支持该方法/请求失败）时不渲染、不报错——色块只做
/// 增强展示，绝不因装饰链路干扰编辑主链。
extension CodeEditorColors on CodeEditorPaneState {
  /// 编辑/加载后防抖重取：didChange 同步有 300ms 节流，这里取更长
  /// 防抖让服务端先拿到新文档再查颜色。
  void _scheduleDocumentColors() {
    _documentColorDebounce?.cancel();
    if (widget.readOnly) return;
    _documentColorDebounce = Timer(
      const Duration(milliseconds: 600),
      _requestDocumentColors,
    );
  }

  /// 只复用「已在运行」的 client（peekRunningClient 不启动新进程、不触发
  /// 语言包下载征询）——语言包未装/未同意时保持零副作用（无色块、无弹窗）。
  Future<void> _requestDocumentColors() async {
    if (!mounted || widget.readOnly) return;
    final root = _workspace?.rootPath;
    if (root == null) {
      _clearDocumentColors();
      return;
    }
    final text = _controller.text;
    if (text == _lastColorRequestText && _documentColors.isNotEmpty) {
      return; // 文本未变（仅光标/选区移动）不重发。
    }
    final spec = DefinitionService.instance.specForExtension(
      p.extension(widget.path).toLowerCase(),
    );
    if (spec == null) {
      _clearDocumentColors();
      return;
    }
    final client = DefinitionService.instance.peekRunningClient(spec, root);
    if (client == null) {
      _clearDocumentColors();
      return;
    }
    final pathAtRequest = widget.path;
    _lastColorRequestText = text;
    try {
      final colors = await client.documentColor(filePath: widget.path);
      if (!mounted || widget.path != pathAtRequest) return;
      editorSetState(() => _documentColors = colors);
    } catch (_) {
      // 回包失败保底：清空不残留旧色块，也不打扰编辑（不抛错）。
      if (!mounted || widget.path != pathAtRequest) return;
      _clearDocumentColors();
    }
  }

  void _clearDocumentColors() {
    if (_documentColors.isEmpty && _lastColorRequestText == null) return;
    editorSetState(() {
      _documentColors = const [];
      _lastColorRequestText = null;
    });
  }

  /// 换文件/重载时清空色块与文本指纹（_load 的重置块调用）。
  void _resetDocumentColorsForLoad() {
    _documentColorDebounce?.cancel();
    _documentColors = const [];
    _lastColorRequestText = null;
  }

  /// 覆盖层组件：每个颜色字面量一个圆角色块，画在字面量紧前方（列号
  /// 靠近行首放不下时画在字面量紧后方）。坐标口径与 ghost-text 一致：
  /// gutter 实测宽 + 4px 左 padding ± 滚动偏移。
  List<Widget> _documentColorSwatchWidgets() {
    if (_documentColors.isEmpty) return const [];
    // E64 背景：wordWrap 开启时同款坐标口径失效（色块错位）——本编辑器
    // 固定不软换行（不做项移除），失效模式不存在。
    final colors = IdeColors.of(context);
    // build 期间不得读 context.size（首帧未 layout 即断言），用帧末实测缓存。
    final gutterW = _gutterWidth;
    final vOff = _editorScroll.verticalScroller.hasClients
        ? _editorScroll.verticalScroller.offset
        : 0.0;
    final hOff = _editorScroll.horizontalScroller.hasClients
        ? _editorScroll.horizontalScroller.offset
        : 0.0;
    final widgets = <Widget>[];
    for (var i = 0; i < _documentColors.length; i++) {
      final c = _documentColors[i];
      if (c.line < 0 || c.line >= _controller.codeLines.length) continue;
      final lineText = _controller.codeLines[c.line].text;
      final start = c.startChar.clamp(0, lineText.length);
      final end = c.endChar.clamp(start, lineText.length);
      if (end <= start) continue;
      final startX = _inlinePrefixWidth(lineText, start);
      final endX = _inlinePrefixWidth(lineText, end);
      const swatchSize = 10.0;
      final left = startX >= swatchSize + 4
          ? startX - swatchSize - 2
          : endX + 3;
      widgets.add(
        Positioned(
          key: ValueKey('doc-color-${c.line}-$start'),
          left: gutterW + 4 + left - hOff,
          top:
              c.line * _editorLineHeight -
              vOff +
              (_editorLineHeight - swatchSize) / 2,
          child: IgnorePointer(
            child: ExcludeSemantics(
              child: Container(
                width: swatchSize,
                height: swatchSize,
                decoration: BoxDecoration(
                  color: Color(c.argb),
                  borderRadius: BorderRadius.circular(2.5),
                  border: Border.all(color: colors.borderStrong, width: 1),
                ),
              ),
            ),
          ),
        ),
      );
    }
    return widgets;
  }
}

/// 编辑器行高（字号 12.5 × 行高 1.55，与 ghost-text 测量口径一致）。
const double _editorLineHeight = 12.5 * 1.55;

/// 行内前缀宽度缓存（D1）：滚动期反复测量同行同列此前每次新建
/// TextPainter.layout()。以 (行文本,列) 为键缓存宽度（有界 512），
/// 文档内容变化时新行文本自然不命中，无需手动失效。
final Map<(String, int), double> _inlinePrefixWidthCache = {};

/// 行内前缀宽度测量（等宽 Menlo 12.5，ghost/多光标/色块共用）。
double _inlinePrefixWidth(String lineText, int col) {
  final clamped = col.clamp(0, lineText.length);
  if (clamped <= 0) return 0;
  final cacheKey = (lineText, clamped);
  final cached = _inlinePrefixWidthCache[cacheKey];
  if (cached != null) return cached;
  final tp = TextPainter(
    text: TextSpan(
      text: lineText.substring(0, clamped),
      style: const TextStyle(fontFamily: 'Menlo', fontSize: 12.5, height: 1.55),
    ),
    textDirection: TextDirection.ltr,
  )..layout();
  final w = tp.width;
  tp.dispose();
  if (_inlinePrefixWidthCache.length >= 512) {
    _inlinePrefixWidthCache.remove(_inlinePrefixWidthCache.keys.first);
  }
  _inlinePrefixWidthCache[cacheKey] = w;
  return w;
}
