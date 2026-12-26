/// CSV/TSV → Markdown 表格（零依赖，RFC 4180 引号字段子集）。
///
/// 引号字段支持逗号/制表符/换行与双引号转义；分隔符按扩展名传入。首行作
/// 表头，列数按最宽行补齐，Markdown 特殊管道转义。超宽/超长输入由 UI 的
/// 文件大小上限约束，纯转换函数不读盘。
String delimitedTextToMarkdown(String source, {required String delimiter}) {
  final rows = _parseDelimited(source, delimiter);
  if (rows.isEmpty) return '';
  final cols = rows
      .map((row) => row.length)
      .fold<int>(0, (a, b) => a > b ? a : b);
  if (cols == 0) return '';
  String cell(String value) => value
      .replaceAll('|', r'\|')
      .replaceAll('\r', ' ')
      .replaceAll('\n', ' ')
      .trim();
  final out = StringBuffer();
  String rowLine(List<String> row) =>
      '| ${List.generate(cols, (i) => cell(i < row.length ? row[i] : '')).join(' | ')} |';
  out.writeln(rowLine(rows.first));
  out.writeln('| ${List.filled(cols, '---').join(' | ')} |');
  for (final row in rows.skip(1)) {
    out.writeln(rowLine(row));
  }
  return out.toString().trim();
}

List<List<String>> _parseDelimited(String source, String delimiter) {
  if (delimiter.isEmpty) {
    return source.split('\n').map((line) => [line]).toList();
  }
  final rows = <List<String>>[];
  var row = <String>[];
  final cell = StringBuffer();
  var quoted = false;
  var i = 0;
  while (i < source.length) {
    final ch = source[i];
    if (quoted) {
      if (ch == '"') {
        if (i + 1 < source.length && source[i + 1] == '"') {
          cell.write('"');
          i += 2;
        } else {
          quoted = false;
          i++;
        }
      } else {
        cell.write(ch);
        i++;
      }
      continue;
    }
    if (ch == '"' && cell.isEmpty) {
      quoted = true;
      i++;
    } else if (source.startsWith(delimiter, i)) {
      row.add(cell.toString());
      cell.clear();
      i += delimiter.length;
    } else if (ch == '\n' || ch == '\r') {
      row.add(cell.toString());
      cell.clear();
      rows.add(row);
      row = <String>[];
      if (ch == '\r' && i + 1 < source.length && source[i + 1] == '\n') {
        i += 2;
      } else {
        i++;
      }
    } else {
      cell.write(ch);
      i++;
    }
  }
  if (cell.isNotEmpty || row.isNotEmpty) {
    row.add(cell.toString());
    rows.add(row);
  }
  while (rows.isNotEmpty && rows.last.every((value) => value.isEmpty)) {
    rows.removeLast();
  }
  return rows;
}
