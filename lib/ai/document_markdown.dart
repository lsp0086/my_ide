// 文档富文本 / 表格 → Markdown（零依赖，尽力而为）。
//
// 供 DocumentReader 在纯文本 [DocumentText.text] 之外产出可选的
// `DocumentText.markdown`，文件预览的「排版」视图交给 flutter_markdown
// 渲染（与 md 文件、聊天气泡同一 MarkdownBody/样式/代码块构建器）。
// Agent read_file 仍只消费 text，本文件不影响工具通道。
//
// 覆盖：DOCX 段落/标题/列表/粗斜（内嵌表格退化为单元格段落，不丢字）、
// XLSX/ODS 的 TSV 分节文本 → markdown 表格、PPTX 幻灯片分节标题。
// 复杂合并单元格/编号列表语义/样式表不完整，失败由调用方回退纯文本视图。

/// 把 `--- 表名 ---` 分节 + TSV 行（XLSX/ODS 抽取产物）转成 markdown。
///
/// 连续含制表符的行聚为一个表格块：第一行作表头，补 `|---|---|` 分隔，
/// 其余为数据行；单元格内 `|` 转义、换行/回车压成空格、列数按块内最大列补齐。
/// 非 TSV 行（标题/说明）作为普通段落，`--- xxx ---` 作为 `### xxx` 标题。
String tsvSectionsToMarkdown(String text) {
  final lines = text
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .split('\n');
  final out = StringBuffer();
  final tableRows = <List<String>>[];

  void flushTable() {
    if (tableRows.isEmpty) return;
    final cols = tableRows
        .map((r) => r.length)
        .fold<int>(0, (a, b) => a > b ? a : b);
    if (cols > 0) {
      String esc(String c) => c
          .replaceAll('|', '\\|')
          .replaceAll('\n', ' ')
          .replaceAll('\r', ' ')
          .trim();
      final header = tableRows.first;
      out.writeln(
        '| ${List.generate(cols, (i) => esc(i < header.length ? header[i] : '')).join(' | ')} |',
      );
      out.writeln('| ${List.filled(cols, '---').join(' | ')} |');
      for (var r = 1; r < tableRows.length; r++) {
        final row = tableRows[r];
        out.writeln(
          '| ${List.generate(cols, (i) => esc(i < row.length ? row[i] : '')).join(' | ')} |',
        );
      }
      out.writeln();
    }
    tableRows.clear();
  }

  final sectionRe = RegExp(r'^---\s*(.*?)\s*---\s*$');
  var spreadsheetSection = false;
  for (final raw in lines) {
    final line = raw;
    final section = sectionRe.firstMatch(line.trim());
    if (section != null) {
      flushTable();
      final label = (section.group(1) ?? '').trim();
      spreadsheetSection = label.isNotEmpty && label != '幻灯片';
      if (label.isNotEmpty && label != '幻灯片') out.writeln('\n### $label\n');
      continue;
    }
    if (line.trim().isEmpty) {
      if (tableRows.isNotEmpty) continue;
      if (out.isNotEmpty && !out.toString().endsWith('\n\n')) out.write('\n');
    } else if (line.contains('\t')) {
      tableRows.add(line.split('\t'));
    } else if (spreadsheetSection) {
      tableRows.add([line]);
    } else {
      flushTable();
      out.writeln(line.trim());
    }
  }
  flushTable();
  return out.toString().trim();
}

/// DOCX document.xml → markdown（标题/列表/粗斜/段落）。
///
/// 按 `<w:p>...</w:p>` 段落块扫描（表格单元格内段落也命中，退化为逐段文本，
/// 不丢字）；pStyle Heading1-6/Title 转标题，numPr/numId 转 `- ` 列表项，
/// run 的 `<w:b/>`/`<w:i/>` 转 `**`/`*`，w:t 为可见文本，tab/br 转换。
/// 任何异常返回 null，调用方回退纯文本。
String? docxXmlToMarkdown(String xml) {
  try {
    final out = StringBuffer();
    final pRe = RegExp(
      r'<w:p\b[^>]*>([\s\S]*?)</w:p\s*>|<w:p\b[^>]*/>',
      caseSensitive: false,
    );
    final runRe = RegExp(
      r'<w:r\b[^>]*>([\s\S]*?)</w:r\s*>',
      caseSensitive: false,
    );
    final tRe = RegExp(
      r'<w:t(?:\s[^>]*)?>([\s\S]*?)</w:t>',
      caseSensitive: false,
    );

    for (final pm in pRe.allMatches(xml)) {
      final inner = pm.group(1) ?? '';
      if (inner.trim().isEmpty) continue;

      // 标题级别。
      var prefix = '';
      final styleM = RegExp(
        r'<w:pStyle\b[^>]*w:val="([^"]*)"',
        caseSensitive: false,
      ).firstMatch(inner);
      if (styleM != null) {
        final val = styleM.group(1) ?? '';
        final h = RegExp(r'Heading(\d)', caseSensitive: false).firstMatch(val);
        if (h != null) {
          prefix = '${'#' * (int.tryParse(h.group(1)!) ?? 1).clamp(1, 6)} ';
        } else if (val.toLowerCase() == 'title') {
          prefix = '# ';
        } else if (val.toLowerCase() == 'subtitle') {
          prefix = '## ';
        }
      }

      // 列表项（numPr/numId 存在即视为列表；编号/项目符号语义不查 numbering.xml）。
      final isList = RegExp(
        r'<w:numPr\b|<w:numId\b',
        caseSensitive: false,
      ).hasMatch(inner);
      var indent = '';
      if (isList) {
        final ilvlM = RegExp(
          r'<w:ilvl\b[^>]*w:val="(\d+)"',
          caseSensitive: false,
        ).firstMatch(inner);
        final lvl = (int.tryParse(ilvlM?.group(1) ?? '0') ?? 0).clamp(0, 4);
        indent = '  ' * lvl;
      }

      // 段落内容：优先按 run 保留粗斜；无 run 时回退抓全部 w:t。
      final body = StringBuffer();
      final runs = runRe.allMatches(inner).toList();
      if (runs.isNotEmpty) {
        for (final rm in runs) {
          final r = rm.group(1) ?? '';
          final bold = _runFlag(r, 'w:b');
          final italic = _runFlag(r, 'w:i');
          final textParts = <String>[];
          // tab/br 在 run 内是独立元素，w:t 之外补占位。
          var seg = r;
          seg = seg.replaceAll(
            RegExp(r'<w:tab\s*/>', caseSensitive: false),
            '\t',
          );
          seg = seg.replaceAll(
            RegExp(r'<w:br\s*/?>', caseSensitive: false),
            '\n',
          );
          for (final tm in tRe.allMatches(seg)) {
            textParts.add(_unescapeDoc(tm.group(1) ?? ''));
          }
          // tab/br 占位不在 w:t 内：把它们从 seg 标签外提取较繁，这里直接在 r 上
          // 统计 tab/br 数量追加（常见 run 要么是文本，要么是 tab/br）。
          final tabs = RegExp(
            r'<w:tab\s*/>',
            caseSensitive: false,
          ).allMatches(r).length;
          final brs = RegExp(
            r'<w:br\s*/?>',
            caseSensitive: false,
          ).allMatches(r).length;
          var text = textParts.join();
          if (text.isEmpty && (tabs > 0 || brs > 0)) {
            text = '\t' * tabs + '\n' * brs;
          } else {
            text = text + '\t' * tabs + '\n' * brs;
          }
          if (text.isEmpty) continue;
          if (bold && italic) {
            body.write('***$text***');
          } else if (bold) {
            body.write('**$text**');
          } else if (italic) {
            body.write('*$text*');
          } else {
            body.write(text);
          }
        }
      } else {
        final parts = tRe
            .allMatches(inner)
            .map((m) => _unescapeDoc(m.group(1) ?? ''));
        body.write(parts.join());
      }

      var content = body.toString().trim();
      if (content.isEmpty) continue;
      // 列表/标题前缀作用于整段；内部换行（br）保持。
      if (isList) {
        out.writeln('$indent- $content');
      } else if (prefix.isNotEmpty) {
        out.writeln('\n$prefix$content\n');
      } else {
        out.writeln(content);
        out.writeln();
      }
    }
    final result = out.toString().replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
    return result.isEmpty ? null : result;
  } catch (_) {
    return null;
  }
}

/// run 属性开关：存在 `<w:b/>` 且未显式 w:val="0"/"false" 视为开。
bool _runFlag(String runInner, String tag) {
  final m = RegExp(
    '<$tag\\b[^>]*?(/?)>',
    caseSensitive: false,
  ).firstMatch(runInner);
  if (m == null) return false;
  final tagText = m.group(0)!;
  final valM = RegExp(
    r'w:val="([^"]*)"',
    caseSensitive: false,
  ).firstMatch(tagText);
  if (valM != null) {
    final v = (valM.group(1) ?? '').toLowerCase();
    if (v == '0' || v == 'false' || v == 'off') return false;
  }
  return true;
}

/// PPTX 纯文本分节（`--- 幻灯片 N ---`）→ markdown 标题；正文保持段落。
String pptxTextToMarkdown(String text) {
  return text
      .replaceAllMapped(
        RegExp(r'^---\s*幻灯片\s*(\d+)\s*---\s*$', multiLine: true),
        (m) => '\n## 幻灯片 ${m.group(1)}\n',
      )
      .trim();
}

String _unescapeDoc(String s) {
  if (!s.contains('&')) return s;
  return s
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&amp;', '&')
      .replaceAllMapped(RegExp(r'&#x([0-9A-Fa-f]+);'), (m) {
        final v = int.tryParse(m.group(1)!, radix: 16);
        return v == null ? m.group(0)! : String.fromCharCode(v);
      })
      .replaceAllMapped(RegExp(r'&#(\d+);'), (m) {
        final v = int.tryParse(m.group(1)!);
        return v == null ? m.group(0)! : String.fromCharCode(v);
      });
}
