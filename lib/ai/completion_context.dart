import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../lsp/symbol_index.dart';

/// 前缀窗口行边界对齐：字符截断后的残首行（可能从 token 中间切入）
/// 丢弃，从下一个完整行开始。无完整行可留时退回原截断（不为对齐丢光
/// 上下文）。补全 prompt 构造共用（FIM/T38 两服务同口径）。
String alignPrefixToLineStart(String s) {
  final nl = s.indexOf('\n');
  if (nl < 0) return s;
  final aligned = s.substring(nl + 1);
  return aligned.trim().isEmpty ? s : aligned;
}

/// 后缀窗口行边界对齐：截断处的残尾行（半行）丢弃，保留到最后一个
/// 完整行行尾。无完整行可留时退回原截断。
String alignSuffixToLineEnd(String s) {
  final nl = s.lastIndexOf('\n');
  if (nl < 0) return s;
  final aligned = s.substring(0, nl);
  return aligned.trim().isEmpty ? s : aligned;
}

/// 补全跨文件上下文采集（对标 Continue 上下文构建器 / marscode
/// `code/get_symbol_context` 的采集维度）：
/// - 当前文件的 import/include/use 行（词法提取，零 IO）；
/// - 光标附近标识符经 [SymbolIndex] 命中的**项目内其他文件**的符号
///   定义片段（有界读盘：≤maxFiles 个文件、≤maxSymbols 个符号）。
///
/// 仅供 chat 式补全（T38）与 FIM chat 端点注入参考；纯 FIM 模板端点
/// 不注入（保持 prompt 纯净，由调用方分流）。任何失败静默降级为空串，
/// 不打扰补全主链路。
class CompletionContextBuilder {
  CompletionContextBuilder._();

  /// 跨文件符号定义片段上限（防 prompt 膨胀拖慢首字延迟）。
  static const int maxSymbols = 6;

  /// 定义片段读盘的文件数上限。
  static const int maxFiles = 3;

  /// 单文件读盘大小上限：超限跳过（大文件读盘延迟不可控）。
  static const int maxFileBytes = 256 * 1024;

  /// 每个符号定义取的行数（定义行 + 续行，覆盖签名/类头）。
  static const int defLines = 3;

  /// 上下文总字符上限。
  static const int maxContextChars = 1500;

  /// 采集一次跨文件上下文。[filePath] 当前文件绝对路径，[prefix] 光标
  /// 前文本。返回空串表示无可用上下文（未绑定项目/无命中/读盘失败）。
  static Future<String> build({
    required String filePath,
    required String prefix,
  }) async {
    try {
      final parts = <String>[];
      final imports = _extractImportLines(prefix);
      if (imports.isNotEmpty) {
        parts.add('【当前文件导入】\n${imports.join('\n')}');
      }
      final symbols = await _symbolSnippets(filePath: filePath, prefix: prefix);
      if (symbols.isNotEmpty) {
        parts.add('【项目符号定义参考】\n$symbols');
      }
      if (parts.isEmpty) return '';
      var out = parts.join('\n\n');
      if (out.length > maxContextChars) {
        out = out.substring(0, maxContextChars);
      }
      return out;
    } catch (_) {
      return '';
    }
  }

  /// 词法提取 import/include/use/require 行（跨语言通用前缀匹配）。
  static List<String> _extractImportLines(String prefix) {
    final out = <String>[];
    final lines = prefix.split('\n');
    // 只看文件头部区域（导入声明集中在前部），最多扫 80 行。
    final limit = lines.length < 80 ? lines.length : 80;
    for (var i = 0; i < limit; i++) {
      final line = lines[i];
      final t = line.trimLeft();
      if (t.isEmpty) continue;
      if (_importLinePattern.hasMatch(t)) {
        // 行内截断：单行导入声明通常 <120 字符，超长是压缩产物/噪声。
        out.add(line.length > 120 ? '${line.substring(0, 120)}…' : line);
        if (out.length >= 12) break;
      }
    }
    return out;
  }

  static final RegExp _importLinePattern = RegExp(
    r'^(import|export|from|using|require|#include|use|part|include)\b',
  );

  /// 标识符 → SymbolIndex 定义 → 有界读盘取定义片段。
  static Future<String> _symbolSnippets({
    required String filePath,
    required String prefix,
  }) async {
    final index = SymbolIndex.instance;
    if (index.rootPath == null || index.symbolCount == 0) return '';
    // 光标附近（前缀尾部 2KB）的标识符，按出现顺序去重。
    final tail = prefix.length > 2048
        ? prefix.substring(prefix.length - 2048)
        : prefix;
    final seen = <String>{};
    final candidates = <String>[];
    for (final m in _identPattern.allMatches(tail)) {
      final id = m.group(0)!;
      if (seen.add(id)) candidates.add(id);
      if (candidates.length >= 40) break;
    }
    if (candidates.isEmpty) return '';
    // 命中的跨文件符号：file → [(line, char, name)]（保序，按文件聚合读盘）。
    final byFile = <String, List<(int, int, String)>>{};
    var hits = 0;
    for (final id in candidates) {
      if (hits >= maxSymbols) break;
      final loc = index.lookup(name: id, currentPath: filePath);
      if (loc == null) continue;
      if (p.equals(loc.filePath, filePath)) continue; // 同文件定义，上下文已含。
      hits++;
      (byFile[loc.filePath] ??= <(int, int, String)>[]).add((
        loc.line,
        loc.character,
        id,
      ));
    }
    if (byFile.isEmpty) return '';
    final entries = <String>[];
    var filesUsed = 0;
    for (final entry in byFile.entries) {
      if (filesUsed >= maxFiles) break;
      filesUsed++;
      final snippet = await _readDefinitionLines(
        path: entry.key,
        targets: entry.value,
      );
      if (snippet != null && snippet.isNotEmpty) entries.add(snippet);
    }
    return entries.join('\n');
  }

  /// 读单个文件并抽取各符号定义行起的 [defLines] 行。失败/超限返回 null。
  static Future<String?> _readDefinitionLines({
    required String path,
    required List<(int, int, String)> targets,
  }) async {
    try {
      final file = File(path);
      // 有界读：openRead(0, cap+1) 按字节限流，累计超 maxFileBytes 即停，
      // 消除 length() 预检与 readAsString() 之间文件被并发写大（build_runner/
      // 格式化/Agent 写同一依赖文件）绕过 256KB 门禁的 TOCTOU 无界整读，
      // 与 at_mentions/context_compactor/agent_tools_media 同口径。
      final bytes = <int>[];
      var total = 0;
      var tooBig = false;
      await for (final part in file.openRead(0, maxFileBytes + 1)) {
        bytes.addAll(part);
        total += part.length;
        if (total > maxFileBytes) {
          tooBig = true;
          break;
        }
      }
      if (tooBig) return null;
      final lines = utf8.decode(bytes).split('\n');
      final buf = StringBuffer('${p.basename(path)}:\n');
      final emitted = <int>{};
      for (final target in targets) {
        final line = target.$1;
        final name = target.$3;
        if (line < 0 || line >= lines.length) continue;
        // 同文件多符号定义区间重叠时只取一次。
        var overlaps = false;
        for (var d = line; d < line + defLines && d < lines.length; d++) {
          if (emitted.contains(d)) {
            overlaps = true;
            break;
          }
        }
        if (overlaps) continue;
        final end = (line + defLines).clamp(0, lines.length);
        for (var d = line; d < end; d++) {
          emitted.add(d);
          var text = lines[d].trimRight();
          if (text.length > 160) text = '${text.substring(0, 160)}…';
          buf.writeln('${d + 1}: $text');
        }
        buf.write('-- $name\n');
      }
      return buf.toString();
    } catch (_) {
      return null;
    }
  }

  static final RegExp _identPattern = RegExp(r'[A-Za-z_$][A-Za-z0-9_$]{2,}');
}
