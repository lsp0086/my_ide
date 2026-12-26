import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/csv_markdown.dart';
import 'package:my_ide/ai/document_reader.dart';
import 'package:my_ide/ai/document_rtf.dart';
import 'package:my_ide/ai/html_markdown.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/code_editor.dart';
import 'package:my_ide/ui/file_preview.dart';
import 'package:my_ide/workspace/workspace_controller.dart';

import 'support/safe_delete.dart';
import 'support/zip_builder.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Widget host(Widget child) => MaterialApp(
    theme: buildIdeTheme(Brightness.dark),
    home: ThemeScope(
      controller: ThemeController(),
      child: Scaffold(body: child),
    ),
  );

  Future<void> pumpUntil(
    WidgetTester tester,
    bool Function() condition, {
    int maxMs = 10000,
  }) async {
    var waited = 0;
    while (waited < maxMs) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      waited += 20;
      await tester.pump();
      if (condition()) return;
    }
    fail('pumpUntil 条件超时未满足');
  }

  late Directory dir;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('doc_preview_enhanced_');
  });
  tearDown(() => safeDeleteDir(dir));

  group('文件类型检测与外部打开集合', () {
    test('旧 Office/iWork/WPS/ODF/RTF 归文档预览，文本表格网页仍归文本', () {
      for (final name in [
        'a.doc',
        'b.xls',
        'c.ppt',
        'd.pages',
        'e.numbers',
        'f.key',
        'g.wps',
        'h.et',
        'i.dps',
        'j.odt',
        'k.ods',
        'l.odp',
        'm.rtf',
      ]) {
        expect(
          WorkspaceController.detectFileKind(name),
          FileKind.document,
          reason: name,
        );
      }
      for (final name in [
        'a.csv',
        'b.tsv',
        'c.html',
        'd.htm',
        'e.md',
        'f.txt',
      ]) {
        expect(
          WorkspaceController.detectFileKind(name),
          FileKind.text,
          reason: name,
        );
      }
      expect(DocumentReader.isExternalOpenExt('old.DOC'), isTrue);
      expect(DocumentReader.isExternalOpenExt('a.docx'), isFalse);
    });

    test('现代 OOXML 模板/放映格式归内置抽取，旧二进制与扁平 ODF 仍外部打开', () {
      // U3：.dotx/.xltx/.ppsx/.potx 及宏变体是 ZIP+XML OOXML，与 docm/pptm
      // 同部件，应从 external 移入 supported（detectFileKind 仍 document）。
      for (final name in [
        't.dotx', 't.dotm', 't.xltx', 't.xltm',
        's.ppsx', 's.ppsm', 's.potx', 's.potm',
      ]) {
        expect(DocumentReader.isSupported(name), isTrue, reason: name);
        expect(DocumentReader.isExternalOpenExt(name), isFalse, reason: name);
        expect(WorkspaceController.detectFileKind(name), FileKind.document,
            reason: name);
      }
      // 旧二进制模板/放映、扁平单 XML ODF、iWork/WPS 仍走系统应用外部打开。
      for (final name in [
        'legacy.dot', 'legacy.xlt', 'legacy.pps', 'legacy.pot',
        'flat.fodt', 'flat.fods', 'flat.fodp', 'p.pages', 'w.wps',
      ]) {
        expect(DocumentReader.isExternalOpenExt(name), isTrue, reason: name);
        expect(DocumentReader.isSupported(name), isFalse, reason: name);
        expect(WorkspaceController.detectFileKind(name), FileKind.document,
            reason: name);
      }
    });
  });

  group('RTF 抽取', () {
    test('跳过字体表等目标组，\\par 换行，\\uN 吞掉 ANSI 回退', () {
      const rtf = r'{\rtf1 {\fonttbl {\f0 Times;}}Hello\par \u65?}';
      final doc = DocumentReader.extract(
        'a.rtf',
        Uint8List.fromList(latin1.encode(rtf)),
      );
      expect(doc, isNotNull);
      expect(doc!.kind, 'rtf');
      expect(doc.text, contains('Hello'));
      expect(doc.text, isNot(contains('Times')));
      expect(doc.text, contains('A'));
      expect(doc.text, isNot(contains('?')));
    });

    test('纯函数直接处理 Unicode 与控制字', () {
      expect(rtfToPlainText(r'\u65?').trim(), 'A');
      expect(rtfToPlainText(r'Line1\par Line2'), contains('Line1\nLine2'));
    });
  });

  group('HTML / CSV 转换', () {
    test('HTML 常见标签转 Markdown，脚本与样式移除', () {
      const html = '''
<!doctype html><html><head><style>.x{color:red}</style><script>alert(1)</script></head>
<body><h1>Title</h1><p><strong>Bold</strong> <a href="https://example.com">link</a></p>
<ul><li>One</li><li>Two</li></ul><table><tr><th>A</th><th>B</th></tr><tr><td>1</td><td>2</td></tr></table></body></html>''';
      final md = htmlToMarkdown(html);
      expect(md, contains('# Title'));
      expect(md, contains('**Bold**'));
      expect(md, contains('[link](https://example.com)'));
      expect(md, contains('- One'));
      expect(md, contains('| A | B |'));
      expect(md, contains('| 1 | 2 |'));
      expect(md, isNot(contains('alert(1)')));
      expect(md, isNot(contains('color:red')));
    });

    test('CSV/TSV 转 Markdown 表格并转义管道', () {
      final csv = delimitedTextToMarkdown('a,b\n1,x|y\n', delimiter: ',');
      expect(csv, contains('| a | b |'));
      expect(csv, contains('| --- | --- |'));
      expect(csv, contains(r'x\|y'));
      final tsv = delimitedTextToMarkdown('a\tb\n1\t2\n', delimiter: '\t');
      expect(tsv, contains('| a | b |'));
      expect(tsv, contains('| 1 | 2 |'));
    });
  });

  group('ODS 抽取与表格 Markdown', () {
    test('content.xml 单元格按行列抽取并生成表格', () {
      const xml = '''<?xml version="1.0"?>
<office:document-content xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">
<office:body><office:spreadsheet><table:table table:name="People">
<table:table-row><table:table-cell><text:p>Name</text:p></table:table-cell><table:table-cell><text:p>Age</text:p></table:table-cell></table:table-row>
<table:table-row><table:table-cell><text:p>Alice</text:p></table:table-cell><table:table-cell><text:p>30</text:p></table:table-cell></table:table-row>
</table:table></office:spreadsheet></office:body></office:document-content>''';
      final zip = buildZip({'content.xml': utf8.encode(xml)});
      final doc = DocumentReader.extract('people.ods', Uint8List.fromList(zip));
      expect(doc, isNotNull);
      expect(doc!.kind, 'ods');
      expect(doc.text, contains('People'));
      expect(doc.text, contains('Name\tAge'));
      expect(doc.text, contains('Alice\t30'));
      expect(doc.markdown, contains('| Name | Age |'));
      expect(doc.markdown, contains('| --- | --- |'));
      expect(doc.markdown, contains('| Alice | 30 |'));
      expect(doc.note, contains('1 个工作表'));
    });
  });

  group('文档预览外部打开', () {
    testWidgets('旧二进制无法内置抽取时提供系统应用打开按钮', (tester) async {
      final file = File('${dir.path}/old.doc');
      file.writeAsBytesSync([0xD0, 0xCF, 0x11, 0xE0, 0, 0]);
      final opened = <String>[];

      await tester.pumpWidget(
        host(
          FilePreviewPane(
            tab: OpenEditorTab(
              path: file.path,
              name: 'old.doc',
              kind: FileKind.document,
            ),
            externalOpener: (path) async {
              opened.add(path);
              return true;
            },
          ),
        ),
      );
      await pumpUntil(
        tester,
        () => find.byTooltip('在系统应用中打开').evaluate().isNotEmpty,
      );
      expect(find.text('暂不支持内置预览'), findsOneWidget);

      await tester.tap(find.byTooltip('在系统应用中打开'));
      await tester.pump();
      expect(opened, [file.path]);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  });

  group('HTML/CSV 编辑预览保活', () {
    testWidgets('HTML 默认编辑，预览渲染后切回保持同一编辑器 State', (tester) async {
      final file = File('${dir.path}/page.html');
      file.writeAsStringSync(
        '<h1>Title</h1><p><strong>Bold</strong></p><ul><li>One</li></ul>',
      );
      final key = GlobalKey<CodeEditorPaneState>();

      await tester.pumpWidget(
        host(
          FilePreviewPane(
            tab: OpenEditorTab(
              path: file.path,
              name: 'page.html',
              kind: FileKind.text,
            ),
            editorKey: key,
            externalOpener: (_) async => true,
          ),
        ),
      );
      await pumpUntil(
        tester,
        () => key.currentState?.currentText.contains('Title') ?? false,
      );
      final before = key.currentState;

      await tester.tap(find.text('预览'));
      await tester.pump();
      await pumpUntil(
        tester,
        () => find.byType(MarkdownBody).evaluate().isNotEmpty,
      );
      expect(find.byType(MarkdownBody), findsOneWidget);
      expect(find.byTooltip('在系统应用中打开'), findsOneWidget);
      expect(identical(key.currentState, before), isTrue);

      await tester.tap(find.text('Markdown'));
      await tester.pump();
      expect(find.byType(CodeEditorPane), findsOneWidget);
      expect(identical(key.currentState, before), isTrue);
      expect(key.currentState!.currentText, contains('Title'));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('CSV 预览渲染表格，切回编辑不丢内容', (tester) async {
      final file = File('${dir.path}/data.csv');
      file.writeAsStringSync('a,b\n1,2\n');
      final key = GlobalKey<CodeEditorPaneState>();

      await tester.pumpWidget(
        host(
          FilePreviewPane(
            tab: OpenEditorTab(
              path: file.path,
              name: 'data.csv',
              kind: FileKind.text,
            ),
            editorKey: key,
          ),
        ),
      );
      await pumpUntil(
        tester,
        () => key.currentState?.currentText.contains('a,b') ?? false,
      );
      final before = key.currentState;

      await tester.tap(find.text('预览'));
      await tester.pump();
      await pumpUntil(
        tester,
        () => find.byType(MarkdownBody).evaluate().isNotEmpty,
      );
      expect(find.byType(MarkdownBody), findsOneWidget);

      await tester.tap(find.text('Markdown'));
      await tester.pump();
      expect(identical(key.currentState, before), isTrue);
      expect(key.currentState!.currentText, contains('1,2'));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  });
}
