import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/ide_shell.dart';

/// 对话流三件事：
///  1) 整条对话流一个 SelectionArea —— 跨消息/跨块拖选，内部文字不再各自
///     嵌 SelectableText（那会把拖选截断）；
///  2) 子 Agent 整块左缩进 + 左竖线，读作挂在主 Agent 之下的子产物；
///  3) 只在 reasoning 上有思考、parts 里没有 thinking 段时也要渲染思考块。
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

  testWidgets('对话流在 SelectionArea 内：正文退化为普通 Text，不再嵌 SelectableText', (
    tester,
  ) async {
    await tester.pumpWidget(
      host(
        SelectionArea(
          child: ChatBubble(isUser: false, text: '**要点**\n\n第一段正文\n\n第二段正文'),
        ),
      ),
    );
    // 有外层选择容器：正文不再自带 SelectableText（否则拖选在此断开）。
    expect(find.byType(SelectableText), findsNothing);
    // 文字本身仍可见（MarkdownBody 正常渲染）。
    expect(find.textContaining('第一段正文', findRichText: true), findsWidgets);
  });

  testWidgets('无外层 SelectionArea 的气泡仍自带可选中文字（弹窗/测试口径不变）', (tester) async {
    await tester.pumpWidget(
      host(const ChatBubble(isUser: false, text: '单独正文')),
    );
    expect(find.byType(SelectableText), findsWidgets);
  });

  testWidgets('子 Agent 整块缩进：标题行与预览都右于气泡左缘，竖线贯穿整块', (tester) async {
    await tester.pumpWidget(
      host(
        const ChatBubble(
          isUser: false,
          text: '答案',
          subAgents: [
            (
              task: '调研任务',
              step: '正在读代码',
              output: '结论',
              running: true,
              status: 'running',
            ),
          ],
        ),
      ),
    );
    final guide = find.byKey(const ValueKey('subAgentIndentGuides'));
    expect(guide, findsOneWidget);
    final guideLeft = tester.getTopLeft(guide).dx;
    final title = tester.getTopLeft(find.text('调研任务'));
    // 整块左缩进：标题明显右于块（竖线）左缘（此前标题与正文平齐，
    // 看不出子 Agent 是主 Agent 之下的一层）。
    expect(title.dx, greaterThanOrEqualTo(guideLeft + 8));
    // 详情预览比标题再缩一层，读作"标题 + 子内容"两层。
    final preview = tester.getTopLeft(find.text('正在读代码'));
    expect(preview.dx, greaterThan(title.dx + 3));
  });

  testWidgets('parts 里没有思考段但 reasoning 有内容时仍渲染思考块', (tester) async {
    await tester.pumpWidget(
      host(
        StreamingBlock(
          reasoning: '思考：先看这段代码',
          content: '',
          tool: null,
          // 工具/正文先到、思考没有被切成 part 的供应商形态。
          parts: [ChatMessagePart.text('正文已经开始')],
        ),
      ),
    );
    // 思考块存在（此前只渲染 parts，整段思考被丢掉，只剩底部「模型思考中」）。
    expect(
      find.byKey(const ValueKey('streamingThinkingBlock')),
      findsOneWidget,
    );
    // 正文已开始 → 思考收成摘要行，点开能看到思考全文。
    await tester.tap(find.byKey(const ValueKey('streamingThinkingBlock')));
    await tester.pump();
    expect(find.text('思考：先看这段代码'), findsOneWidget);
    expect(find.text('正文已经开始'), findsOneWidget);
  });
}
