import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ui/chat_file_links.dart';
import 'package:my_ide/workspace/workspace_controller.dart';
import 'support/safe_delete.dart';

/// 聊天内容文件引用高亮+点击跳转（参考 Trae/Cursor）：
/// 链接化纯函数 + href 编解码往返。存在判定用 [fileExists] 注入，避免测试
/// 依赖真实磁盘；另用临时目录验一条 rootPath 默认判定路径。
void main() {
  Set<String> existing() => {
    'lib/ui/a.dart',
    'lib/main.dart',
    'lib/notes.md',
    'my file.dart',
    '/tmp/abs/a.dart',
  };

  group('链接化：命中形状', () {
    test('反引号路径链接且保留反引号展示', () {
      final out = linkifyChatFileRefs(
        '改了 `lib/ui/a.dart` 文件',
        fileExists: (t) => existing().contains(t),
      );
      expect(out, '改了 [`lib/ui/a.dart`](myide-open:lib%2Fui%2Fa.dart) 文件');
    });

    test('裸路径 + :行:列 带 query', () {
      final out = linkifyChatFileRefs(
        '已修改 lib/main.dart:42:7 收尾',
        fileExists: (t) => existing().contains(t),
      );
      expect(
        out,
        '已修改 [lib/main.dart:42:7](myide-open:lib%2Fmain.dart?line=42&column=7) 收尾',
      );
    });

    test('@file 与 @ 前缀都链接', () {
      bool exists(String t) => existing().contains(t);
      expect(
        linkifyChatFileRefs('见 @file lib/notes.md 说明', fileExists: exists),
        '见 [@file lib/notes.md](myide-open:lib%2Fnotes.md) 说明',
      );
      expect(
        linkifyChatFileRefs('见 @lib/notes.md 说明', fileExists: exists),
        '见 [@lib/notes.md](myide-open:lib%2Fnotes.md) 说明',
      );
    });

    test('绝对路径可直接链接（无 rootPath 时）', () {
      final out = linkifyChatFileRefs(
        '改了 /tmp/abs/a.dart',
        fileExists: (t) => existing().contains(t),
      );
      expect(out, '改了 [/tmp/abs/a.dart](myide-open:%2Ftmp%2Fabs%2Fa.dart)');
    });

    test('同一行多个引用全部链接', () {
      final out = linkifyChatFileRefs(
        '改了 lib/ui/a.dart 与 lib/main.dart',
        fileExists: (t) => existing().contains(t),
      );
      expect(
        out,
        '改了 [lib/ui/a.dart](myide-open:lib%2Fui%2Fa.dart) '
        '与 [lib/main.dart](myide-open:lib%2Fmain.dart)',
      );
    });
  });

  group('链接化：不误链', () {
    test('URL / 邮箱 / 版本号保持纯文本', () {
      bool exists(String t) => existing().contains(t);
      // URL 里的 a.js 不在 existing 集合，重点在形状上本来就不该匹配；
      // 即便 extension 命中，lookbehind 挡 // 后的路径。
      expect(
        linkifyChatFileRefs(
          '参考 https://example.com/a.js 文档',
          fileExists: (t) => t == 'a.js' || existing().contains(t),
        ),
        '参考 https://example.com/a.js 文档',
      );
      expect(
        linkifyChatFileRefs('联系 me@a.dart 或读 e.g. 用法', fileExists: exists),
        '联系 me@a.dart 或读 e.g. 用法',
      );
      expect(
        linkifyChatFileRefs('版本 1.2.3 发布', fileExists: exists),
        '版本 1.2.3 发布',
      );
    });

    test('Markdown 链接的文本与目标不被二次破坏', () {
      bool exists(String t) => existing().contains(t);
      expect(
        linkifyChatFileRefs('[文档](https://x.com/a.dart)', fileExists: exists),
        '[文档](https://x.com/a.dart)',
      );
      expect(
        linkifyChatFileRefs('[lib/main.dart](x.dart)', fileExists: exists),
        '[lib/main.dart](x.dart)',
      );
    });

    test('多词命令代码 span 内的已存在文件不注入嵌套链接', () {
      // 回归：`python3 hello.py` 是多词反引号命令 span，内部 hello.py 前是
      // 空格，单字符 lookbehind 挡不住；旧逻辑注入 [hello.py](myide-open:..)
      // 落在代码 span 内，Markdown 把整段当字面文本，括号/URL 泄漏上屏。
      bool exists(String t) => t == 'hello.py' || existing().contains(t);
      final out = linkifyChatFileRefs(
        '执行 `python3 hello.py`，输出 `Hello, World!`',
        fileExists: exists,
      );
      expect(out, '执行 `python3 hello.py`，输出 `Hello, World!`');
      expect(out.contains('](myide-open:'), isFalse);
    });

    test('围栏代码块内不链接', () {
      bool exists(String t) => existing().contains(t);
      final out = linkifyChatFileRefs(
        '```dart\nlib/main.dart\n```\n后文 lib/main.dart',
        fileExists: exists,
      );
      expect(
        out,
        '```dart\nlib/main.dart\n```\n后文 [lib/main.dart](myide-open:lib%2Fmain.dart)',
      );
    });

    test('文件不存在保持纯文本（能找到才可点）', () {
      bool exists(String t) => existing().contains(t);
      expect(
        linkifyChatFileRefs(
          '将创建 lib/new.dart 与 `lib/ghost.dart`',
          fileExists: exists,
        ),
        '将创建 lib/new.dart 与 `lib/ghost.dart`',
      );
    });

    test('行号后紧跟字母不吞行号', () {
      bool exists(String t) => existing().contains(t);
      expect(
        linkifyChatFileRefs('lib/main.dart:42abc 结尾', fileExists: exists),
        '[lib/main.dart](myide-open:lib%2Fmain.dart):42abc 结尾',
      );
    });

    test('无点无反引号的文本零成本原样返回', () {
      expect(linkifyChatFileRefs('普通一句话'), '普通一句话');
      expect(linkifyChatFileRefs(''), '');
    });

    test('含空格路径按 %20 编入 href，展示不变（反引号候选）', () {
      final out = linkifyChatFileRefs(
        '改了 `my file.dart`',
        fileExists: (t) => existing().contains(t),
      );
      expect(out, '改了 [`my file.dart`](myide-open:my%20file.dart)');
    });

    test('链接文本中的方括号/反斜杠被转义', () {
      final out = linkifyChatFileRefs(
        '改了 `[x]/a.dart`',
        fileExists: (t) => t == '[x]/a.dart' || existing().contains(t),
      );
      expect(out, '改了 [`\\[x\\]/a.dart`](myide-open:%5Bx%5D%2Fa.dart)');
    });
  });

  group('href 解析往返', () {
    test('路径+行列解码', () {
      final link = parseChatFileLink(
        'myide-open:lib%2Fmain.dart?line=42&column=7',
      );
      expect(link!.path, 'lib/main.dart');
      expect(link.line, 42);
      expect(link.column, 7);
    });

    test('中文与空格路径往返', () {
      final link = parseChatFileLink(
        '$chatFileLinkScheme:${Uri.encodeComponent('文档 目录/a.dart')}?line=3',
      );
      expect(link!.path, '文档 目录/a.dart');
      expect(link.line, 3);
      expect(link.column, 0);
    });

    test('非本 scheme / 空路径返回 null', () {
      expect(parseChatFileLink(null), isNull);
      expect(parseChatFileLink('https://x.com/a.dart'), isNull);
      expect(parseChatFileLink('myide-openfoo'), isNull);
      expect(parseChatFileLink('$chatFileLinkScheme:'), isNull);
      expect(
        parseChatFileLink('$chatFileLinkScheme:lib%2Fa.dart?line=0'),
        isNotNull,
      );
    });

    test('链接化产出可被 parse 还原（往返闭环）', () {
      bool exists(String t) => existing().contains(t);
      final out = linkifyChatFileRefs(
        '改了 `lib/ui/a.dart:12:3`',
        fileExists: exists,
      );
      final href = RegExp(r'\((myide-open:[^)]+)\)').firstMatch(out)!.group(1)!;
      final link = parseChatFileLink(href)!;
      expect(link.path, 'lib/ui/a.dart');
      expect(link.line, 12);
      expect(link.column, 3);
    });
  });

  group('MarkdownBody 接线（参考 Trae 的可点链接）', () {
    // 显式 sheet：只取 p/code 两项语义，免 fromTheme 对主题字体表的断言。
    final sheet = MarkdownStyleSheet(
      p: const TextStyle(fontSize: 13),
      code: const TextStyle(
        backgroundColor: Color(0xFF222222),
        fontFamily: 'monospace',
        fontSize: 12,
      ),
    );

    List<TextSpan> collectSpans(InlineSpan? span) => span is TextSpan
        ? <TextSpan>[
            span,
            ...(span.children ?? const <InlineSpan>[]).expand(collectSpans),
          ]
        : const <TextSpan>[];

    Future<void> pumpBody(
      WidgetTester tester,
      String data, {
      required void Function(String? href) onTap,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MarkdownBody(
              data: data,
              selectable: true,
              softLineBreak: true,
              styleSheet: sheet,
              onTapLink: (_, href, _) => onTap(href),
            ),
          ),
        ),
      );
    }

    testWidgets('裸路径链接可点，点击带回 href', (tester) async {
      final hrefs = <String?>[];
      await pumpBody(
        tester,
        linkifyChatFileRefs('lib/main.dart', fileExists: (t) => true),
        onTap: hrefs.add,
      );
      // selectable: true 渲染为 SelectableText，span 树从 textSpan 取。
      final spans = collectSpans(
        tester
            .widget<SelectableText>(find.byType(SelectableText).first)
            .textSpan,
      );
      final linkSpan = spans.firstWhere((s) => s.text == 'lib/main.dart');
      expect(linkSpan.recognizer, isA<TapGestureRecognizer>());
      await tester.tap(find.byType(SelectableText).first);
      expect(hrefs, <String?>['myide-open:lib%2Fmain.dart']);
    });

    testWidgets('反引号路径：code 底色高亮保留且可点', (tester) async {
      final hrefs = <String?>[];
      await pumpBody(
        tester,
        linkifyChatFileRefs('`lib/main.dart`', fileExists: (t) => true),
        onTap: hrefs.add,
      );
      final spans = collectSpans(
        tester
            .widget<SelectableText>(find.byType(SelectableText).first)
            .textSpan,
      );
      final codeSpan = spans.firstWhere((s) => s.text == 'lib/main.dart');
      // code 元素样式（底色高亮）穿过链接保留，recognizer 仍在。
      expect(codeSpan.style?.backgroundColor, isNotNull);
      expect(codeSpan.recognizer, isA<TapGestureRecognizer>());
      await tester.tap(find.byType(SelectableText).first);
      expect(hrefs, <String?>['myide-open:lib%2Fmain.dart']);
    });

    testWidgets('普通 https 链接点击无副作用（parse 不命中）', (tester) async {
      final handled = <String>[];
      await pumpBody(
        tester,
        '[文档](https://example.com/x)',
        onTap: (href) {
          // 与生产回调同口径：非本 scheme 直接忽略。
          if (parseChatFileLink(href) != null) handled.add(href!);
        },
      );
      await tester.tap(find.byType(SelectableText).first);
      await tester.pump();
      expect(handled, isEmpty);
    });

    testWidgets('生产回调：链接命中但文件找不到时给 SnackBar 提示', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: WorkspaceScope(
            controller: WorkspaceController(),
            child: Scaffold(
              body: MarkdownBody(
                data: linkifyChatFileRefs(
                  'lib/ghost.dart',
                  fileExists: (t) => true, // 渲染期判定在（真实场景系竞态）
                ),
                selectable: true,
                softLineBreak: true,
                styleSheet: sheet,
                onTapLink: (_, href, _) => openChatFileLink(
                  // ignore: use_build_context_synchronously
                  tester.element(find.byType(MarkdownBody)),
                  href,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byType(SelectableText).first);
      await tester.pump();
      expect(find.text('找不到文件：lib/ghost.dart'), findsOneWidget);
    });
  });

  group('rootPath 默认磁盘判定', () {
    late Directory dir;
    late File real;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('chat_file_links');
      real = File('${dir.path}/a.dart')..writeAsStringSync('void main() {}');
      Directory('${dir.path}/sub.dart').createSync();
    });

    tearDown(() {
      safeDeleteDirSync(dir);
    });

    test('相对路径按根拼到磁盘：存在链接、目录不链', () {
      final out = linkifyChatFileRefs(
        '改了 a.dart 与 sub.dart',
        rootPath: dir.path,
      );
      expect(out, '改了 [a.dart](myide-open:a.dart) 与 sub.dart');
    });

    test('无 rootPath 时相对路径一律不链', () {
      expect(linkifyChatFileRefs('改了 a.dart'), '改了 a.dart');
      expect(real.existsSync(), isTrue);
    });
  });
}
