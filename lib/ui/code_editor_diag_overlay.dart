part of 'code_editor.dart';

/// 诊断覆盖层：行内波浪线（error/warning/info/hint 四色 squiggle）+
/// hover 诊断卡片。对标 VS Code 的行内诊断呈现——此前编辑器内只有
/// gutter 圆点，消息体只在问题面板可见，用户须对照行号往返查看。
///
/// 几何口径与 ghost 覆盖层同源：行号 × 固定行高（12.5×1.55）+ 等宽
/// 字符宽实测（Menlo），gutter 宽经 _gutterKey 实测、滚动偏移经
/// _editorScroll 读取。覆盖层全部 IgnorePointer，不挡编辑交互。
extension CodeEditorDiagOverlay on CodeEditorPaneState {
  /// 编辑器文本度量（与 code_editor style / ghost 测量同口径）。
  static const double diagFontSize = 12.5;
  static const double diagLineHeight = 12.5 * 1.55;

  /// 单文件波浪线段上限（防异常多诊断文件铺爆 widget 树）。
  static const int _maxSquiggleSegments = 300;

  /// 单条诊断最多渲染的行段数（病态超长 range 截断）。
  static const int _maxSquiggleLinesPerDiagnostic = 4;

  /// Menlo 等宽字符宽：一次实测缓存（编辑器全文 Menlo 12.5 等宽，
  /// 列→像素换算 = 列差 × 字符宽，与 ghost 的逐行 TextPainter 测量
  /// 等价但 O(1)）。
  double _diagCharWidth() {
    final cached = _monoCharWidth;
    if (cached != null && cached > 0) return cached;
    final tp = TextPainter(
      text: const TextSpan(
        text: 'M',
        style: TextStyle(
          fontFamily: 'Menlo',
          fontSize: diagFontSize,
          height: 1.55,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    final w = tp.width;
    tp.dispose();
    _monoCharWidth = w;
    return w;
  }

  /// 当前文件的诊断列表（已跨 source 去重）。
  List<IdeDiagnostic> _fileDiagnostics() {
    final store = _diagnostics ?? DiagnosticsScope.maybeOf(context);
    if (store == null) return const [];
    return store.diagnosticsOf(widget.path);
  }

  /// 诊断覆盖层 widget 列表（Stack 直接子级，Positioned 定位）。
  List<Widget> _diagnosticOverlayWidgets(BuildContext context) {
    _diagOverlayVisible = false;
    if (widget.readOnly) return const [];
    final diags = _fileDiagnostics();
    final widgets = <Widget>[];
    if (diags.isNotEmpty) {
      widgets.addAll(_squiggleWidgets(context, diags));
    }
    final hover = _diagnosticHoverCard(context, diags);
    if (hover != null) widgets.add(hover);
    return widgets;
  }

  /// 波浪线：按诊断 range 逐行段渲染 squiggle（可见行窗外剔除）。
  List<Widget> _squiggleWidgets(
    BuildContext context,
    List<IdeDiagnostic> diags,
  ) {
    final colors = IdeColors.of(context);
    final lines = _controller.codeLines;
    if (lines.isEmpty) return const [];
    // build 期间不得读 context.size（首帧未 layout 即断言），用帧末实测缓存。
    final gutterW = _gutterWidth;
    final vOff = _editorScroll.verticalScroller.hasClients
        ? _editorScroll.verticalScroller.offset
        : 0.0;
    final hOff = _editorScroll.horizontalScroller.hasClients
        ? _editorScroll.horizontalScroller.offset
        : 0.0;
    final charW = _diagCharWidth();
    // 可见行窗（滚动偏移+视口高）：窗外诊断不建 widget。
    final pos = _editorScroll.verticalScroller.hasClients
        ? _editorScroll.verticalScroller.position
        : null;
    final firstLine = pos == null ? 0 : (vOff / diagLineHeight).floor();
    final lastLine = pos == null
        ? 1 << 30
        : ((vOff + pos.viewportDimension) / diagLineHeight).ceil() + 1;
    final maxLine = lines.length - 1;
    final out = <Widget>[];
    var segments = 0;
    for (final d in diags) {
      if (segments >= _maxSquiggleSegments) break;
      final startL = d.startLine.clamp(0, maxLine);
      var endL = d.endLine.clamp(0, maxLine);
      if (endL - startL + 1 > _maxSquiggleLinesPerDiagnostic) {
        endL = startL + _maxSquiggleLinesPerDiagnostic - 1;
      }
      if (endL < firstLine || startL > lastLine) continue;
      final color = _diagSeverityColor(d.severity, colors);
      for (var l = startL; l <= endL; l++) {
        final lineLen = lines[l].text.length;
        final from = (l == startL ? d.startChar : 0).clamp(0, lineLen);
        final to = (l == endL ? d.endChar : lineLen).clamp(from, lineLen);
        if (to <= from) continue;
        segments++;
        out.add(
          Positioned(
            left: gutterW + 4 + from * charW - hOff,
            top: (l + 1) * diagLineHeight - 4 - vOff,
            child: IgnorePointer(
              child: _DiagnosticSquiggle(
                width: (to - from) * charW,
                color: color,
              ),
            ),
          ),
        );
      }
    }
    if (out.isNotEmpty) _diagOverlayVisible = true;
    return out;
  }

  Color _diagSeverityColor(DiagnosticSeverity s, IdeColors colors) {
    switch (s) {
      case DiagnosticSeverity.error:
        return colors.statusError;
      case DiagnosticSeverity.warning:
        return colors.statusWarn;
      case DiagnosticSeverity.info:
        return colors.statusInfo;
      case DiagnosticSeverity.hint:
        return colors.textMuted;
    }
  }

  // ——— hover 命中与卡片 ———

  /// 指针移动（Listener translucent，不拦截编辑器事件）：30ms 防抖后
  /// 解算命中诊断；**仅命中结果变化时**更新（卡片锚定诊断不随鼠标走，
  /// 避免 hover 期间每像素重建整编辑器）。拖选中（按键按住）清卡片。
  void _onDiagPointerMove(PointerEvent event) {
    _lastGlobalPointer = event.position;
    if (event.buttons != 0) {
      if (_diagHoverHit != null) {
        _diagHoverDebounce?.cancel();
        editorSetState(() {
          _diagHoverHit = null;
          _diagHoverAnchor = null;
        });
      }
      return;
    }
    final local = event.localPosition;
    _diagHoverDebounce?.cancel();
    _diagHoverDebounce = Timer(const Duration(milliseconds: 30), () {
      if (!mounted) return;
      final hit = _resolveDiagnosticHitAt(local);
      final current = _diagHoverHit;
      if (hit == null && current == null) return; // 无命中变化：零重建。
      if (hit != null && current != null && _sameDiagnostic(hit, current)) {
        return; // 同一诊断：卡片保持锚定，不跟随鼠标。
      }
      editorSetState(() {
        _diagHoverHit = hit;
        _diagHoverAnchor = hit == null ? null : local + const Offset(14, 18);
      });
    });
  }

  void _onDiagPointerExit(PointerExitEvent event) {
    _diagHoverDebounce?.cancel();
    if (_diagHoverHit == null) return;
    if (!mounted) {
      _diagHoverHit = null;
      _diagHoverAnchor = null;
      return;
    }
    editorSetState(() {
      _diagHoverHit = null;
      _diagHoverAnchor = null;
    });
  }

  /// Stack 局部坐标 →（行,列）→ 覆盖该位置的诊断（无则 null）。
  IdeDiagnostic? _resolveDiagnosticHitAt(Offset local) {
    final lines = _controller.codeLines;
    if (lines.isEmpty) return null;
    // build 期间不得读 context.size（首帧未 layout 即断言），用帧末实测缓存。
    final gutterW = _gutterWidth;
    final vOff = _editorScroll.verticalScroller.hasClients
        ? _editorScroll.verticalScroller.offset
        : 0.0;
    final hOff = _editorScroll.horizontalScroller.hasClients
        ? _editorScroll.horizontalScroller.offset
        : 0.0;
    final charW = _diagCharWidth();
    final line = ((local.dy + vOff) / diagLineHeight).floor();
    if (line < 0 || line >= lines.length) return null;
    final col = ((local.dx - gutterW - 4 + hOff) / charW).floor();
    if (col < 0) return null;
    final clampedCol = col.clamp(0, lines[line].text.length);
    for (final d in _fileDiagnostics()) {
      if (_diagnosticCovers(d, line, clampedCol)) return d;
    }
    return null;
  }

  /// 命中判定（store 更新前后同一问题的等价性）：行/列/消息/错误码全等。
  static bool _sameDiagnostic(IdeDiagnostic a, IdeDiagnostic b) {
    return a.startLine == b.startLine &&
        a.startChar == b.startChar &&
        a.message == b.message &&
        a.code == b.code;
  }

  /// hover 卡片：build 时校验命中条目仍存在于当前诊断列表（store 更新
  /// 后旧条目自然失效不渲染）。
  Widget? _diagnosticHoverCard(
    BuildContext context,
    List<IdeDiagnostic> diags,
  ) {
    final hit = _diagHoverHit;
    final anchor = _diagHoverAnchor;
    if (hit == null || anchor == null || diags.isEmpty) return null;
    // 陈旧校验：命中条目已不在当前列表（诊断被修复/更新）即不渲染。
    IdeDiagnostic? live;
    for (final d in diags) {
      if (_sameDiagnostic(d, hit)) {
        live = d;
        break;
      }
    }
    if (live == null) return null;
    final colors = IdeColors.of(context);
    final root = _workspace?.rootPath;
    final rel = root != null && p.isWithin(root, hit.filePath)
        ? p.relative(hit.filePath, from: root)
        : p.basename(hit.filePath);
    final code = hit.code ?? '';
    final location =
        '$rel:${hit.displayLine}:${hit.displayColumn}'
        '${code.isNotEmpty ? ' · $code' : ''}';
    return Positioned.fill(
      child: IgnorePointer(
        child: CustomSingleChildLayout(
          delegate: DiagnosticHoverCardDelegate(anchor),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Material(
              color: colors.panelElevated,
              elevation: 6,
              borderRadius: BorderRadius.circular(8),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: colors.border),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      hit.message,
                      maxLines: 6,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: _diagSeverityColor(hit.severity, colors),
                        fontSize: 12,
                        height: 1.45,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '$location · ${hit.source}',
                      style: TextStyle(
                        color: colors.textMuted,
                        fontSize: 10.5,
                        fontFamily: 'Menlo',
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 诊断 range 是否覆盖（行,列）：跨行诊断中间行全覆盖，首尾行按列。
  static bool _diagnosticCovers(IdeDiagnostic d, int line, int col) {
    if (line < d.startLine || line > d.endLine) return false;
    if (line == d.startLine && line == d.endLine) {
      return col >= d.startChar && col <= d.endChar;
    }
    if (line == d.startLine) return col >= d.startChar;
    if (line == d.endLine) return col <= d.endChar;
    return true;
  }
}

/// 诊断 hover 卡边缘钳制（纯函数）：卡片按锚点向右下生长，靠右/下边缘时
/// 向左/上收（留 8px 边距）；翻转后仍越界（卡片大于视口）贴硬边 0；
/// 不溢出时锚点原样返回（锚点 0,0 不被移动）。
Offset clampDiagnosticHoverPosition(Size viewport, Size card, Offset anchor) {
  const margin = 8.0;
  var dx = anchor.dx;
  var dy = anchor.dy;
  if (dx + card.width > viewport.width - margin) {
    dx = viewport.width - card.width - margin;
  }
  if (dy + card.height > viewport.height - margin) {
    dy = viewport.height - card.height - margin;
  }
  if (dx < 0) dx = 0;
  if (dy < 0) dy = 0;
  return Offset(dx, dy);
}

/// hover 卡布局代理：把实测卡片尺寸与 Stack 视口交给
/// [clampDiagnosticHoverPosition] 钳制，无需 GlobalKey/帧末 setState。
class DiagnosticHoverCardDelegate extends SingleChildLayoutDelegate {
  DiagnosticHoverCardDelegate(this.anchor);

  final Offset anchor;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      constraints.loosen();

  @override
  Offset getPositionForChild(Size size, Size childSize) =>
      clampDiagnosticHoverPosition(size, childSize, anchor);

  @override
  bool shouldRelayout(DiagnosticHoverCardDelegate oldDelegate) =>
      oldDelegate.anchor != anchor;
}

/// 单段波浪线（squiggle）：zigzag 路径，1px 描边，高 4px 贴行底。
class _DiagnosticSquiggle extends StatelessWidget {
  const _DiagnosticSquiggle({required this.width, required this.color});

  final double width;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: Size(width, 4),
      painter: _DiagnosticSquigglePainter(color),
    );
  }
}

class _DiagnosticSquigglePainter extends CustomPainter {
  _DiagnosticSquigglePainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0) return;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0
      ..strokeJoin = StrokeJoin.round;
    final path = Path();
    const seg = 3.0; // 半周期宽
    const up = 0.75;
    const down = 2.75;
    var x = 0.0;
    var high = true;
    path.moveTo(0, up);
    while (x < size.width) {
      x += seg;
      high = !high;
      path.lineTo(x > size.width ? size.width : x, high ? up : down);
    }
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _DiagnosticSquigglePainter oldDelegate) =>
      oldDelegate.color != color;
}
