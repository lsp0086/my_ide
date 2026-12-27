part of 'code_editor.dart';

/// 行级编辑操作（⌘⇧K 删除当前行 / ⌘⇧L 选中当前行）。
///
/// 走 [CodeLineEditingController.replaceSelection] 同一条编辑入口：可撤销、
/// 触发 dirty 与 checkpoint user-edit 记账，和手打完全同路径——不绕过
/// 编辑器模型直接改文本。
extension CodeEditorEditOps on CodeEditorPaneState {
  /// ⌘⇧K：删除光标所在整行（含行尾换行）。
  /// - 非末行：删 [li,0) → [li+1,0)，即整行连带换行；
  /// - 末行且存在上一行：删上一行行尾换行 → 本行行尾，避免留下空行；
  /// - 单行文件：清空整行内容（保留一个空行，与 VS Code 同观感）。
  /// 删后光标回到被删行位置（下一行行首）。
  void deleteCurrentLine() {
    if (widget.readOnly) return;
    final lines = _controller.codeLines;
    if (lines.isEmpty) return;
    final sel = _controller.selection;
    final total = lines.length;
    final li = sel.extentIndex.clamp(0, total - 1);
    final CodeLineSelection range;
    if (total == 1) {
      range = CodeLineSelection(
        baseIndex: 0,
        baseOffset: 0,
        extentIndex: 0,
        extentOffset: lines.first.text.length,
      );
    } else if (li >= total - 1) {
      final prevLen = lines[total - 2].text.length;
      range = CodeLineSelection(
        baseIndex: total - 2,
        baseOffset: prevLen,
        extentIndex: total - 1,
        extentOffset: lines[total - 1].text.length,
      );
    } else {
      range = CodeLineSelection(
        baseIndex: li,
        baseOffset: 0,
        extentIndex: li + 1,
        extentOffset: 0,
      );
    }
    _dismissInlineSuggestion();
    _controller.replaceSelection('', range);
    _focusNode.requestFocus();
  }

  /// 章节跳转（Markdown 面包屑末段下拉用）：光标落到第 [line] 行行首，
  /// 并把该行居中/拉入可视区，最后把焦点交回编辑器。
  ///
  /// 与 [selectCurrentLine] 同一入口改选区：只折叠光标、不选内容，避免跳转
  /// 后再打字把整行标题覆盖掉。
  void jumpToHeadingLine(int line) {
    final lines = _controller.codeLines;
    if (lines.isEmpty) return;
    final li = line.clamp(0, lines.length - 1);
    _dismissInlineSuggestion();
    _controller.selection = CodeLineSelection(
      baseIndex: li,
      baseOffset: 0,
      extentIndex: li,
      extentOffset: 0,
    );
    // 目标行可能远在可视区外：不可见才居中，避免短距离跳转时画面整体抖动。
    _editorScroll.makeCenterIfInvisible(
      CodeLinePosition(index: li, offset: 0),
    );
    _focusNode.requestFocus();
  }

  /// ⌘⇧L：选中光标所在整行（不含换行）。
  void selectCurrentLine() {
    final lines = _controller.codeLines;
    if (lines.isEmpty) return;
    final sel = _controller.selection;
    final li = sel.extentIndex.clamp(0, lines.length - 1);
    _dismissInlineSuggestion();
    _controller.selection = CodeLineSelection(
      baseIndex: li,
      baseOffset: 0,
      extentIndex: li,
      extentOffset: lines[li].text.length,
    );
    _focusNode.requestFocus();
  }
}
