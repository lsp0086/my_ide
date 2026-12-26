// A2（2026-12-23）：提问卡空输入双路径不结算。
// 来源：Cline 4.1.23 "empty answers are rejected"——此前回车空文本原样
// 透传被记为有效答案并进 60s 去重桶；发送键空文本传 null 会把提问结算为
// 取消（resolveQuestion(null)→askUser null→整轮回退占位），误杀在途轮。
// 修复：空/全空白输入回车与发送键一律 no-op（提问保持挂起）。
// _QuestionCard→QuestionCard 改名公开以供 widget 测试直构（ChatBubble 先例）。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/ide_shell.dart';

Widget _host(Widget child) => MaterialApp(
  theme: buildIdeTheme(Brightness.dark),
  home: ThemeScope(
    controller: ThemeController(),
    child: Scaffold(
      body: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(width: 300, child: child),
      ),
    ),
  ),
);

QuestionCard _card(List<String?> answers) => QuestionCard(
  question: AgentQuestion(question: '用哪个端口？', options: ['8080']),
  onAnswer: answers.add,
);

void main() {
  testWidgets('回车空文本不 resolve、提问卡仍在', (tester) async {
    final answers = <String?>[];
    await tester.pumpWidget(_host(_card(answers)));
    await tester.enterText(find.byType(TextField), '   ');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(answers, isEmpty, reason: '空/全空白回车不得结算提问');
    expect(find.byType(QuestionCard), findsOneWidget);
  });

  testWidgets('发送键空文本不 resolve', (tester) async {
    final answers = <String?>[];
    await tester.pumpWidget(_host(_card(answers)));
    await tester.tap(find.text('发送'));
    await tester.pump();
    expect(answers, isEmpty, reason: '空文本发送不得把提问结算为取消');
    expect(find.byType(QuestionCard), findsOneWidget);
  });

  testWidgets('回车非空文本答案送达且去空白', (tester) async {
    final answers = <String?>[];
    await tester.pumpWidget(_host(_card(answers)));
    await tester.enterText(find.byType(TextField), ' 9090 ');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(answers, ['9090']);
  });

  testWidgets('选项 chip 与发送键非空路径行为不变', (tester) async {
    final answers = <String?>[];
    await tester.pumpWidget(_host(_card(answers)));
    await tester.tap(find.text('8080'));
    await tester.pump();
    expect(answers, ['8080']);
    await tester.enterText(find.byType(TextField), '补充说明');
    await tester.tap(find.text('发送'));
    await tester.pump();
    expect(answers, ['8080', '补充说明']);
  });
}
