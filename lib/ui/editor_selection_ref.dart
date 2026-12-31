import 'package:path/path.dart' as p;

/// 编辑器选区引用：「选中一段文字 → 添加到对话」的载荷。
///
/// 为什么单独一个小库而不是塞进 code_editor.dart：编辑器（`CodeEditorPaneState`）
/// 与对话面板（`_AiPanelState`）不在同一个 part 树里，两边都要用这个类型，
/// 又不能互相 import（环）。这里只放数据 + 一个静态回调桥。
class EditorSelectionRef {
  const EditorSelectionRef({
    required this.path,
    required this.displayPath,
    required this.insideWorkspace,
    required this.startLine,
    required this.endLine,
    required this.text,
  });

  /// 绝对路径（读盘/工具调用口径）。
  final String path;

  /// 展示路径：工作区内收敛为相对路径。
  final String displayPath;

  final bool insideWorkspace;

  /// 1-based，闭区间。
  final int startLine;
  final int endLine;

  /// 选中的原文（已按行归一，行尾不带换行）。
  final String text;

  int get lineCount => endLine < startLine ? 0 : endLine - startLine + 1;

  /// 文件名（不带目录）：输入区小 chip 只显示它 + 行号，宽度才收得住。
  String get name {
    final segs = displayPath.split('/').where((s) => s.isNotEmpty);
    return segs.isEmpty ? displayPath : segs.last;
  }

  /// `a.dart:12–20`；单行只写一个行号。
  String get locationLabel => startLine == endLine
      ? '$displayPath:$startLine'
      : '$displayPath:$startLine–$endLine';

  /// chip 第二行：选中内容的首个非空行（压缩空白），给用户"是什么文字"。
  String get previewLine {
    for (final line in text.split('\n')) {
      final t = line.trim();
      if (t.isNotEmpty) return t.length > 120 ? '${t.substring(0, 120)}…' : t;
    }
    return '';
  }

  /// 去重键：同文件同范围视为同一段选区。
  String get refId => '$path:$startLine:$endLine';

  /// 进上下文的文本：用户可能一次选中整份大文件，直接内联会把请求撑爆。
  /// 超 8000 字符保留头尾（选区首尾通常是"从这到那"的边界），中间给一句
  /// 截断说明，让模型知道该用 read_file 补。
  String get contextText {
    const limit = 8000;
    final runes = text.runes.toList(growable: false);
    if (runes.length <= limit) return text;
    final head = String.fromCharCodes(runes.take(limit - 1200));
    final tail = String.fromCharCodes(runes.skip(runes.length - 1000));
    return '$head\n…（中间已截断：选区原文共 ${runes.length} 字符，需要完整内容请用 read_file）…\n$tail';
  }

  /// 「第 12 行」/「第 12–20 行」。
  String get lineLabel =>
      startLine == endLine ? '第 $startLine 行' : '第 $startLine–$endLine 行';

  bool get isEmpty => text.trim().isEmpty;

  /// 从绝对路径 + 工作区根构造（工作区根为空/区外 → displayPath = path）。
  static EditorSelectionRef? build({
    required String path,
    String? rootPath,
    required int startLine,
    required int endLine,
    required String text,
  }) {
    if (text.trim().isEmpty) return null;
    final start = startLine < 1 ? 1 : startLine;
    final end = endLine < start ? start : endLine;
    var inside = false;
    var display = path;
    if (rootPath != null && rootPath.isNotEmpty) {
      final rel = p.relative(path, from: rootPath);
      inside = !rel.startsWith('..') && !p.isAbsolute(rel);
      if (inside) display = rel;
    }
    return EditorSelectionRef(
      path: path,
      displayPath: display,
      insideWorkspace: inside,
      startLine: start,
      endLine: end,
      text: text,
    );
  }
}

/// 编辑器 → 对话面板的桥：编辑器只负责产出选区快照，谁来消费由壳登记。
///
/// 与 `CodeEditorMenuEditTarget` 同套路（同一时刻只有一个对话面板），不用
/// ValueNotifier：读取发生在点击/按键那一刻，只要最新值。
class EditorSelectionBridge {
  EditorSelectionBridge._();

  /// 由对话面板登记：把选区加进输入区（凭空 no-op 视为失败）。
  static bool Function(EditorSelectionRef ref)? onAddToChat;

  /// 把选区交给对话面板；无消费者（面板已卸载）返回 false。
  static bool addToChat(EditorSelectionRef ref) {
    final handler = onAddToChat;
    if (handler == null) return false;
    return handler(ref);
  }

  /// 面板卸载时注销：只清自己登记的那份。
  static void release(bool Function(EditorSelectionRef ref) handler) {
    if (identical(onAddToChat, handler)) onAddToChat = null;
  }
}
