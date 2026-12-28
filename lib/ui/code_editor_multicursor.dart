part of 'code_editor.dart';

/// H15：单文件多光标编辑。
///
/// 取舍说明（re_editor 0.10.0 内核为单 CodeLineSelection，无原生多选区）：
/// - 主光标始终是 `controller.selection`，副光标存 `_extraCursors`；
/// - 编辑走 `replaceSelection(text, 光标选区)` 逐光标套用，自底向上处理
///   保证未处理（更靠上）光标偏移不被位移；整轮包在一个
///   `runRevocableOp` 里合并为单条撤销记录；
/// - 副光标/副选区经 Stack 覆盖层绘制（与 ghost-text 同一套坐标口径，
///   等宽字体估算，误差 ≤ 一个字符宽）；
/// - 输入经 HardwareKeyboard 全局 handler 拦截（与 ghost Tab/Esc 抢占同
///   机制），多光标激活期间 IME 组合输入不可用（裸键直插），Esc/方向键
///   /普通点击即退出；
/// - 多光标激活期间暂停 inline 补全建议（见 code_editor_inline 门控）。
extension CodeEditorMultiCursor on CodeEditorPaneState {
  /// 多光标是否可用：只读 pane / 大文件窗口未解锁 / 加载中不可用。
  bool get _multiCursorEditable =>
      !widget.readOnly && !(_isLargeFile && !_largeFileEditMode) && !_loading;

  bool get _altModifierPressed {
    final pressed = HardwareKeyboard.instance.logicalKeysPressed;
    return pressed.contains(LogicalKeyboardKey.alt) ||
        pressed.contains(LogicalKeyboardKey.altLeft) ||
        pressed.contains(LogicalKeyboardKey.altRight);
  }

  /// 多光标键处理（_onHardwareKey 内、ghost/goto 逻辑之前调用）。
  /// 返回 true 表示事件已消费（不进 IME、不落 re_editor 单光标路径）。
  bool _handleMultiCursorKey(KeyEvent event) {
    final down = event is KeyDownEvent || event is KeyRepeatEvent;
    // Cmd/Ctrl+D：选词加光标——无副光标时首次按下即进入多光标。
    if (down &&
        event.logicalKey == LogicalKeyboardKey.keyD &&
        _gotoModifierPressed) {
      _addNextOccurrenceCursor();
      return true;
    }
    if (_extraCursors.isEmpty) return false;
    if (!down) return false;
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      _exitMultiCursor();
      return true;
    }
    // 带 Ctrl/Cmd/Alt 的组合键（复制/撤销等快捷键）放行，不逐光标插入。
    if (_gotoModifierPressed || _altModifierPressed) return false;
    if (event.logicalKey == LogicalKeyboardKey.backspace) {
      _applyMultiCursorBackspace();
      return true;
    }
    if (event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter) {
      _applyMultiCursorInsert('\n');
      return true;
    }
    final ch = _multiCursorPrintableCharOf(event);
    if (ch != null) {
      _applyMultiCursorInsert(ch);
      return true;
    }
    // 方向键/翻页/行首行尾：退出多光标，主光标移动交还编辑器。
    // LogicalKeyboardKey 重载 ==（带诊断位），不得进 const 集合。
    final moveKeys = {
      LogicalKeyboardKey.arrowLeft,
      LogicalKeyboardKey.arrowRight,
      LogicalKeyboardKey.arrowUp,
      LogicalKeyboardKey.arrowDown,
      LogicalKeyboardKey.home,
      LogicalKeyboardKey.end,
      LogicalKeyboardKey.pageUp,
      LogicalKeyboardKey.pageDown,
    };
    if (moveKeys.contains(event.logicalKey)) {
      _exitMultiCursor();
      return false;
    }
    return false;
  }

  /// 可打印字符解析：真实平台事件优先用 character；测试模拟事件
  /// （character 为空）退回单字符 keyLabel（按 Shift 态定大小写）。
  String? _multiCursorPrintableCharOf(KeyEvent event) {
    final character = event.character;
    if (character != null &&
        character.isNotEmpty &&
        character.codeUnits.every((c) => c >= 0x20 && c != 0x7F)) {
      return character;
    }
    if (event.logicalKey == LogicalKeyboardKey.space) return ' ';
    final label = event.logicalKey.keyLabel;
    if (label.length == 1) {
      return HardwareKeyboard.instance.isShiftPressed
          ? label
          : label.toLowerCase();
    }
    return null;
  }

  /// Alt+Click（覆盖层 onPointerDown）：解析点击处行列并加/减光标。
  void _onAltClickDown(PointerDownEvent event) {
    // E64 背景：软换行下 y/行高算出的逻辑行与实际视觉行系统性错位
    // （Alt+Click 落错行）——本编辑器不提供软换行（不做项移除），
    // 该失效模式不存在。
    final pos = _lineColumnForLocalOffset(event.localPosition);
    if (pos == null) return;
    _addCursorAt(CodeLineSelection.collapsed(index: pos.$1, offset: pos.$2));
    _focusNode.requestFocus();
  }

  /// 覆盖层局部坐标 → (行, 列)。坐标口径与 ghost-text 一致：行 = y/行高
  /// （± 纵滚动），列 = TextPainter.getPositionForOffset（± 横滚动、扣
  /// gutter 与左 padding）。本编辑器固定不软换行（不做项移除），逻辑行即
  /// 视觉行，换算精确。
  (int, int)? _lineColumnForLocalOffset(Offset local) {
    final lines = _controller.codeLines;
    if (lines.isEmpty) return null;
    final vOff = _editorScroll.verticalScroller.hasClients
        ? _editorScroll.verticalScroller.offset
        : 0.0;
    final hOff = _editorScroll.horizontalScroller.hasClients
        ? _editorScroll.horizontalScroller.offset
        : 0.0;
    // build 期间不得读 context.size（首帧未 layout 即断言），用帧末实测缓存。
    final gutterW = _gutterWidth;
    final line = ((local.dy + vOff) / _editorLineHeight).floor().clamp(
      0,
      lines.length - 1,
    );
    final lineText = lines[line].text;
    final tp = TextPainter(
      text: TextSpan(
        text: lineText,
        style: const TextStyle(
          fontFamily: 'Menlo',
          fontSize: 12.5,
          height: 1.55,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    final x = local.dx - gutterW - 4 + hOff;
    final col = tp.getPositionForOffset(Offset(x, 0)).offset;
    tp.dispose();
    return (line, col.clamp(0, lineText.length));
  }

  /// 加/减光标（Alt+Click 同一入口）：
  /// - 点在空白处 → 加副光标；
  /// - 点在已有副光标上 → 移除该副光标；
  /// - 点在主光标上且存在副光标 → 首个副光标升主（原主移除）。
  void _addCursorAt(CodeLineSelection sel) {
    if (!_multiCursorEditable) return;
    _dismissInlineSuggestion();
    final primary = _controller.selection;
    if (sel == primary) {
      if (_extraCursors.isEmpty) return;
      final promoted = _extraCursors.first;
      _setExtraCursors(_extraCursors.sublist(1));
      _controller.selection = promoted;
      return;
    }
    if (_extraCursors.contains(sel)) {
      _setExtraCursors(
        _extraCursors.where((c) => c != sel).toList(growable: false),
      );
      return;
    }
    _setExtraCursors([..._extraCursors, sel]);
  }

  /// Cmd+D：选词加光标。折叠光标 → 先选中所在词（VS Code 首按语义）；
  /// 已有词选区 → 主光标改选下一个相同词出现处，原主光标降为副光标。
  /// 同词判定带词边界（纯词字符时）；找不到下一个出现处为 no-op。
  void _addNextOccurrenceCursor() {
    if (!_multiCursorEditable) return;
    final lines = _controller.codeLines;
    if (lines.isEmpty) return;
    final sel = _controller.selection;
    String word;
    var anchorLine = 0;
    var anchorCol = 0;
    if (!sel.isCollapsed && sel.isSameLine) {
      final lineText = lines[sel.startIndex].text;
      if (sel.endOffset > lineText.length) return;
      word = lineText.substring(sel.startOffset, sel.endOffset);
      anchorLine = sel.endIndex;
      anchorCol = sel.endOffset;
    } else {
      final line = sel.extentIndex.clamp(0, lines.length - 1);
      final lineText = lines[line].text;
      final col = sel.extentOffset.clamp(0, lineText.length);
      final hit = _multiCursorWordRangeAt(lineText, col);
      if (hit == null) return;
      word = lineText.substring(hit.$1, hit.$2);
      anchorLine = line;
      anchorCol = hit.$2;
    }
    if (word.isEmpty) return;
    final escaped = RegExp.escape(word);
    final pattern = RegExp(
      _multiCursorIsWord(word) ? r'\b' + escaped + r'\b' : escaped,
    );
    for (var l = anchorLine; l < lines.length; l++) {
      final lineText = lines[l].text;
      final from = l == anchorLine ? anchorCol : 0;
      if (from > lineText.length) continue;
      for (final m in pattern.allMatches(lineText, from)) {
        final newSel = CodeLineSelection(
          baseIndex: l,
          baseOffset: m.start,
          extentIndex: l,
          extentOffset: m.end,
        );
        if (newSel == sel || _extraCursors.contains(newSel)) continue;
        _dismissInlineSuggestion();
        // 原主光标降为副光标，新出现处升主（后续 Cmd+D 以它为锚续搜）。
        final demoted = sel;
        _setExtraCursors([..._extraCursors, demoted], against: newSel);
        _controller.selection = newSel;
        _controller.makeCursorVisible();
        return;
      }
    }
  }

  static bool _multiCursorIsWord(String s) =>
      s.isNotEmpty && RegExp(r'^[A-Za-z0-9_$]+$').hasMatch(s);

  /// 光标处的词区间（goto 同款词法）。
  (int, int)? _multiCursorWordRangeAt(String text, int col) {
    if (text.isEmpty) return null;
    final clamped = col.clamp(0, text.length);
    final pattern = RegExp(r'[A-Za-z_$][A-Za-z0-9_$]*');
    for (final m in pattern.allMatches(text)) {
      if (clamped > m.start && clamped <= m.end) return (m.start, m.end);
    }
    return null;
  }

  /// 多光标插入：全部光标（含主）自底向上逐个 replaceSelection，新位置
  /// 取自 replaceSelection 后的 controller.selection（插入文本尾部）。
  /// 整轮包在 runRevocableOp 内 → 单条撤销记录。
  void _applyMultiCursorInsert(String text) {
    _multiCursorApply((cursor) {
      _controller.replaceSelection(text, cursor);
    });
  }

  /// 多光标退格：折叠光标删前一字符（列 0 时并上一行行尾）；
  /// 非折叠（Cmd+D 词选区）整段删除。文档起点处光标原地不动。
  void _applyMultiCursorBackspace() {
    final lines = _controller.codeLines;
    _multiCursorApply((cursor) {
      final range = _multiCursorBackspaceRange(cursor, lines);
      if (range == null) return;
      _controller.replaceSelection('', range);
    });
  }

  CodeLineSelection? _multiCursorBackspaceRange(
    CodeLineSelection cursor,
    CodeLines lines,
  ) {
    if (!cursor.isCollapsed) return cursor;
    final line = cursor.extentIndex;
    final col = cursor.extentOffset;
    if (line < 0 || line >= lines.length) return null;
    if (col > 0) {
      return CodeLineSelection(
        baseIndex: line,
        baseOffset: col - 1,
        extentIndex: line,
        extentOffset: col,
      );
    }
    if (line == 0) return null;
    final prevLen = lines[line - 1].text.length;
    return CodeLineSelection(
      baseIndex: line - 1,
      baseOffset: prevLen,
      extentIndex: line,
      extentOffset: 0,
    );
  }

  /// 逐光标套用公共骨架：自底向上排序 → runRevocableOp 包整轮 →
  /// 回收每个光标的新位置 → 主光标复位 + 副光标整体重设。
  void _multiCursorApply(void Function(CodeLineSelection cursor) op) {
    final primary = _controller.selection;
    final entries = <(CodeLineSelection, bool)>[
      for (final c in _extraCursors) (c, false),
      (primary, true),
    ];
    // 自底向上：同一行内靠后的先处理，靠上光标偏移不被位移。
    entries.sort((a, b) {
      final ai = a.$1.extentIndex;
      final bi = b.$1.extentIndex;
      if (ai != bi) return bi - ai;
      return b.$1.extentOffset - a.$1.extentOffset;
    });
    CodeLineSelection? newPrimary;
    final newExtras = <CodeLineSelection>[];
    _controller.runRevocableOp(() {
      for (final (cursor, isPrimary) in entries) {
        op(cursor);
        final np = _controller.selection;
        if (isPrimary) {
          newPrimary = np;
        } else {
          newExtras.add(np);
        }
      }
    });
    if (newPrimary != null) {
      _controller.selection = newPrimary!;
      _controller.makeCursorVisible();
    }
    _setExtraCursors(newExtras);
  }

  /// 副光标按新文档钳制：行消失丢光标、列越界收敛到行尾（外部队列
  /// 改动——粘贴/撤销/程序替换——之后的保底，_onChanged 调用）。
  void _clampExtraCursors() {
    if (_extraCursors.isEmpty) return;
    final lines = _controller.codeLines;
    if (lines.isEmpty) {
      _exitMultiCursor();
      return;
    }
    final clamped = <CodeLineSelection>[];
    var changed = false;
    for (final c in _extraCursors) {
      if (c.extentIndex >= lines.length) {
        changed = true;
        continue;
      }
      final len = lines[c.extentIndex].text.length;
      if (c.isCollapsed) {
        if (c.extentOffset > len) {
          changed = true;
          clamped.add(
            CodeLineSelection.collapsed(index: c.extentIndex, offset: len),
          );
          continue;
        }
        clamped.add(c);
        continue;
      }
      // 非折叠：仅支持同行选区（Cmd+D 词选区），越界截到行尾。
      if (c.startIndex == c.endIndex &&
          (c.startOffset > len || c.endOffset > len)) {
        changed = true;
        final s = c.startOffset.clamp(0, len);
        final e = c.endOffset.clamp(s, len);
        if (e > s) {
          clamped.add(
            CodeLineSelection(
              baseIndex: c.baseIndex,
              baseOffset: s,
              extentIndex: c.extentIndex,
              extentOffset: e,
            ),
          );
        }
        continue;
      }
      clamped.add(c);
    }
    if (!changed) return;
    if (clamped.isEmpty) {
      _exitMultiCursor();
      return;
    }
    final sorted = [...clamped]..sort(_multiCursorOrder);
    final primary = _controller.selection;
    final deduped = sorted.where((c) => c != primary).toList(growable: false);
    editorSetState(() => _extraCursors = deduped);
  }

  void _exitMultiCursor() {
    if (_extraCursors.isEmpty) return;
    editorSetState(() => _extraCursors = const []);
  }

  void _setExtraCursors(
    List<CodeLineSelection> cursors, {
    CodeLineSelection? against,
  }) {
    final sorted = [...cursors]..sort(_multiCursorOrder);
    // `against` 用于「主选区即将换位」的调用方（Cmd+D 原主降级）：此时
    // _controller.selection 还是旧值，拿它去重会把刚降级的那片直接过滤掉，
    // 表现为 Cmd+D 后副选区全消失、主选区跳到下一处——用户看到的是
    // 「选中的高亮跑到别处，复制出来不是自己选的那片」。
    final primary = against ?? _controller.selection;
    final deduped = sorted.where((c) => c != primary).toList(growable: false);
    // 逐元素比较（listEquals 未导出到本 part 的导入面，避免加依赖）。
    var same = deduped.length == _extraCursors.length;
    if (same) {
      for (var i = 0; i < deduped.length; i++) {
        if (deduped[i] != _extraCursors[i]) {
          same = false;
          break;
        }
      }
    }
    if (same) return;
    editorSetState(() => _extraCursors = deduped);
  }

  static int _multiCursorOrder(CodeLineSelection a, CodeLineSelection b) {
    if (a.extentIndex != b.extentIndex) {
      return a.extentIndex - b.extentIndex;
    }
    return a.extentOffset - b.extentOffset;
  }

  /// 覆盖层组件：副光标画 2px 竖线（key 供回归断言），副选区画半透明
  /// 高亮条（与主选区同色）。坐标口径与 ghost-text 一致。
  List<Widget> _multiCursorOverlayWidgets() {
    if (_extraCursors.isEmpty) return const [];
    // E64 背景：wordWrap 开启时"逻辑行号×固定行高"坐标换算系统性错位
    // （副光标漂移）——本编辑器固定不软换行（不做项移除），无常渲染。
    final accent = IdeColors.of(context).accent;
    // build 期间不得读 context.size（首帧未 layout 即断言），用帧末实测缓存。
    final gutterW = _gutterWidth;
    final vOff = _editorScroll.verticalScroller.hasClients
        ? _editorScroll.verticalScroller.offset
        : 0.0;
    final hOff = _editorScroll.horizontalScroller.hasClients
        ? _editorScroll.horizontalScroller.offset
        : 0.0;
    final widgets = <Widget>[];
    for (var i = 0; i < _extraCursors.length; i++) {
      final c = _extraCursors[i];
      final line = c.extentIndex;
      if (line < 0 || line >= _controller.codeLines.length) continue;
      final lineText = _controller.codeLines[line].text;
      final top = line * _editorLineHeight - vOff;
      if (c.isCollapsed) {
        final col = c.extentOffset.clamp(0, lineText.length);
        final x = gutterW + 4 + _inlinePrefixWidth(lineText, col) - hOff;
        widgets.add(
          Positioned(
            key: ValueKey('multi-cursor-caret-$i'),
            left: x - 1,
            top: top,
            child: IgnorePointer(
              child: ExcludeSemantics(
                child: Container(
                  width: 2,
                  height: _editorLineHeight,
                  color: accent,
                ),
              ),
            ),
          ),
        );
        continue;
      }
      if (!c.isSameLine) continue; // 跨行副选区不支持，只画折叠光标兜底。
      final start = c.startOffset.clamp(0, lineText.length);
      final end = c.endOffset.clamp(start, lineText.length);
      if (end <= start) continue;
      final x1 = gutterW + 4 + _inlinePrefixWidth(lineText, start) - hOff;
      final x2 = gutterW + 4 + _inlinePrefixWidth(lineText, end) - hOff;
      widgets.add(
        Positioned(
          key: ValueKey('multi-cursor-sel-$i'),
          left: x1,
          top: top,
          width: x2 - x1,
          height: _editorLineHeight,
          child: IgnorePointer(
            child: ExcludeSemantics(
              child: ColoredBox(color: accent.withValues(alpha: 0.28)),
            ),
          ),
        ),
      );
    }
    return widgets;
  }
}
