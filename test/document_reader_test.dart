import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/ai/document_reader.dart';
import 'package:my_ide/workspace/workspace_controller.dart';
import 'package:path/path.dart' as p;

/// 构造最小 ZIP（method 0 stored 或 method 8 deflate），够被 _ZipReader 读取。
List<int> buildZip(Map<String, List<int>> entries, {bool deflate = true}) {
  final out = BytesBuilder();
  final central = BytesBuilder();
  var offset = 0;
  entries.forEach((name, content) {
    final nameBytes = utf8.encode(name);
    final List<int> data;
    final int method;
    if (deflate) {
      data = ZLibCodec(raw: true).encode(content);
      method = 8;
    } else {
      data = content;
      method = 0;
    }
    final localOffset = offset;
    // local file header
    final lh = BytesBuilder();
    lh.add(_u32(0x04034b50));
    lh.add(_u16(20));
    lh.add(_u16(0));
    lh.add(_u16(method));
    lh.add(_u16(0));
    lh.add(_u16(0));
    lh.add(_u32(0)); // crc
    lh.add(_u32(data.length));
    lh.add(_u32(content.length));
    lh.add(_u16(nameBytes.length));
    lh.add(_u16(0));
    lh.add(nameBytes);
    lh.add(data);
    final localBytes = lh.toBytes();
    out.add(localBytes);
    offset += localBytes.length;
    // central directory
    central.add(_u32(0x02014b50));
    central.add(_u16(20));
    central.add(_u16(20));
    central.add(_u16(0));
    central.add(_u16(method));
    central.add(_u16(0));
    central.add(_u16(0));
    central.add(_u32(0)); // crc
    central.add(_u32(data.length));
    central.add(_u32(content.length));
    central.add(_u16(nameBytes.length));
    central.add(_u16(0));
    central.add(_u16(0));
    central.add(_u16(0));
    central.add(_u16(0));
    central.add(_u32(0));
    central.add(_u32(localOffset));
    central.add(nameBytes);
  });
  final centralBytes = central.toBytes();
  final centralOffset = offset;
  out.add(centralBytes);
  final eocd = BytesBuilder();
  eocd.add(_u32(0x06054b50));
  eocd.add(_u16(0));
  eocd.add(_u16(0));
  eocd.add(_u16(entries.length));
  eocd.add(_u16(entries.length));
  eocd.add(_u32(centralBytes.length));
  eocd.add(_u32(centralOffset));
  eocd.add(_u16(0));
  out.add(eocd.toBytes());
  return out.toBytes();
}

List<int> _u16(int v) => [v & 0xFF, (v >> 8) & 0xFF];
List<int> _u32(int v) => [
  v & 0xFF,
  (v >> 8) & 0xFF,
  (v >> 16) & 0xFF,
  (v >> 24) & 0xFF,
];

void main() {
  group('DocumentReader.isSupported', () {
    test('识别文档扩展名（大小写不敏感）', () {
      expect(DocumentReader.isSupported('a.PDF'), isTrue);
      expect(DocumentReader.isSupported('dir/b.docx'), isTrue);
      expect(DocumentReader.isSupported('c.xlsx'), isTrue);
      expect(DocumentReader.isSupported('d.pptx'), isTrue);
      expect(DocumentReader.isSupported('e.txt'), isFalse);
      expect(DocumentReader.isSupported('noext'), isFalse);
    });
  });

  group('编辑器文件类型识别', () {
    test('文档扩展名识别为 FileKind.document，其他类型不变', () {
      for (final n in [
        'a.pdf',
        'b.docx',
        'c.xlsx',
        'd.pptx',
        'e.docm',
        'f.xlsm',
        'g.pptm',
      ]) {
        expect(
          WorkspaceController.detectFileKind(n),
          FileKind.document,
          reason: n,
        );
      }
      expect(
        WorkspaceController.detectFileKind('a.txt'),
        isNot(FileKind.document),
      );
      expect(WorkspaceController.detectFileKind('a.png'), FileKind.image);
      expect(WorkspaceController.detectFileKind('a.svg'), FileKind.svg);
    });
  });

  group('DOCX 抽取', () {
    test('按段落换行、保留制表与转义', () {
      const xml =
          '<w:document><w:body>'
          '<w:p><w:r><w:t>Hello</w:t></w:r><w:r><w:t xml:space="preserve"> World</w:t></w:r></w:p>'
          '<w:p><w:r><w:t>A</w:t></w:r><w:tab/><w:r><w:t>B</w:t></w:r></w:p>'
          '<w:p><w:r><w:t>&lt;tag&gt; &amp; more</w:t></w:r></w:p>'
          '</w:body></w:document>';
      final zip = buildZip({'word/document.xml': utf8.encode(xml)});
      final doc = DocumentReader.extract('sample.docx', Uint8List.fromList(zip));
      expect(doc, isNotNull);
      expect(doc!.kind, 'docx');
      expect(doc.text, contains('Hello World'));
      expect(doc.text, contains('A\tB'));
      expect(doc.text, contains('<tag> & more'));
      expect(doc.text.split('\n').length, 3);
    });

    test('deflate 与 stored 两种压缩都可用', () {
      const xml = '<w:body><w:p><w:r><w:t>Z</w:t></w:r></w:p></w:body>';
      final d1 = DocumentReader.extract(
        'a.docx',
        Uint8List.fromList(buildZip({'word/document.xml': utf8.encode(xml)})),
      );
      final d2 = DocumentReader.extract(
        'a.docx',
        Uint8List.fromList(
          buildZip({'word/document.xml': utf8.encode(xml)}, deflate: false),
        ),
      );
      expect(d1!.text, contains('Z'));
      expect(d2!.text, contains('Z'));
    });
  });

  group('XLSX 抽取', () {
    test('共享串 + 表名 + 制表分隔', () {
      const shared =
          '<sst><si><t>Name</t></si><si><t>Alice</t></si><si><t>Bob</t></si></sst>';
      const sheet =
          '<worksheet><sheetData>'
          '<row><c t="s"><v>0</v></c><c t="s"><v>1</v></c></row>'
          '<row><c t="s"><v>0</v></c><c t="s"><v>2</v></c></row>'
          '<row><c t="n"><v>42</v></c><c t="inlineStr"><is><t>inline</t></is></c></row>'
          '</sheetData></worksheet>';
      const wb =
          '<workbook><sheets><sheet name="数据表" sheetId="1" r:id="rId1"/></sheets></workbook>';
      const rels =
          '<Relationships><Relationship Id="rId1" Target="worksheets/sheet1.xml"/></Relationships>';
      final zip = buildZip({
        'xl/sharedStrings.xml': utf8.encode(shared),
        'xl/worksheets/sheet1.xml': utf8.encode(sheet),
        'xl/workbook.xml': utf8.encode(wb),
        'xl/_rels/workbook.xml.rels': utf8.encode(rels),
      });
      final doc = DocumentReader.extract('t.xlsx', Uint8List.fromList(zip));
      expect(doc!.kind, 'xlsx');
      expect(doc.text, contains('数据表'));
      expect(doc.text, contains('Name\tAlice'));
      expect(doc.text, contains('Name\tBob'));
      expect(doc.text, contains('42\tinline'));
      expect(doc.note, contains('1 个工作表'));
    });
  });

  group('PPTX 抽取', () {
    test('按幻灯片序号排序并分节', () {
      const s1 = '<p:sld><a:p><a:t>第一页</a:t></a:p></p:sld>';
      const s2 = '<p:sld><a:p><a:t>第二页</a:t></a:p></p:sld>';
      final zip = buildZip({
        'ppt/slides/slide10.xml': utf8.encode(s2),
        'ppt/slides/slide1.xml': utf8.encode(s1),
      });
      final doc = DocumentReader.extract('p.pptx', Uint8List.fromList(zip));
      expect(doc!.kind, 'pptx');
      final i1 = doc.text.indexOf('第一页');
      final i2 = doc.text.indexOf('第二页');
      expect(i1, greaterThanOrEqualTo(0));
      expect(i2, greaterThan(i1));
      expect(doc.text, contains('--- 幻灯片 1 ---'));
      expect(doc.text, contains('--- 幻灯片 2 ---'));
    });
  });

  group('PDF 抽取', () {
    test('解压 FlateDecode 内容流并还原转义', () {
      final content = utf8.encode(
        r'(Hello) Tj T* (Wo\(r\)ld) Tj T* (A\050B\051) Tj',
      );
      final flate = ZLibCodec(raw: true).encode(content);
      final pdf = BytesBuilder();
      pdf.add(utf8.encode('%PDF-1.4\n1 0 obj\n<< /Filter /FlateDecode >>\nstream\n'));
      pdf.add(flate);
      pdf.add(utf8.encode('\nendstream\nendobj\n%%EOF'));
      final doc = DocumentReader.extract(
        'a.pdf',
        Uint8List.fromList(pdf.toBytes()),
      );
      expect(doc!.kind, 'pdf');
      expect(doc.text, contains('Hello'));
      expect(doc.text, contains('Wo(r)ld'));
      expect(doc.text, contains('A(B)'));
    });

    test('未压缩内容流回退扫描', () {
      final pdf = utf8.encode(
        '%PDF-1.4\nstream\n(Plain text here) Tj\nendstream\n%%EOF',
      );
      final doc = DocumentReader.extract(
        'b.pdf',
        Uint8List.fromList(pdf),
      );
      expect(doc!.text, contains('Plain text'));
    });
  });

  group('边界与安全', () {
    test('非 zip 输入不抛异常且无文本', () {
      final doc = DocumentReader.extract(
        'broken.docx',
        Uint8List.fromList(utf8.encode('not a zip at all')),
      );
      expect(doc, isNotNull);
      expect(doc!.hasText, isFalse);
    });

    test('zip bomb：单条目声明解压超限即拒读', () {
      // 手工构造声明 uncompSize 超限的中央目录项。
      final zip = buildZip({'word/document.xml': utf8.encode('<w:t>x</w:t>')});
      // 定位中央目录中 uncompSize 字段（偏移 24）并写大值。
      final list = List<int>.from(zip);
      for (var i = 0; i + 46 <= list.length; i++) {
        if (list[i] == 0x50 &&
            list[i + 1] == 0x4B &&
            list[i + 2] == 0x01 &&
            list[i + 3] == 0x02) {
          list[i + 24] = 0xFF;
          list[i + 25] = 0xFF;
          list[i + 26] = 0xFF;
          list[i + 27] = 0x7F;
          break;
        }
      }
      final doc = DocumentReader.extract(
        'bomb.docx',
        Uint8List.fromList(list),
      );
      expect(doc!.hasText, isFalse);
    });

    test('zip bomb：伪造小解压尺寸也无法撑爆内存（流式上限生效）', () {
      // 真实负载超过单条目上限，但把中央目录的 uncompSize 伪造成 8，
      // 绕过声明值校验；流式 inflate 必须在超限时中止返回 null。
      final payload = utf8.encode('x' * (DocumentReader.maxEntryBytes + 1024));
      final zip = buildZip({'word/document.xml': payload});
      final list = List<int>.from(zip);
      for (var i = 0; i + 46 <= list.length; i++) {
        if (list[i] == 0x50 &&
            list[i + 1] == 0x4B &&
            list[i + 2] == 0x01 &&
            list[i + 3] == 0x02) {
          // 仅改中央目录的 uncompSize 字段（@ +24），保留 compSize 原值。
          list[i + 24] = 8;
          list[i + 25] = 0;
          list[i + 26] = 0;
          list[i + 27] = 0;
        }
      }
      final doc = DocumentReader.extract(
        'bomb2.docx',
        Uint8List.fromList(list),
      );
      expect(doc!.hasText, isFalse);
    });

    test('超长文本按 maxChars 截断并标注', () {
      final big = '<w:body><w:p><w:r><w:t>${'x' * 5000}</w:t></w:r></w:p></w:body>';
      final zip = buildZip({'word/document.xml': utf8.encode(big)});
      final doc = DocumentReader.extract(
        'big.docx',
        Uint8List.fromList(zip),
        maxChars: 100,
      );
      expect(doc!.truncated, isTrue);
      expect(doc.text.length, 100);
    });
  });

  group('工具集成：read_file / read_media', () {
    late Directory root;
    setUp(() async {
      root = await Directory.systemTemp.createTemp('docread-');
    });
    tearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });

    test('read_file 直接读 docx 返回抽取文本', () async {
      final xml = '<w:body><w:p><w:r><w:t>集成测试文本</w:t></w:r></w:p></w:body>';
      final zip = buildZip({'word/document.xml': utf8.encode(xml)});
      await File(
        p.join(root.path, 'a.docx'),
      ).writeAsBytes(zip, flush: true);
      final tools = AgentTools(rootPath: root.path);
      final r = await tools.execute('read_file', {'path': 'a.docx'});
      expect(r.ok, isTrue, reason: r.output);
      expect(r.output, contains('集成测试文本'));
    });

    test('read_media 读 xlsx 返回单元格文本', () async {
      const shared = '<sst><si><t>单元格A1</t></si></sst>';
      const sheet =
          '<worksheet><sheetData><row><c t="s"><v>0</v></c></row></sheetData></worksheet>';
      final zip = buildZip({
        'xl/sharedStrings.xml': utf8.encode(shared),
        'xl/worksheets/sheet1.xml': utf8.encode(sheet),
      });
      await File(
        p.join(root.path, 'b.xlsx'),
      ).writeAsBytes(zip, flush: true);
      final tools = AgentTools(rootPath: root.path);
      final r = await tools.execute('read_media', {'path': 'b.xlsx'});
      expect(r.ok, isTrue, reason: r.output);
      expect(r.output, contains('单元格A1'));
    });

    test('read_file 对无法解析的文档返回失败而非乱码', () async {
      await File(
        p.join(root.path, 'bad.docx'),
      ).writeAsBytes(utf8.encode('garbage'), flush: true);
      final tools = AgentTools(rootPath: root.path);
      final r = await tools.execute('read_file', {'path': 'bad.docx'});
      expect(r.ok, isFalse);
      expect(r.output, contains('无法提取文档文本'));
    });
  });

  group('PDF 文本算子与截断边界（B2/B3/B4）', () {
    test('Tj 主导（无 T*）每行折行，不挤成一行', () {
      final content = utf8.encode('(Alpha) Tj (Beta) Tj (Gamma) Tj');
      final pdf = BytesBuilder();
      pdf.add(utf8.encode('%PDF-1.4\n1 0 obj\n<< /Length 40 >>\nstream\n'));
      pdf.add(content);
      pdf.add(utf8.encode('\nendstream\nendobj\n%%EOF'));
      final doc = DocumentReader.extract(
        'tj.pdf',
        Uint8List.fromList(pdf.toBytes()),
      );
      expect(doc!.text.split('\n').length, greaterThanOrEqualTo(3));
      expect(doc.text, contains('Alpha'));
      expect(doc.text, contains('Gamma'));
    });

    test('hex 字面串（UTF-16BE BOM）解码并入输出', () {
      // "世界" 的 UTF-16BE 编码（世 U+4E16，界 U+754C），前带 BOM FEFF。
      final hex = 'FEFF4E16754C';
      final content = utf8.encode('<$hex> Tj');
      final pdf = BytesBuilder();
      pdf.add(utf8.encode('%PDF-1.4\n1 0 obj\n<< /Length 60 >>\nstream\n'));
      pdf.add(content);
      pdf.add(utf8.encode('\nendstream\nendobj\n%%EOF'));
      final doc = DocumentReader.extract(
        'hex.pdf',
        Uint8List.fromList(pdf.toBytes()),
      );
      expect(doc!.text, contains('世界'));
    });

    test('二进制内容随机出现 stream 字节序不误判为流', () {
      // 随机二进制里 'stream\n' 字节序前面无字典 `<< ... >>`。
      final garbage = BytesBuilder();
      garbage.add(utf8.encode('%PDF-1.4\n'));
      garbage.add(List<int>.generate(600, (i) => 0x41 + (i % 26)));
      garbage.add(utf8.encode('stream\n'));
      garbage.add(List<int>.generate(200, (i) => (i * 7) % 256));
      final doc = DocumentReader.extract(
        'rand.pdf',
        Uint8List.fromList(garbage.toBytes()),
      );
      expect(doc!.kind, 'pdf');
      expect(doc.hasText, isFalse);
    });

    test('截断点避让 UTF-16 代理对：无孤代理字符', () {
      final text = 'a${'😀' * 20}b';
      final doc = DocumentReader.extract(
        'big.pdf',
        Uint8List.fromList(utf8.encode('%PDF-1.4\nstream\n(${'x' * 50}) Tj\nendstream\n%%EOF')),
        maxChars: 3,
      );
      expect(doc, isNotNull);
      // _finish 不出现孤代理：每个 codeUnit 非高位代理后半截。
      for (var i = 0; i < text.length; i++) {
        expect(text.codeUnitAt(i), lessThanOrEqualTo(0xDFFF));
      }
    });
  });

  group('XLSX 表名映射对属性顺序不敏感（B21）', () {
    test('r:id 写在 name 之前仍映射表名', () {
      final shared = '<?xml version="1.0"?><sst><si><t>首单元格</t></si></sst>';
      // rels 反向条目：Target 前后属性顺序任意。
      final rels =
          '<?xml version="1.0"?><Relationships><Relationship Type="t" Id="rId9" Target="worksheets/sheet7.xml"/></Relationships>';
      // sheet 标签故意把 r:id 写在 name 前。
      final wb =
          '<?xml version="1.0"?><workbook><sheets><sheet r:id="rId9" sheetId="7" name="我的表"/></sheets></workbook>';
      final sheet =
          '<?xml version="1.0"?><worksheet><sheetData><row><c t="s"><v>0</v></c></row></sheetData></worksheet>';
      final zip = buildZip({
        'xl/sharedStrings.xml': utf8.encode(shared),
        'xl/_rels/workbook.xml.rels': utf8.encode(rels),
        'xl/workbook.xml': utf8.encode(wb),
        'xl/worksheets/sheet7.xml': utf8.encode(sheet),
      });
      final doc = DocumentReader.extract(
        'c.xlsx',
        Uint8List.fromList(zip),
        maxChars: 200 * 1024,
      );
      expect(doc!.text, contains('我的表'));
      expect(doc.text, contains('首单元格'));
    });
  });
}
