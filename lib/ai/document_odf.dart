import 'document_markdown.dart';

/// OpenDocument（.odt/.ods/.odp）content.xml → 纯文本 / Markdown。
///
/// ODF 与 OOXML 一样是 ZIP+XML；DocumentReader 先以有界 ZIP reader 解压，
/// 本文件只负责 XML 内容转换。表格重复行/列、合并单元格样式与动画不展开；
/// 内嵌图像/对象不抽取，复杂格式交系统应用打开。纯函数、无 Flutter 依赖。
({String text, String markdown}) odfExtract(String contentXml, String ext) {
  switch (ext) {
    case 'ods':
      final text = _odsToTsv(contentXml);
      return (text: text, markdown: tsvSectionsToMarkdown(text));
    case 'odp':
      final text = _odpToText(contentXml);
      return (text: text, markdown: _odpToMarkdown(contentXml));
    default:
      final text = _odtToText(contentXml);
      return (text: text, markdown: _odtToMarkdown(contentXml));
  }
}

String _odsToTsv(String xml) {
  final out = StringBuffer();
  final tables = RegExp(
    r'<table:table\b([^>]*)>([\s\S]*?)</table:table\s*>',
    caseSensitive: false,
  );
  for (final table in tables.allMatches(xml)) {
    final attrs = table.group(1) ?? '';
    final name = RegExp(
      r'table:name="([^"]*)"',
      caseSensitive: false,
    ).firstMatch(attrs)?.group(1);
    out.writeln('--- ${_xmlText(name ?? 'Sheet')} ---');
    final rows = RegExp(
      r'<table:table-row\b[^>]*>([\s\S]*?)</table:table-row\s*>',
      caseSensitive: false,
    );
    for (final row in rows.allMatches(table.group(2) ?? '')) {
      final cells = <String>[];
      final cellRe = RegExp(
        r'<table:table-cell\b[^>]*>([\s\S]*?)</table:table-cell\s*>|<table:covered-table-cell\b[^>]*/>',
        caseSensitive: false,
      );
      for (final cell in cellRe.allMatches(row.group(1) ?? '')) {
        if (cell.group(0)!.startsWith('<table:covered-table-cell')) {
          cells.add('');
          continue;
        }
        final inner = cell.group(1) ?? '';
        final paragraphs =
            RegExp(
                  r'<text:(?:p|h)\b[^>]*>([\s\S]*?)</text:(?:p|h)\s*>',
                  caseSensitive: false,
                )
                .allMatches(inner)
                .map((m) => _xmlText(m.group(1) ?? ''))
                .where((s) => s.isNotEmpty)
                .toList();
        cells.add(paragraphs.join(' '));
      }
      if (cells.any((cell) => cell.isNotEmpty)) out.writeln(cells.join('\t'));
    }
    out.writeln();
  }
  return _normalize(out.toString());
}

String _odtToText(String xml) {
  var source = xml.replaceAllMapped(
    RegExp(
      r'<text:list-item\b[^>]*>([\s\S]*?)</text:list-item\s*>',
      caseSensitive: false,
    ),
    (m) => '\n- ${_xmlText(m.group(1) ?? '')}\n',
  );
  source = source.replaceAllMapped(
    RegExp(
      r'<text:(?:h|p)\b[^>]*>([\s\S]*?)</text:(?:h|p)\s*>',
      caseSensitive: false,
    ),
    (m) => '\n${_xmlText(m.group(1) ?? '')}\n',
  );
  return _normalize(source);
}

String _odtToMarkdown(String xml) {
  var source = xml.replaceAllMapped(
    RegExp(
      r'<text:list-item\b[^>]*>([\s\S]*?)</text:list-item\s*>',
      caseSensitive: false,
    ),
    (m) => '\n- ${_xmlText(m.group(1) ?? '')}\n',
  );
  source = source.replaceAllMapped(
    RegExp(
      r'<text:h\b[^>]*text:outline-level="(\d+)"[^>]*>([\s\S]*?)</text:h\s*>',
      caseSensitive: false,
    ),
    (m) {
      final level = (int.tryParse(m.group(1) ?? '1') ?? 1).clamp(1, 6);
      return '\n\n${'#' * level} ${_xmlText(m.group(2) ?? '')}\n\n';
    },
  );
  source = source.replaceAllMapped(
    RegExp(r'<text:p\b[^>]*>([\s\S]*?)</text:p\s*>', caseSensitive: false),
    (m) => '\n${_xmlText(m.group(1) ?? '')}\n',
  );
  return _normalize(source);
}

String _odpToText(String xml) =>
    _odpToMarkdown(xml).replaceAll(RegExp(r'^#{1,6}\s+', multiLine: true), '');

String _odpToMarkdown(String xml) {
  final out = StringBuffer();
  final pages = RegExp(
    r'<draw:page\b[^>]*>([\s\S]*?)</draw:page\s*>',
    caseSensitive: false,
  );
  var pageNumber = 0;
  for (final page in pages.allMatches(xml)) {
    pageNumber++;
    out.writeln('\n## 幻灯片 $pageNumber\n');
    final nodes = RegExp(
      r'<text:(?:h|p)\b[^>]*>([\s\S]*?)</text:(?:h|p)\s*>',
      caseSensitive: false,
    );
    for (final node in nodes.allMatches(page.group(1) ?? '')) {
      final text = _xmlText(node.group(1) ?? '');
      if (text.isNotEmpty) out.writeln(text);
    }
    out.writeln();
  }
  return _normalize(out.toString());
}

String _xmlText(String xml) {
  var text = xml;
  text = text.replaceAll(
    RegExp(r'<text:tab\s*/?>', caseSensitive: false),
    '\t',
  );
  text = text.replaceAll(
    RegExp(r'<text:line-break\s*/?>', caseSensitive: false),
    '\n',
  );
  text = text.replaceAll(
    RegExp(r'<text:s\b[^>]*/?>', caseSensitive: false),
    ' ',
  );
  text = text.replaceAll(RegExp(r'<[^>]+>'), '');
  return _unescape(text).replaceAll(RegExp(r'\s+'), ' ').trim();
}

String _normalize(String source) => source
    .replaceAll(RegExp(r'<[^>]+>'), '')
    .replaceAll(RegExp(r'[ \t]+\n'), '\n')
    .replaceAll(RegExp(r'\n{3,}'), '\n\n')
    .trim();

String _unescape(String s) {
  if (!s.contains('&')) return s;
  return s
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&amp;', '&')
      .replaceAllMapped(RegExp(r'&#x([0-9A-Fa-f]+);'), (m) {
        final value = int.tryParse(m.group(1)!, radix: 16);
        return value == null ? m.group(0)! : String.fromCharCode(value);
      })
      .replaceAllMapped(RegExp(r'&#(\d+);'), (m) {
        final value = int.tryParse(m.group(1)!);
        return value == null ? m.group(0)! : String.fromCharCode(value);
      });
}
