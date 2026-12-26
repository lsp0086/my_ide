import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/ide_shell.dart';

/// R-RETRY-HEAD：失败重试的接续产出不新增「Agent」归属头、与上一条
/// 紧贴（4px），正文直接接在原本对话后面。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Widget host(Widget child, {double width = 420}) => MaterialApp(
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

  group('ChatMessage.retryContinuation 持久化', () {
    test('默认 false 且不写键', () {
      final m = ChatMessage(role: 'assistant', text: 'hi');
      expect(m.retryContinuation, isFalse);
      expect(m.toJson().containsKey('retryContinuation'), isFalse);
    });

    test('true 往返保留（重启后仍是接续）', () {
      final m = ChatMessage(
        role: 'assistant',
        text: '接续内容',
        retryContinuation: true,
      );
      final j = m.toJson();
      expect(j['retryContinuation'], isTrue);
      expect(ChatMessage.fromJson(j).retryContinuation, isTrue);
    });

    test('copyWith 透传', () {
      final m = ChatMessage(
        role: 'assistant',
        text: 'a',
        retryContinuation: true,
      );
      expect(m.copyWith(text: 'b').retryContinuation, isTrue);
    });
  });

  group('历史气泡', () {
    testWidgets('接续消息不画 Agent 归属头', (tester) async {
      await tester.pumpWidget(
        host(
          ChatBubble(
            isUser: false,
            text: '重试后的回答',
            showAssistantHeader: false,
          ),
        ),
      );
      expect(find.text('Agent'), findsNothing);
      expect(find.text('重试后的回答'), findsOneWidget);
    });

    testWidgets('普通消息照常画归属头', (tester) async {
      await tester.pumpWidget(
        host(ChatBubble(isUser: false, text: '普通回答')),
      );
      expect(find.text('Agent'), findsOneWidget);
    });
  });

  group('运行中流式块', () {
    testWidgets('接续轮不画 Agent 头，请求层重发（retrying）仍画', (tester) async {
      await tester.pumpWidget(
        host(
          const StreamingBlock(
            reasoning: '',
            content: '正在重试',
            tool: null,
            continuesPrevious: true,
          ),
        ),
      );
      expect(find.text('Agent'), findsNothing);

      await tester.pumpWidget(
        host(
          const StreamingBlock(
            reasoning: '',
            content: '正在重试',
            tool: null,
            retrying: true,
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Agent'), findsOneWidget);
    });
  });

  group('列表间距', () {
    Widget list({bool Function(int)? isContinuation}) => MaterialApp(
      theme: buildIdeTheme(Brightness.dark),
      home: ThemeScope(
        controller: ThemeController(),
        child: Scaffold(
          body: ChatHistoryShardList(
            messageCount: 2,
            resetKey: 's1',
            continuationAt: isContinuation,
            itemBuilder: (context, index) => SizedBox(
              height: 40,
              child: Text('m$index'),
            ),
          ),
        ),
      ),
    );

    double separatorHeight(WidgetTester tester) {
      final boxes = tester
          .widgetList<SizedBox>(find.byType(SizedBox))
          .where((b) => b.height == 12 || b.height == 4)
          .toList();
      return boxes.isEmpty ? -1 : (boxes.first.height ?? -1);
    }

    testWidgets('接续条目上方间距收紧为 4', (tester) async {
      await tester.pumpWidget(list(isContinuation: (i) => i == 1));
      expect(separatorHeight(tester), 4);
    });

    testWidgets('普通条目维持 12', (tester) async {
      await tester.pumpWidget(list());
      expect(separatorHeight(tester), 12);
    });
  });
}
