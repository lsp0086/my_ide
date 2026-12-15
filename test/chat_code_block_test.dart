import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/chat_code_block.dart';
import 'package:my_ide/workspace/code_language.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Widget host(Widget child, {double width = 360}) => MaterialApp(
    theme: buildIdeTheme(Brightness.dark),
    home: ThemeScope(
      controller: ThemeController(),
      child: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(width: width, child: child),
        ),
      ),
    ),
  );

  group('chatCodeLanguageFromFence', () {
    test('language- 前缀剥离、大小写归一与常见别名', () {
      expect(chatCodeLanguageFromFence('language-dart').id, 'dart');
      expect(chatCodeLanguageFromFence('js').id, 'javascript');
      expect(chatCodeLanguageFromFence(' TS ').id, 'typescript');
      expect(chatCodeLanguageFromFence('golang').id, 'go');
      expect(chatCodeLanguageFromFence('c++').id, 'cpp');
    });

    test('空串/未知语言回落 plaintext（不触发高亮引擎异常）', () {
      expect(chatCodeLanguageFromFence('').id, 'plaintext');
      expect(chatCodeLanguageFromFence('   ').id, 'plaintext');
      expect(chatCodeLanguageFromFence('not-a-language').id, 'plaintext');
    });
  });

  group('ChatCodeBlock', () {
    testWidgets('语言标签与复制入口展示，剪贴板拿到完整代码且反馈回落', (
      tester,
    ) async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      const code = 'void main() {\n  print("hi");\n}';
      await tester.pumpWidget(
        host(
          const ChatCodeBlock(
            code: code,
            language: CodeLanguage(id: 'dart', label: 'Dart'),
          ),
        ),
      );

      expect(find.text('Dart'), findsOneWidget);
      expect(find.byType(SelectableText), findsOneWidget);

      await tester.tap(find.byTooltip('复制代码'));
      await tester.pump();
      expect(copied, code);
      expect(find.byTooltip('已复制'), findsOneWidget);

      await tester.pump(const Duration(milliseconds: 1600));
      expect(find.byTooltip('复制代码'), findsOneWidget);
    });

    testWidgets('围栏代码块被自定义构建器接管：语言标签 + 复制钮', (tester) async {
      await tester.pumpWidget(
        host(
          MarkdownBody(
            data: '```dart\nvoid main() {}\n```\n\n行内 `code` 不受影响',
            builders: chatCodeBlockBuilders(),
          ),
        ),
      );

      expect(find.text('Dart'), findsOneWidget);
      expect(find.byTooltip('复制代码'), findsOneWidget);
    });

    testWidgets('无语言围栏：不出语言标签，但复制入口仍在', (tester) async {
      await tester.pumpWidget(
        host(
          MarkdownBody(
            data: '```\nhello\n```',
            builders: chatCodeBlockBuilders(),
          ),
        ),
      );

      expect(find.text('Plain Text'), findsNothing);
      expect(find.byTooltip('复制代码'), findsOneWidget);
    });

    testWidgets('多代码块语言状态互不串扰', (tester) async {
      await tester.pumpWidget(
        host(
          MarkdownBody(
            data: '```dart\nvar a = 1;\n```\n\n中间文本\n\n```python\nb = 2\n```',
            builders: chatCodeBlockBuilders(),
          ),
        ),
      );

      expect(find.text('Dart'), findsOneWidget);
      expect(find.text('Python'), findsOneWidget);
      expect(find.byTooltip('复制代码'), findsNWidgets(2));
    });
  });
}