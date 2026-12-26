import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'document_markdown.dart';
import 'document_odf.dart';
import 'document_rtf.dart';

/// 文档阅读：把 PDF / DOCX / XLSX / PPTX 等无法按文本直读的格式抽成纯文本，
/// 供 Agent 的 read_file / read_media 通道统一消费。
///
/// 设计约束：
/// - 零第三方依赖：OOXML（docx/xlsx/pptx）本质是 ZIP + XML，ZIP 解压用
///   dart:io 的 [ZLibCodec]（raw deflate），XML 用有界标签扫描，不引入 archive/xml。
/// - 全程有界：单条目解压上限、条目数上限、总输出字符上限，防 zip bomb / 超大文档。
/// - 纯函数，无 Flutter 依赖，可直接单测。

/// 抽取结果。
class DocumentText {
  DocumentText({
    required this.kind,
    required this.text,
    this.note = '',
    this.truncated = false,
    this.markdown,
  });

  /// 归一化类别：pdf / docx / xlsx / pptx / odt / ods / odp / rtf。
  final String kind;

  /// 抽取出的纯文本（可能为空），供 Agent 与文本视图使用。
  final String text;

  /// 附带说明（如"未提取到可读文本"、分表信息）。
  final String note;

  /// 是否因超过字符上限被截断。
  final bool truncated;

  /// 可选富视图 Markdown；Agent read_file 仍只消费 [text]。
  final String? markdown;

  bool get hasText => text.trim().isNotEmpty;
}

class DocumentReader {
  /// 支持"抽文本"的扩展名（小写含点）。
  static const supportedExts = <String>{
    '.pdf',
    // Word：文档/启用宏文档/模板/启用宏模板（同为 word/document.xml 部件）。
    '.docx',
    '.docm',
    '.dotx',
    '.dotm',
    // Excel：工作簿/启用宏/模板/启用宏模板（xl/worksheets 部件相同）。
    '.xlsx',
    '.xlsm',
    '.xltx',
    '.xltm',
    // PowerPoint：演示/启用宏/放映/启用宏放映/模板/启用宏模板（ppt/slides
    // 部件相同；vbaProject 宏部件只读忽略、不执行宏）。
    '.pptx',
    '.pptm',
    '.ppsx',
    '.ppsm',
    '.potx',
    '.potm',
    '.odt',
    '.ods',
    '.odp',
    '.rtf',
  };

  /// 内置无法抽取/富渲染、但可交系统应用打开的旧版/专有办公扩展名：
  /// Office 97-2003 二进制（OLE2）、Apple iWork、WPS。detectFileKind 据此归
  /// FileKind.document，由文档预览壳给「外部打开」出口，而非 unsupported 死路。
  static const externalOpenExts = <String>{
    // Office 97-2003 二进制（OLE2）模板/放映：.dot/.xlt/.pps/.pot 为旧二进制，
    // 与已移入 supported 的现代 OOXML 模板/放映（.dotx/.xltx/.ppsx/.potx 及宏
    // 变体）不同，内置无 ZIP/XML 抽取器，保留系统应用外部打开。
    '.doc',
    '.dot',
    '.xls',
    '.xlt',
    '.ppt',
    '.pps',
    '.pot',
    '.sldx',
    '.sldm',
    '.vsd',
    '.vsdx',
    '.pub',
    '.one',
    '.onepkg',
    '.mpp',
    '.mpt',
    '.accdb',
    '.mdb',
    '.odf',
    '.odg',
    '.ott',
    '.ots',
    '.otp',
    '.fodt',
    '.fods',
    '.fodp',
    '.pages',
    '.numbers',
    '.key',
    '.wps',
    '.wpt',
    '.et',
    '.ett',
    '.dps',
    '.dpt',
  };

  /// 单 zip 条目解压后上限，防 zip bomb。
  static const maxEntryBytes = 16 * 1024 * 1024;

  /// 扫描的 zip 条目数上限。
  static const maxZipEntries = 4096;

  /// 默认抽取字符上限。
  static const defaultMaxChars = 200 * 1024;

  static String extOf(String path) {
    final dot = path.lastIndexOf('.');
    if (dot < 0) return '';
    return path.substring(dot).toLowerCase();
  }

  static bool isSupported(String path) => supportedExts.contains(extOf(path));

  /// 旧版/专有办公格式：内置不抽取，但文档预览提供系统应用外部打开。
  static bool isExternalOpenExt(String path) =>
      externalOpenExts.contains(extOf(path));

  /// 抽取入口。[maxChars] 为输出字符上限。
  static DocumentText? extract(
    String path,
    Uint8List bytes, {
    int maxChars = defaultMaxChars,
  }) {
    final ext = extOf(path);
    try {
      switch (ext) {
        case '.pdf':
          return _extractPdf(bytes, maxChars);
        case '.docx':
        case '.docm':
        case '.dotx':
        case '.dotm':
          return _extractDocx(bytes, maxChars);
        case '.xlsx':
        case '.xlsm':
        case '.xltx':
        case '.xltm':
          return _extractXlsx(bytes, maxChars);
        case '.pptx':
        case '.pptm':
        case '.ppsx':
        case '.ppsm':
        case '.potx':
        case '.potm':
          return _extractPptx(bytes, maxChars);
        case '.odt':
        case '.ods':
        case '.odp':
          return _extractOdf(bytes, ext, maxChars);
        case '.rtf':
          return _extractRtf(bytes, maxChars);
      }
    } catch (_) {
      // 抽取失败不抛：交由调用方回退到二进制判定描述。
    }
    return null;
  }

  // ---------------------------------------------------------------- OOXML

  static DocumentText _extractDocx(Uint8List bytes, int maxChars) {
    final zip = _ZipReader(bytes);
    final buf = StringBuffer();
    // 正文 + 页眉/页脚（按名排序，正文优先）。
    final names =
        zip.names
            .where(
              (n) =>
                  n == 'word/document.xml' ||
                  n.startsWith('word/header') ||
                  n.startsWith('word/footer'),
            )
            .toList()
          ..sort((a, b) {
            if (a == 'word/document.xml') return -1;
            if (b == 'word/document.xml') return 1;
            return a.compareTo(b);
          });
    for (final n in names) {
      final xml = zip.readText(n);
      if (xml == null) continue;
      buf.write(_docxXmlToText(xml));
      buf.write('\n');
      if (buf.length > maxChars) break;
    }
    final raw = _normalizeLines(buf.toString());
    String? markdown;
    try {
      final docXml = zip.readText('word/document.xml');
      if (docXml != null) markdown = docxXmlToMarkdown(docXml);
    } catch (_) {
      markdown = null;
    }
    return _finish('docx', raw, maxChars, markdown: markdown);
  }

  /// DOCX 正文：段落 `</w:p>` 换行，`<w:tab/>` 制表，`<w:br/>` 换行，
  /// 可见文本仅取 `<w:t>` 内容（`<w:instrText>`/`<w:delText>` 忽略）。
  static String _docxXmlToText(String xml) {
    final out = StringBuffer();
    final re = RegExp(
      r'<w:p\b[^>]*?/?>|</w:p>|<w:br\s*/>|<w:tab\s*/>|<w:t(?:\s[^>]*)?>([\s\S]*?)</w:t>',
      caseSensitive: false,
    );
    for (final m in re.allMatches(xml)) {
      final g = m.group(0)!;
      if (g.startsWith('</w:p')) {
        out.write('\n');
      } else if (g.startsWith('<w:br')) {
        out.write('\n');
      } else if (g.startsWith('<w:tab')) {
        out.write('\t');
      } else {
        final t = m.group(1);
        if (t != null) out.write(_xmlUnescape(t));
      }
    }
    return out.toString();
  }

  static DocumentText _extractPptx(Uint8List bytes, int maxChars) {
    final zip = _ZipReader(bytes);
    // 幻灯片按序号排序：slide2 在 slide10 之前。
    final slides =
        zip.names
            .where((n) => RegExp(r'^ppt/slides/slide\d+\.xml$').hasMatch(n))
            .toList()
          ..sort((a, b) => _slideNum(a).compareTo(_slideNum(b)));
    final buf = StringBuffer();
    var i = 0;
    for (final n in slides) {
      i++;
      final xml = zip.readText(n);
      if (xml == null) continue;
      final text = _pptxXmlToText(xml);
      if (text.trim().isEmpty) continue;
      buf.writeln('--- 幻灯片 $i ---');
      buf.writeln(text.trim());
      buf.writeln();
      if (buf.length > maxChars) break;
    }
    final raw = _normalizeLines(buf.toString());
    return _finish(
      'pptx',
      raw,
      maxChars,
      slides: slides.length,
      markdown: pptxTextToMarkdown(raw),
    );
  }

  static int _slideNum(String name) {
    final m = RegExp(r'slide(\d+)\.xml$').firstMatch(name);
    return int.tryParse(m?.group(1) ?? '') ?? 0;
  }

  /// PPTX：`<a:p>` 段落换行，`<a:t>` 为可见文本。
  static String _pptxXmlToText(String xml) {
    final out = StringBuffer();
    final re = RegExp(
      r'</a:p>|<a:br\s*/>|<a:t(?:\s[^>]*)?>([\s\S]*?)</a:t>',
      caseSensitive: false,
    );
    for (final m in re.allMatches(xml)) {
      final g = m.group(0)!;
      if (g.startsWith('</a:p') || g.startsWith('<a:br')) {
        out.write('\n');
      } else {
        final t = m.group(1);
        if (t != null) out.write(_xmlUnescape(t));
      }
    }
    return out.toString();
  }

  static DocumentText _extractXlsx(Uint8List bytes, int maxChars) {
    final zip = _ZipReader(bytes);
    final shared = _xlsxSharedStrings(zip.readText('xl/sharedStrings.xml'));
    // 工作表名（workbook.xml + rels）→ 文件路径。
    final sheetNames = _xlsxSheetNames(zip);
    final sheets =
        zip.names
            .where((n) => RegExp(r'^xl/worksheets/sheet\d+\.xml$').hasMatch(n))
            .toList()
          ..sort(
            (a, b) =>
                a.length != b.length ? a.length - b.length : a.compareTo(b),
          );
    final buf = StringBuffer();
    for (final n in sheets) {
      final xml = zip.readText(n);
      if (xml == null) continue;
      final label = sheetNames[n] ?? 'Sheet ${_sheetNum(n)}';
      final text = _xlsxSheetToText(xml, shared);
      if (text.trim().isEmpty) continue;
      buf.writeln('--- $label ---');
      buf.writeln(text.trimRight());
      buf.writeln();
      if (buf.length > maxChars) break;
    }
    final raw = _normalizeLines(buf.toString());
    return _finish(
      'xlsx',
      raw,
      maxChars,
      sheets: sheets.length,
      markdown: tsvSectionsToMarkdown(raw),
    );
  }

  static int _sheetNum(String name) {
    final m = RegExp(r'sheet(\d+)\.xml$').firstMatch(name);
    return int.tryParse(m?.group(1) ?? '') ?? 0;
  }

  /// sharedStrings.xml：`<si>` 顺序即索引，内部 `<t>` 拼接（含 `<r>` 富文本）。
  static List<String> _xlsxSharedStrings(String? xml) {
    if (xml == null) return const [];
    final out = <String>[];
    final siRe = RegExp(r'<si\b[^>]*>([\s\S]*?)</si>', caseSensitive: false);
    final tRe = RegExp(r'<t(?:\s[^>]*)?>([\s\S]*?)</t>', caseSensitive: false);
    for (final si in siRe.allMatches(xml)) {
      final inner = si.group(1) ?? '';
      final sb = StringBuffer();
      for (final t in tRe.allMatches(inner)) {
        sb.write(_xmlUnescape(t.group(1) ?? ''));
      }
      out.add(sb.toString());
    }
    return out;
  }

  /// 工作簿表名映射：wb.xml 的 sheet 顺序 + rels 的 rId→target。
  static Map<String, String> _xlsxSheetNames(_ZipReader zip) {
    final result = <String, String>{};
    final wb = zip.readText('xl/workbook.xml');
    final rels = zip.readText('xl/_rels/workbook.xml.rels');
    if (wb == null || rels == null) return result;
    final ridToTarget = <String, String>{};
    final relRe = RegExp(
      r'<Relationship\b[^>]*\bId="([^"]+)"[^>]*\bTarget="([^"]+)"',
      caseSensitive: false,
    );
    for (final m in relRe.allMatches(rels)) {
      final target = m.group(2)!.replaceFirst(RegExp(r'^/'), '');
      ridToTarget[m.group(1)!] = target.startsWith('xl/')
          ? target
          : 'xl/${target.replaceFirst(RegExp(r'^\./'), '')}';
    }
    // B21：属性顺序不敏感——此前单一正则要求 name 在 r:id 前，顺序不同的
    // workbook.xml（部分生成器把 r:id 写前面）整表回退 'Sheet N'。
    final sheetTagRe = RegExp(r'<sheet\b[^>]*>', caseSensitive: false);
    for (final m in sheetTagRe.allMatches(wb)) {
      final tag = m.group(0)!;
      final nameM = RegExp(
        r'\bname="([^"]*)"',
        caseSensitive: false,
      ).firstMatch(tag);
      final ridM = RegExp(
        r'\br:id="([^"]+)"',
        caseSensitive: false,
      ).firstMatch(tag);
      if (nameM == null || ridM == null) continue;
      final target = ridToTarget[ridM.group(1)!];
      if (target != null) {
        result[_stripDotSegments(target)] = _xmlUnescape(nameM.group(1)!);
      }
    }
    return result;
  }

  static String _stripDotSegments(String path) {
    final parts = <String>[];
    for (final seg in path.split('/')) {
      if (seg == '.' || seg.isEmpty) continue;
      if (seg == '..') {
        if (parts.isNotEmpty) parts.removeLast();
      } else {
        parts.add(seg);
      }
    }
    return parts.join('/');
  }

  /// 单表：`<row>` 换行、`<c>` 之间制表；`t="s"` 查共享串，
  /// `t="inlineStr"` 取 `<is><t>`，其余取 `<v>` 原文。
  static String _xlsxSheetToText(String xml, List<String> shared) {
    final out = StringBuffer();
    final rowRe = RegExp(r'<row\b[^>]*>([\s\S]*?)</row>', caseSensitive: false);
    final cellRe = RegExp(
      r'<c\b([^>]*)>([\s\S]*?)</c>|<c\b([^>]*)/>',
      caseSensitive: false,
    );
    final vRe = RegExp(r'<v(?:\s[^>]*)?>([\s\S]*?)</v>', caseSensitive: false);
    final tRe = RegExp(r'<t(?:\s[^>]*)?>([\s\S]*?)</t>', caseSensitive: false);
    for (final row in rowRe.allMatches(xml)) {
      final cells = <String>[];
      for (final c in cellRe.allMatches(row.group(1) ?? '')) {
        final attrs = c.group(1) ?? c.group(3) ?? '';
        final body = c.group(2) ?? '';
        final type = _attrValue(attrs, 't');
        if (type == 'inlineStr') {
          final sb = StringBuffer();
          for (final t in tRe.allMatches(body)) {
            sb.write(_xmlUnescape(t.group(1) ?? ''));
          }
          cells.add(sb.toString());
          continue;
        }
        final vm = vRe.firstMatch(body);
        final v = vm == null ? '' : _xmlUnescape(vm.group(1) ?? '');
        if (type == 's') {
          final i = int.tryParse(v.trim());
          cells.add(i != null && i >= 0 && i < shared.length ? shared[i] : '');
        } else {
          cells.add(v);
        }
      }
      // 整行空则跳过，减少噪音。
      if (cells.any((e) => e.trim().isNotEmpty)) {
        out.writeln(cells.join('\t').trimRight());
      }
    }
    return out.toString();
  }

  static String _attrValue(String attrs, String name) {
    final m = RegExp(
      '\\b$name="([^"]*)"',
      caseSensitive: false,
    ).firstMatch(attrs);
    return m?.group(1) ?? '';
  }

  // ------------------------------------------------------------------ PDF

  /// PDF 文本抽取：优先解 FlateDecode 内容流再抓 Tj/TJ 算子；
  /// 失败回退到未压缩的括号串扫描（旧行为）。全程有界。
  static DocumentText _extractPdf(Uint8List bytes, int maxChars) {
    final out = StringBuffer();
    final raw = latin1.decode(bytes, allowInvalid: true);
    // 1) 压缩内容流：... stream <bytes> endstream，判断前缀字典是否 FlateDecode。
    final streamRe = RegExp(r'stream\r?\n', caseSensitive: false);
    var searched = 0;
    for (final m in streamRe.allMatches(raw)) {
      if (out.length > maxChars || searched > 2000) break;
      // B2（2026-12-22）：endstream 内部含子串 stream\n——每个 endstream 都
      // 产生幻影匹配：①幻影计入 searched 预算，内容流 >1000 的 PDF 尾部
      // 被静默跳过；②对垃圾字节发起 inflate；③endstream 定位错位。
      // 匹配起点前 3 字符为 end 即跳过且不计预算（PDFBox COSParser 同口径
      // 显式区分 stream/endstream 关键字）。
      if (m.start >= 3 &&
          raw.substring(m.start - 3, m.start).toLowerCase() == 'end') {
        continue;
      }
      searched++;
      final start = m.end;
      final end = raw.indexOf('endstream', start);
      if (end < 0) continue;
      var dataEnd = end;
      if (dataEnd > start && raw[dataEnd - 1] == '\n') dataEnd--;
      if (dataEnd > start && raw[dataEnd - 1] == '\r') dataEnd--;
      if (dataEnd <= start) continue;
      // 字典窗口：stream 前 260 字节。
      final dictStart = start - 260 < 0 ? 0 : start - 260;
      final dict = raw.substring(dictStart, start);
      // B3：二进制内容里随机出现 'stream\n' 字节序即误判为流起点，解压失败/
      // 产出垃圾文本（污染输出，仅靠 maxChars 兜底）。真正的流前面必然有
      // 字典 `<< ... >>`，不满足即跳过该匹配。
      if (!dict.contains('<<')) continue;
      final isFlate = dict.contains('FlateDecode');
      List<int> content;
      if (isFlate) {
        final decoded = _inflate(bytes.sublist(start, dataEnd));
        if (decoded == null) continue;
        content = decoded;
      } else {
        content = bytes.sublist(start, dataEnd);
      }
      final text = _pdfContentStreamToText(content);
      if (text.trim().isNotEmpty) {
        out.write(text);
        out.write('\n');
      }
    }
    // 2) 回退：未压缩的括号串。
    if (out.toString().trim().isEmpty) {
      final fallback = _pdfRawParenScan(raw);
      if (fallback.trim().isNotEmpty) out.write(fallback);
    }
    final raw2 = _normalizeLines(out.toString());
    return _finish('pdf', raw2, maxChars);
  }

  /// 有界 inflate：RawZLibFilter 增量解码，边解边计数，超 [maxBytes] 立即中止。
  /// 不用一次性 decode：伪造超小 uncompSize 的 zip bomb 会在 decode 完成前
  /// 就把内存撑爆（压缩比最高约 1032:1，8MB 输入可膨胀到 ~8GB）。
  static Uint8List? _inflate(List<int> data, {int maxBytes = maxEntryBytes}) {
    // raw=true 对应裸 deflate（zip 条目），raw=false 对应 zlib 包装（PDF 流）。
    for (final raw in const [true, false]) {
      try {
        final filter = RawZLibFilter.inflateFilter(raw: raw);
        filter.process(data, 0, data.length);
        final out = BytesBuilder();
        while (true) {
          final chunk = filter.processed(flush: false);
          if (chunk == null || chunk.isEmpty) break;
          out.add(chunk);
          if (out.length > maxBytes) return null;
        }
        final tail = filter.processed();
        if (tail != null && tail.isNotEmpty) out.add(tail);
        if (out.length > maxBytes) return null;
        return out.toBytes();
      } catch (_) {
        continue;
      }
    }
    return null;
  }

  /// 从内容流抓文本算子：`(..) Tj`、`[..] TJ`、`'`、`"`；换行算子 T*/Td/TD。
  static String _pdfContentStreamToText(List<int> content) {
    // 内容流里的字节串用 latin1 处理，再对每段做转义还原。
    final s = latin1.decode(content, allowInvalid: true);
    final out = StringBuffer();
    var i = 0;
    final n = s.length;
    final line = StringBuffer();
    while (i < n) {
      final c = s.codeUnitAt(i);
      if (c == 0x28) {
        // '(' 字面串
        final parsed = _readPdfLiteralString(s, i);
        if (parsed == null) {
          i++;
          continue;
        }
        line.write(parsed.text);
        i = parsed.next;
        continue;
      }
      if (c == 0x5B) {
        // '[' 数组（TJ）：抓其中字面串
        var j = i + 1;
        while (j < n && s.codeUnitAt(j) != 0x5D) {
          if (s.codeUnitAt(j) == 0x28) {
            final parsed = _readPdfLiteralString(s, j);
            if (parsed == null) break;
            line.write(parsed.text);
            j = parsed.next;
          } else {
            j++;
          }
        }
        i = j + 1;
        continue;
      }
      if (c == 0x3C && (i + 1 >= n || s.codeUnitAt(i + 1) != 0x3C)) {
        // B2：hex 字面串 `<hexdata>`（CJK 常见，UTF-16BE 带 BOM FEFF）。
        var j = i + 1;
        while (j < n && s.codeUnitAt(j) != 0x3E) {
          j++;
        }
        if (j < n) {
          line.write(_decodePdfHexString(s.substring(i + 1, j)));
          i = j + 1;
          continue;
        }
      }
      if (c == 0x54 && i + 1 < n) {
        final nx = s.codeUnitAt(i + 1);
        // T* / Td / TD / Tj / TJ：触发换行或结束一行。
        // B2：Tj/TJ 也折行——部分 PDF 每行仅一个 Tj 且无 T*，不折行会把
        // 全文挤成一行（Tj 为主的 PDF 尤其明显）。
        if (nx == 0x2A ||
            nx == 0x64 ||
            nx == 0x44 ||
            nx == 0x6A ||
            nx == 0x4A) {
          if (line.isNotEmpty) {
            out.writeln(line.toString());
            line.clear();
          }
        }
        i += 2;
        continue;
      }
      if (c == 0x27 || c == 0x22) {
        if (line.isNotEmpty) {
          out.writeln(line.toString());
          line.clear();
        }
        i++;
        continue;
      }
      i++;
    }
    if (line.isNotEmpty) out.writeln(line.toString());
    return out.toString();
  }

  /// 读取 PDF 字面串 `(...)`，处理转义（含八进制）。返回文本与下一位置。
  static _PdfString? _readPdfLiteralString(String s, int start) {
    if (s.codeUnitAt(start) != 0x28) return null;
    final sb = StringBuffer();
    var depth = 1;
    var i = start + 1;
    final n = s.length;
    while (i < n) {
      final c = s.codeUnitAt(i);
      if (c == 0x5C) {
        // 反斜杠转义
        if (i + 1 >= n) break;
        final e = s.codeUnitAt(i + 1);
        switch (e) {
          case 0x6E: // n
            sb.write('\n');
            i += 2;
            break;
          case 0x72: // r
            sb.write('\r');
            i += 2;
            break;
          case 0x74: // t
            sb.write('\t');
            i += 2;
            break;
          case 0x62: // b
            sb.write('\b');
            i += 2;
            break;
          case 0x66: // f
            sb.write('\f');
            i += 2;
            break;
          case 0x28:
          case 0x29:
          case 0x5C:
            sb.writeCharCode(e);
            i += 2;
            break;
          default:
            if (e >= 0x30 && e <= 0x37) {
              // 最多 3 位八进制
              var oct = 0;
              var k = 0;
              var j = i + 1;
              while (k < 3 && j < n) {
                final d = s.codeUnitAt(j);
                if (d < 0x30 || d > 0x37) break;
                oct = oct * 8 + (d - 0x30);
                j++;
                k++;
              }
              sb.writeCharCode(oct & 0xFF);
              i = j;
            } else {
              sb.writeCharCode(e);
              i += 2;
            }
        }
        continue;
      }
      if (c == 0x28) {
        depth++;
        sb.writeCharCode(c);
        i++;
        continue;
      }
      if (c == 0x29) {
        depth--;
        if (depth == 0) return _PdfString(sb.toString(), i + 1);
        sb.writeCharCode(c);
        i++;
        continue;
      }
      sb.writeCharCode(c);
      i++;
    }
    return _PdfString(sb.toString(), n);
  }

  /// 未压缩括号串回退（旧行为，收敛为一行）。
  static String _pdfRawParenScan(String raw) {
    final buf = StringBuffer();
    final paren = RegExp(r'\((?:\\.|[^\\()])+\)');
    for (final m in paren.allMatches(raw)) {
      if (buf.length > 8192) break;
      var s = m.group(0)!;
      s = s.substring(1, s.length - 1).replaceAll(RegExp(r'\\(.)'), r'$1');
      final t = s.trim();
      if (t.length >= 2) buf.writeln(t);
    }
    return buf.toString();
  }

  // --------------------------------------------------------------------- ODF

  static DocumentText _extractOdf(Uint8List bytes, String ext, int maxChars) {
    final zip = _ZipReader(bytes);
    final xml = zip.readText('content.xml');
    if (xml == null) {
      return _finish(ext.substring(1), '', maxChars);
    }
    final result = odfExtract(xml, ext.substring(1));
    final note = ext == '.ods' ? _odfSheetCount(xml) : null;
    return _finish(
      ext.substring(1),
      _normalizeLines(result.text),
      maxChars,
      sheets: note,
      markdown: result.markdown,
    );
  }

  static int _odfSheetCount(String xml) =>
      RegExp(r'<table:table(?:\s|>)', caseSensitive: false).allMatches(xml).length;

  static DocumentText _extractRtf(Uint8List bytes, int maxChars) {
    final rtf = latin1.decode(bytes, allowInvalid: true);
    final text = _normalizeLines(rtfToPlainText(rtf));
    return _finish('rtf', text, maxChars);
  }

  // --------------------------------------------------------------- helpers

  static DocumentText _finish(
    String kind,
    String text,
    int maxChars, {
    int? slides,
    int? sheets,
    String? markdown,
  }) {
    var body = text;
    var truncated = false;
    if (body.length > maxChars) {
      // B4：截断点避让 UTF-16 代理对——落点在 emoji/生僻字中间会产生孤代理，
      // 与 agent_runner rereadActiveFilesBlock 同口径。
      var cut = maxChars;
      if (cut > 0 &&
          cut < body.length &&
          _isHighSurrogate(body.codeUnitAt(cut - 1))) {
        cut -= 1;
      }
      body = body.substring(0, cut);
      truncated = true;
    }
    var note = '';
    if (body.trim().isNotEmpty) {
      if (slides != null) note = '共 $slides 张幻灯片';
      if (sheets != null) note = '共 $sheets 个工作表';
    } else {
      note = '未提取到可读文本（可能是扫描件/纯图片/加密文档）';
    }
    var rich = markdown;
    if (rich != null && rich.length > maxChars) {
      rich = rich.substring(0, maxChars);
      truncated = true;
    }
    return DocumentText(
      kind: kind,
      text: body,
      note: note,
      truncated: truncated,
      markdown: rich,
    );
  }

  static bool _isHighSurrogate(int u) => u >= 0xD800 && u <= 0xDBFF;

  /// B2：hex 字面串 `<hexdata>` 解码：去空白后两位一组；带 BOM（FEFF）按
  /// UTF-16BE 解码，否则按 latin1 直译（PDFDocEncoding 近似）。
  static String _decodePdfHexString(String hex) {
    final clean = hex.replaceAll(RegExp(r'\s+'), '');
    if (clean.isEmpty) return '';
    final bytes = <int>[];
    var k = 0;
    while (k + 1 < clean.length) {
      bytes.add(int.parse(clean.substring(k, k + 2), radix: 16));
      k += 2;
    }
    if (k < clean.length) {
      bytes.add(int.parse('0${clean.substring(k)}', radix: 16));
    }
    if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
      final units = <int>[];
      for (var i = 2; i + 1 < bytes.length; i += 2) {
        units.add((bytes[i] << 8) | bytes[i + 1]);
      }
      return String.fromCharCodes(units);
    }
    return latin1.decode(bytes, allowInvalid: true);
  }

  static String _normalizeLines(String s) => s
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .replaceAll(RegExp(r'[ \t]+\n'), '\n')
      .replaceAll(RegExp(r'\n{3,}'), '\n\n')
      .trim();

  /// 最小 XML 实体还原。
  static String _xmlUnescape(String s) {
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
}

class _PdfString {
  _PdfString(this.text, this.next);
  final String text;
  final int next;
}

/// 极简 ZIP 读取器（仅 deflate/stored，够读 OOXML）。
class _ZipReader {
  _ZipReader(this.bytes) {
    _parse();
  }

  final Uint8List bytes;
  final Map<String, _ZipEntry> _entries = {};

  Iterable<String> get names => _entries.keys;

  void _parse() {
    final n = bytes.length;
    if (n < 22) return;
    // EOCD：从尾部找 0x06054b50（注释最长 65535）。
    var eocd = -1;
    final minStart = n - 22 - 65535 < 0 ? 0 : n - 22 - 65535;
    for (var i = n - 22; i >= minStart; i--) {
      if (_u32(i) == 0x06054b50) {
        eocd = i;
        break;
      }
    }
    if (eocd < 0) return;
    var offset = _u32(eocd + 16);
    var count = 0;
    while (offset + 46 <= n &&
        _u32(offset) == 0x02014b50 &&
        count < DocumentReader.maxZipEntries) {
      count++;
      final method = _u16(offset + 10);
      final compSize = _u32(offset + 20);
      final uncompSize = _u32(offset + 24);
      final nameLen = _u16(offset + 28);
      final extraLen = _u16(offset + 30);
      final commentLen = _u16(offset + 32);
      final localOffset = _u32(offset + 42);
      if (offset + 46 + nameLen > n) break;
      final name = utf8.decode(
        bytes.sublist(offset + 46, offset + 46 + nameLen),
        allowMalformed: true,
      );
      if (localOffset + 30 <= n && _u32(localOffset) == 0x04034b50) {
        final lNameLen = _u16(localOffset + 26);
        final lExtraLen = _u16(localOffset + 28);
        final dataStart = localOffset + 30 + lNameLen + lExtraLen;
        _entries[name] = _ZipEntry(
          dataStart: dataStart,
          compSize: compSize,
          uncompSize: uncompSize,
          method: method,
        );
      }
      offset += 46 + nameLen + extraLen + commentLen;
    }
    // B18：EOCD 总条目数仅作参考（部分写工具不填），不参与遍历终止；
    // 原读取值只喂给 assert(total >= 0) 恒真死断言（_u16 无符号），
    // 断言与读取一并删除。
  }

  String? readText(String name) {
    final bytesOut = read(name);
    if (bytesOut == null) return null;
    return utf8.decode(bytesOut, allowMalformed: true);
  }

  Uint8List? read(String name) {
    final e = _entries[name];
    if (e == null) return null;
    if (e.uncompSize > DocumentReader.maxEntryBytes) return null;
    final end = e.dataStart + e.compSize;
    if (e.dataStart < 0 || end > bytes.length) return null;
    final data = bytes.sublist(e.dataStart, end);
    if (e.method == 0) {
      return data.length > DocumentReader.maxEntryBytes ? null : data;
    }
    if (e.method == 8) {
      return DocumentReader._inflate(data);
    }
    return null;
  }

  int _u16(int i) => bytes[i] | (bytes[i + 1] << 8);
  int _u32(int i) =>
      bytes[i] |
      (bytes[i + 1] << 8) |
      (bytes[i + 2] << 16) |
      (bytes[i + 3] << 24);
}

class _ZipEntry {
  _ZipEntry({
    required this.dataStart,
    required this.compSize,
    required this.uncompSize,
    required this.method,
  });
  final int dataStart;
  final int compSize;
  final int uncompSize;
  final int method;
}
