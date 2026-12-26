/// 常见 HTML 子集 → Markdown（零依赖，尽力而为）。
///
/// 用于 .html/.htm 文件的只读预览；结果交给 flutter_markdown 的 MarkdownBody。
/// 支持静态文章常见标签：h1-6、p/div/br、ul/ol/li、strong/b、em/i、a、img、
/// table/tr/td/th、blockquote、pre/code、hr。script/style/注释整体移除，
/// 不执行 JS、不应用 CSS；复杂网页交「外部打开」用系统浏览器查看。
String htmlToMarkdown(String html) {
  var source = html
      .replaceAll(
        RegExp(r'<script\b[^>]*>[\s\S]*?</script>', caseSensitive: false),
        '',
      )
      .replaceAll(
        RegExp(r'<style\b[^>]*>[\s\S]*?</style>', caseSensitive: false),
        '',
      )
      .replaceAll(RegExp(r'<!--[\s\S]*?-->'), '')
      .replaceAll(RegExp(r'<!DOCTYPE[^>]*>', caseSensitive: false), '');

  // 将不可再递归解析的块先消费，避免里面的表格单元格/代码被通用标签规则破坏。
  source = source.replaceAllMapped(
    RegExp(r'<pre\b[^>]*>([\s\S]*?)</pre\s*>', caseSensitive: false),
    (m) => '\n\n```\n${_htmlText(m.group(1)!)}\n```\n\n',
  );
  source = source.replaceAllMapped(
    RegExp(r'<table\b[^>]*>([\s\S]*?)</table\s*>', caseSensitive: false),
    (m) => '\n\n${_htmlTableToMarkdown(m.group(1)!)}\n\n',
  );
  source = source.replaceAllMapped(
    RegExp(r'<h([1-6])\b[^>]*>([\s\S]*?)</h\1\s*>', caseSensitive: false),
    (m) => '\n\n${'#' * int.parse(m.group(1)!)} ${_inline(m.group(2)!)}\n\n',
  );
  source = source.replaceAllMapped(
    RegExp(
      r'<blockquote\b[^>]*>([\s\S]*?)</blockquote\s*>',
      caseSensitive: false,
    ),
    (m) => '\n\n> ${_inline(m.group(1)!)}\n\n',
  );
  source = source.replaceAllMapped(
    RegExp(r'<li\b[^>]*>([\s\S]*?)</li\s*>', caseSensitive: false),
    (m) => '\n- ${_inline(m.group(1)!)}',
  );
  source = source.replaceAllMapped(
    RegExp(
      r"""<a\b[^>]*href=["']([^"']*)["'][^>]*>([\s\S]*?)</a\s*>""",
      caseSensitive: false,
    ),
    (m) {
      final label = _inline(m.group(2)!).trim();
      final href = _unescapeHtml(m.group(1) ?? '');
      return label.isEmpty || href.isEmpty ? label : '[$label]($href)';
    },
  );
  source = source.replaceAllMapped(
    RegExp(r'<img\b[^>]*>', caseSensitive: false),
    (m) {
      final tag = m.group(0)!;
      final alt = RegExp(
        r"""\balt=["']([^"']*)["']""",
        caseSensitive: false,
      ).firstMatch(tag)?.group(1);
      return alt == null || alt.trim().isEmpty
          ? '（图片）'
          : '（图片：${_unescapeHtml(alt)}）';
    },
  );
  source = source.replaceAllMapped(
    RegExp(r'<(strong|b)\b[^>]*>([\s\S]*?)</\1\s*>', caseSensitive: false),
    (m) => '**${_inline(m.group(2)!)}**',
  );
  source = source.replaceAllMapped(
    RegExp(r'<(em|i)\b[^>]*>([\s\S]*?)</\1\s*>', caseSensitive: false),
    (m) => '*${_inline(m.group(2)!)}*',
  );
  source = source.replaceAllMapped(
    RegExp(r'<(code|tt)\b[^>]*>([\s\S]*?)</\1\s*>', caseSensitive: false),
    (m) => '`${_inline(m.group(2)!).replaceAll('`', r'\`')}`',
  );
  source = source.replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n');
  source = source.replaceAll(
    RegExp(r'<hr\s*/?>', caseSensitive: false),
    '\n\n---\n\n',
  );
  source = source.replaceAll(
    RegExp(
      r'</?(ul|ol|p|div|section|article|header|footer|nav|main)\b[^>]*>',
      caseSensitive: false,
    ),
    '\n',
  );
  source = source.replaceAll(RegExp(r'<[^>]+>'), '');
  source = _unescapeHtml(
    source,
  ).replaceAll(RegExp(r'[ \t]+\n'), '\n').replaceAll(RegExp(r'\n{3,}'), '\n\n');
  return source.trim();
}

String _htmlTableToMarkdown(String html) {
  final rows = <List<String>>[];
  for (final row in RegExp(
    r'<tr\b[^>]*>([\s\S]*?)</tr\s*>',
    caseSensitive: false,
  ).allMatches(html)) {
    final cells = <String>[];
    for (final cell in RegExp(
      r'<t[dh]\b[^>]*>([\s\S]*?)</t[dh]\s*>',
      caseSensitive: false,
    ).allMatches(row.group(1)!)) {
      cells.add(_inline(cell.group(1)!));
    }
    if (cells.isNotEmpty) rows.add(cells);
  }
  if (rows.isEmpty) return _htmlText(html);
  final columns = rows
      .map((row) => row.length)
      .fold<int>(0, (a, b) => a > b ? a : b);
  String line(List<String> cells) =>
      '| ${List.generate(columns, (i) => (i < cells.length ? cells[i] : '').replaceAll('|', r'\|')).join(' | ')} |';
  final out = StringBuffer()
    ..writeln(line(rows.first))
    ..writeln('| ${List.filled(columns, '---').join(' | ')} |');
  for (final row in rows.skip(1)) {
    out.writeln(line(row));
  }
  return out.toString().trim();
}

String _htmlText(String html) =>
    _unescapeHtml(html.replaceAll(RegExp(r'<[^>]+>'), ''));

String _inline(String html) => _unescapeHtml(
  html
      .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), ' ')
      .replaceAll(RegExp(r'<[^>]+>'), ''),
).replaceAll(RegExp(r'\s+'), ' ').trim();

String _unescapeHtml(String text) {
  if (!text.contains('&')) return text;
  return text
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&amp;', '&')
      .replaceAllMapped(RegExp(r'&#x([0-9a-f]+);', caseSensitive: false), (m) {
        final value = int.tryParse(m.group(1)!, radix: 16);
        return value == null ? m.group(0)! : String.fromCharCode(value);
      })
      .replaceAllMapped(RegExp(r'&#(\d+);'), (m) {
        final value = int.tryParse(m.group(1)!);
        return value == null ? m.group(0)! : String.fromCharCode(value);
      });
}
