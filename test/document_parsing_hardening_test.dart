// 文档解析健壮性回归：RTF 畸形 Unicode 码点不击穿整篇抽取、多 FlateDecode
// 内容流 PDF 的 endstream 幻影匹配不吃解压预算/不错位。行为可测项走真实断言。
// 按功能域从自检回归集归位；RTF 标准 Unicode 问号回退基础用例已在
// document_preview_enhancements_test.dart 覆盖，本文件保留超界/负数/全链路独有项。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/document_reader.dart';
import 'package:my_ide/ai/document_rtf.dart';

void main() {
  group('RTF 畸形 Unicode 码点转义', () {
    test('超界码点跳过不抛，合法码点与正文照常', () {
      // 修复前：writeCharCode(99999999) 抛 RangeError，穿透整篇抽取被
      // extract 的 catch-all 吞掉 → 全量静默丢失。raw 串内反斜杠按字面处理。
      final text = rtfToPlainText(r'{\rtf1 bad \u99999999 x \u20013? ok}');
      expect(text.contains('bad'), isTrue, reason: '畸形码点前后正文保留');
      expect(text.contains('ok'), isTrue);
      // 20013（0x4E2D，CJK 扩展 A）为 BMP 内单码元，fromCharCode 直接比对。
      expect(
        text.contains(String.fromCharCode(20013)),
        isTrue,
        reason: '合法码点正常输出',
      );
      expect(text.contains('99999999'), isFalse,
          reason: '畸形码点不写入数字文本');
    });

    test('负数码点归一后超界同样跳过不抛', () {
      // 超界码点跳过后，其后 ucN(=1) 个字符按规范作 ANSI 回退吞掉（y），
      // 关键点是不抛 RangeError、不击穿整篇抽取。
      expect(() => rtfToPlainText(r'{\rtf1 \u-99999 y}'), returnsNormally);
    });

    test('标准 Unicode 转义加问号回退：合法码点输出且回退符被吞', () {
      // Word 中文常写“码点+问号”形态：码点输出、问号回退符吞掉、正文保留。
      final text = rtfToPlainText(r'{\rtf1 中\u20013?文}');
      expect(text.contains('文'), isTrue);
      expect(text.contains('?'), isFalse, reason: '回退符问号应被吞掉');
    });

    test('经 DocumentReader.extract 全链路不再整体返回 null', () {
      final bytes = Uint8List.fromList(
        utf8.encode(r'{\rtf1 \u99999999 \u20013? keep-me}'),
      );
      final doc = DocumentReader.extract('a.rtf', bytes);
      expect(doc, isNotNull, reason: '畸形码点不再击穿整篇抽取');
      expect(doc!.hasText, isTrue);
      expect(doc.text.contains('keep-me'), isTrue);
    });
  });

  group('PDF stream 幻影匹配', () {
    // 构造含多个 FlateDecode 内容流的极简 PDF：每个流后紧跟 endstream，
    // 其内部子串“stream+换行”会命中流头正则产生幻影匹配。
    Uint8List buildPdf(int streamCount) {
      final buf = BytesBuilder();
      buf.add(utf8.encode('%PDF-1.4\n'));
      for (var i = 0; i < streamCount; i++) {
        final content = utf8.encode('BT /F1 12 Tf (page$i) Tj ET');
        final compressed = zlib.encode(content);
        buf.add(utf8.encode(
            '1 0 obj\n<< /Filter /FlateDecode /Length ${compressed.length} >>\nstream\n'));
        buf.add(compressed);
        buf.add(utf8.encode('\nendstream\nendobj\n'));
      }
      buf.add(utf8.encode('trailer\n<< /Size 2 >>\n%%EOF\n'));
      return buf.takeBytes();
    }

    test('多流 PDF 全部提取：endstream 幻影不吃预算不错位', () {
      final doc = DocumentReader.extract('multi.pdf', buildPdf(30));
      expect(doc, isNotNull);
      final text = doc!.text;
      for (var i = 0; i < 30; i++) {
        expect(text.contains('page$i'), isTrue, reason: '流 $i 内容缺失');
      }
    });

    test('单流样本 endstream 不产生二次解压污染', () {
      final doc = DocumentReader.extract('one.pdf', buildPdf(1));
      expect(doc, isNotNull);
      expect(doc!.text.contains('page0'), isTrue);
    });
  });
}
