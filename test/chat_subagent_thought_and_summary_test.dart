import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/ide_shell.dart';

/// 本轮两条口径：
///  1) 子 Agent 的思考与正文也要显示（此前只有「第 N 步调研中」一行）；
///  2) 摘要行展开后要记录读了哪些文件、搜了什么关键词，不只给次数。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Widget host(Widget child, {double width = 320}) => MaterialApp(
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

  testWidgets('子 Agent 卡片展开后分段显示思考与输出', (tester) async {
    await tester.pumpWidget(
      host(
        const ChatBubble(
          isUser: false,
          text: '结论',
          subAgents: [
            (
              task: '调研任务',
              step: '读取 a.dart',
              thought: '先看入口再顺着调用链往下查',
              output: 'a.dart 里 setProgress 是冷却深浅的唯一写点',
              running: false,
              status: 'done',
              steps: [],
              durationMs: null,
            ),
          ],
        ),
      ),
    );

    // 折叠态：单行预览优先取输出首行。
    expect(
      find.textContaining('setProgress 是冷却深浅的唯一写点', findRichText: true),
      findsWidgets,
    );
    expect(find.text('思考'), findsNothing);

    await tester.tap(find.text('调研任务'));
    await tester.pumpAndSettle();

    // 展开态：思考与输出各自带小标题，内容都在。
    expect(find.text('思考'), findsOneWidget);
    expect(find.text('输出'), findsOneWidget);
    expect(
      find.textContaining('先看入口再顺着调用链往下查', findRichText: true),
      findsWidgets,
    );
    expect(
      find.textContaining('setProgress 是冷却深浅的唯一写点', findRichText: true),
      findsWidgets,
    );
  });

  testWidgets('摘要行展开逐行列出读取文件与搜索关键词', (tester) async {
    await tester.pumpWidget(
      host(
        const ToolSummaryRow(
          counts: {'reads': 2, 'searches': 2},
          readFiles: ['lib/ui/ide_shell.dart', 'lib/ai/subagent_runtime.dart'],
          searchQueries: ['setProgress', 'toolActivityCategory'],
        ),
      ),
    );

    expect(find.textContaining('已读取 2 个文件'), findsOneWidget);

    await tester.tap(find.textContaining('已读取 2 个文件'));
    await tester.pumpAndSettle();

    expect(find.text('lib/ui/ide_shell.dart'), findsOneWidget);
    expect(find.text('lib/ai/subagent_runtime.dart'), findsOneWidget);
    expect(find.text('搜索：setProgress'), findsOneWidget);
    expect(find.text('搜索：toolActivityCategory'), findsOneWidget);
  });
}
