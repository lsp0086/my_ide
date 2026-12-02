part of 'lsp_client.dart';

/// D12：LSP 快速修复模型（codeAction 的结构化子集）——诊断 AI 修复链路
/// 的上下文注入用：标题 + 首条 TextEdit 的位置与改写文本。
class LspQuickFix {
  const LspQuickFix({
    required this.title,
    required this.kind,
    required this.line,
    required this.character,
    required this.endLine,
    required this.endCharacter,
    required this.newText,
  });

  final String title;
  /// CodeActionKind（quickfix/refactor…），缺失为空串。
  final String kind;
  final int line;
  final int character;
  final int endLine;
  final int endCharacter;
  final String newText;

  /// 从 textDocument/codeAction 返回的原始 CodeAction/Command map 解析。
  /// 仅保留带 WorkspaceEdit 且能取出首条 TextEdit 的动作；Command 形态
  /// （title + command，无 edit）返回 null——无改写文本即无注入价值。
  static LspQuickFix? fromCodeAction(dynamic raw) {
    if (raw is! Map) return null;
    final m = Map<String, dynamic>.from(raw);
    final title = '${m['title'] ?? ''}'.trim();
    if (title.isEmpty) return null;
    final edit = _firstTextEdit(m['edit']);
    if (edit == null) return null;
    return LspQuickFix(
      title: title,
      kind: '${m['kind'] ?? ''}'.trim(),
      line: _clampPos(edit['line']),
      character: _clampPos(edit['character']),
      endLine: _clampPos(edit['endLine']),
      endCharacter: _clampPos(edit['endCharacter']),
      newText: edit['newText'] is String ? edit['newText'] as String : '',
    );
  }

  /// WorkspaceEdit 首条 TextEdit 展平为 {line, character, endLine,
  /// endCharacter, newText}；支持 changes（uri→TextEdit[]）与
  /// documentChanges（TextDocumentEdit[]）两种形态，取不到返回 null。
  static Map<String, dynamic>? _firstTextEdit(dynamic editRaw) {
    if (editRaw is! Map) return null;
    final edit = Map<String, dynamic>.from(editRaw);
    final changes = edit['changes'];
    if (changes is Map) {
      for (final entry in changes.entries) {
        final list = entry.value;
        if (list is List && list.isNotEmpty) {
          final first = list[0];
          if (first is Map) return _flattenTextEdit(first);
        }
      }
    }
    final docChanges = edit['documentChanges'];
    if (docChanges is List) {
      for (final item in docChanges) {
        if (item is! Map) continue;
        final edits = item['edits'];
        if (edits is List && edits.isNotEmpty) {
          final first = edits[0];
          if (first is Map) return _flattenTextEdit(first);
        }
      }
    }
    return null;
  }

  static Map<String, dynamic> _flattenTextEdit(Map<dynamic, dynamic> te) {
    final edit = Map<String, dynamic>.from(te);
    final range = edit['range'];
    final start = range is Map ? range['start'] : null;
    final end = range is Map ? range['end'] : null;
    return {
      'line': start is Map ? start['line'] : null,
      'character': start is Map ? start['character'] : null,
      'endLine': end is Map ? end['line'] : null,
      'endCharacter': end is Map ? end['character'] : null,
      'newText': edit['newText'],
    };
  }

  /// R8 同口径负坐标钳制：恶意/异常 server 下发负值时上层编辑器越界。
  static int _clampPos(dynamic v) => (v is num ? v.toInt() : 0).clamp(0, 1 << 20);
}
