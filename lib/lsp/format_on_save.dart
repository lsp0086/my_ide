import 'package:path/path.dart' as p;

import 'language_servers.dart';
import 'lsp_client.dart';

/// F3：保存即格式化——接线既有 LspClient.format()。
/// 编辑器保存链与 Agent 写盘链共用：把落盘文本同步到「已在运行」的语言
/// 服务后请求 textDocument/formatting，把返回的 TextEdit 应用到文本。
/// 未开 LSP 的语言（无 spec / 无运行中 client / server 不支持）一律静默
/// 跳过不报错；调用方拿到 null 即维持原落盘内容。

/// 写盘后格式化结果（[formatted] 为格式化后文本；[versionsConsumed] 为
/// 本方法向 LSP 服务端推进的文档版本数——0=未同步/失败，1=仅同步落盘
/// 文本，2=同步后又回写格式化结果）。
/// E2：调用方（编辑器保存链）必须按 versionsConsumed 推进本地版本计数器
/// （DiagnosticsStore.contentVersion）：本方法按服务端 syncedVersion 自主
/// 分配版本，编辑器下一次编辑若仍按旧计数器发 didChangeIncremental，
/// version <= prevVer 会被客户端静默丢弃，服务端文档与编辑器/磁盘自此
/// 分叉，后续增量 diff 全部基于错误基线。
typedef FormatOnSaveResult = ({String? formatted, int versionsConsumed});

class FormatOnSave {
  /// LspClient 解析器（测试注入用；生产走 DefinitionService 只读 peek，
  /// 不启动新进程、不触发语言包下载征询）。
  static LspClient? Function(LanguageServerSpec spec, String rootPath)?
      clientResolverForTest;

  /// 写盘后格式化：[text] 为刚落盘内容，返回格式化结果与版本消耗数；
  /// 无编辑/未开 LSP/失败返回 formatted=null、versionsConsumed=0 或 1
  /// （视是否已向服务端同步过落盘文本而定，调用方按原内容收尾）。
  static Future<FormatOnSaveResult> applyAfterWrite({
    required String filePath,
    required String text,
    required String? rootPath,
    String languageId = '',
  }) async {
    try {
      final root = (rootPath ?? '').trim();
      if (filePath.trim().isEmpty || root.isEmpty) {
        return (formatted: null, versionsConsumed: 0);
      }
      final spec = DefinitionService.instance.specForExtension(
        p.extension(filePath).toLowerCase(),
      );
      // 未注册语言（无 LSP 可格式）：静默跳过。
      if (spec == null) return (formatted: null, versionsConsumed: 0);
      final client = clientResolverForTest != null
          ? clientResolverForTest!(spec, root)
          : DefinitionService.instance.peekRunningClient(spec, root);
      if (client == null || !client.running) {
        return (formatted: null, versionsConsumed: 0);
      }
      final lang = languageId.isNotEmpty && spec.languageIds.contains(languageId)
          ? languageId
          : (spec.languageIds.isNotEmpty ? spec.languageIds.first : languageId);
      // 先把落盘文本全量同步到服务端（未打开的文档由 didChange 内部走
      // didOpen 兜底），版本号单调递增，format 才基于最新文档状态计算。
      var version = (client.syncedVersionOf(filePath) ?? 0) + 1;
      client.didChange(
        filePath,
        text,
        version: version,
        languageId: lang.isEmpty ? 'plaintext' : lang,
      );
      final edits = await client.format(filePath: filePath);
      if (edits.isEmpty) return (formatted: null, versionsConsumed: 1);
      final formatted = applyTextEdits(text, edits);
      if (formatted == null || formatted == text) {
        return (formatted: null, versionsConsumed: 1);
      }
      // 格式化结果同步回服务端，保持后续诊断/补全基线一致。
      client.didChange(
        filePath,
        formatted,
        version: version + 1,
        languageId: lang.isEmpty ? 'plaintext' : lang,
      );
      return (formatted: formatted, versionsConsumed: 2);
    } catch (_) {
      // 任何一步失败（server 挂起/回包异常/编辑越界）都不阻断保存链。
      return (formatted: null, versionsConsumed: 0);
    }
  }

  /// 应用 LSP TextEdit[]（纯函数，测试可见）：
  /// range 越界/畸形的条目跳过，重叠编辑保前弃后，其余按 offset 升序
  /// 单趟重建（O(n)，避免逐条 substring 的 O(n²)）。无有效编辑返回 null。
  static String? applyTextEdits(
    String text,
    List<Map<String, dynamic>> edits,
  ) {
    if (edits.isEmpty) return null;
    final lineStarts = <int>[0];
    for (var i = 0; i < text.length; i++) {
      if (text.codeUnitAt(i) == 10) lineStarts.add(i + 1);
    }
    int offsetOf(int line, int character) {
      if (line < 0 || character < 0) return -1;
      if (line >= lineStarts.length) return -1;
      final start = lineStarts[line];
      // 行内容不含换行符：末行到文本尾，其余到下一行起始前一位。
      final lineEnd =
          line + 1 < lineStarts.length ? lineStarts[line + 1] - 1 : text.length;
      final off = start + character;
      if (off > lineEnd) return -1;
      return off;
    }

    final parsed = <({int start, int end, String newText})>[];
    for (final e in edits) {
      final range = e['range'];
      if (range is! Map) continue;
      final s = range['start'];
      final t = range['end'];
      if (s is! Map || t is! Map) continue;
      final sl = (s['line'] as num?)?.toInt() ?? -1;
      final sc = (s['character'] as num?)?.toInt() ?? -1;
      final el = (t['line'] as num?)?.toInt() ?? -1;
      final ec = (t['character'] as num?)?.toInt() ?? -1;
      final start = offsetOf(sl, sc);
      final end = offsetOf(el, ec);
      if (start < 0 || end < 0 || end < start) continue;
      parsed.add((start: start, end: end, newText: '${e['newText'] ?? ''}'));
    }
    if (parsed.isEmpty) return null;
    parsed.sort((a, b) => a.start.compareTo(b.start));
    final buf = StringBuffer();
    var pos = 0;
    for (final e in parsed) {
      if (e.start < pos) continue; // 重叠编辑：保前弃后。
      buf.write(text.substring(pos, e.start));
      buf.write(e.newText);
      pos = e.end;
    }
    buf.write(text.substring(pos));
    return buf.toString();
  }
}