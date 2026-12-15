import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/ide_shell.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Widget host(Widget child, {double height = 400}) => MaterialApp(
    theme: buildIdeTheme(Brightness.dark),
    home: ThemeScope(
      controller: ThemeController(),
      child: Scaffold(
        body: SizedBox(height: height, child: Center(child: child)),
      ),
    ),
  );

  group('sampleEvenlyForTest', () {
    test('不超 cap 原样返回', () {
      expect(sampleEvenlyForTest([1, 2, 3], 5), [1, 2, 3]);
    });

    test('超 cap 均匀抽样且首尾必留', () {
      final out = sampleEvenlyForTest(List.generate(100, (i) => i), 10);
      expect(out.length, 10);
      expect(out.first, 0);
      expect(out.last, 99);
      // 抽样单调递增（不打乱顺序）。
      for (var i = 1; i < out.length; i++) {
        expect(out[i], greaterThan(out[i - 1]));
      }
    });

    test('cap <= 0 返回空', () {
      expect(sampleEvenlyForTest([1, 2], 0), isEmpty);
    });
  });

  group('userMessageDotsForTest / navigatorDotPreviewForTest', () {
    test('只取用户消息；cap 封顶', () {
      final messages = <ChatMessage>[
        ChatMessage(role: 'user', text: '问1'),
        ChatMessage(role: 'assistant', text: '答1'),
        ChatMessage(role: 'user', text: '问2'),
        ChatMessage(role: 'user', text: '问3'),
      ];
      final dots = userMessageDotsForTest(messages);
      expect(dots.map((d) => d.text), ['问1', '问2', '问3']);

      final many = <ChatMessage>[
        for (var i = 0; i < 60; i++) ChatMessage(role: 'user', text: 'q$i'),
      ];
      final capped = userMessageDotsForTest(many);
      expect(capped.length, 40);
      expect(capped.first.text, 'q0');
      expect(capped.last.text, 'q59');
    });

    test('预览单行化与 60 rune 截断', () {
      expect(navigatorDotPreviewForTest('  第一行\n第二行  '), '第一行 第二行');
      expect(navigatorDotPreviewForTest('   '), '（空消息）');
      final long = navigatorDotPreviewForTest('字' * 80);
      expect(long.runes.length, 61); // 60 rune + 省略号
      expect(long.endsWith('…'), isTrue);
    });
  });

  group('ChatMessageNavigator', () {
    testWidgets('渲染圆点轨道，点击回调带消息 id', (tester) async {
      final jumped = <String>[];
      await tester.pumpWidget(
        host(
          ChatMessageNavigator(
            dots: const [
              (id: 'a', text: '第一个问题'),
              (id: 'b', text: '第二个问题'),
              (id: 'c', text: '第三个问题'),
            ],
            onJump: jumped.add,
          ),
        ),
      );

      expect(find.byKey(const ValueKey('navDot-a')), findsOneWidget);
      expect(find.byKey(const ValueKey('navDot-c')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('navDot-b')));
      await tester.pump();
      expect(jumped, ['b']);
    });

    testWidgets('少于 3 点不渲染（无导航价值）', (tester) async {
      await tester.pumpWidget(
        host(
          ChatMessageNavigator(
            dots: const [
              (id: 'a', text: '问题1'),
              (id: 'b', text: '问题2'),
            ],
            onJump: (_) {},
          ),
        ),
      );

      expect(find.byKey(const ValueKey('navDot-a')), findsNothing);
      expect(find.byType(Tooltip), findsNothing);
    });

    testWidgets('高不够时按高度封顶抽样', (tester) async {
      final dots = <({String id, String text})>[
        for (var i = 0; i < 50; i++) (id: 'id$i', text: 'q$i'),
      ];
      // 120px 高 / 12px 单点占位 = 10 点封顶。
      await tester.pumpWidget(
        host(
          ChatMessageNavigator(dots: dots, onJump: (_) {}),
          height: 120,
        ),
      );

      expect(find.byType(Tooltip), findsNWidgets(10));
    });
  });
}