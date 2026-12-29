import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/ide_shell.dart';

/// 对话流三件事：
///  1) 复制能力下沉到文字控件（[chatCopyableText]）——各自可选可复制，
///     自带「复制/全选/复制全部」右键菜单，不靠外层 SelectionArea；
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

  testWidgets('正文与自绘文字都是可选可复制的文字控件（自带右键菜单）', (tester) async {
    await tester.pumpWidget(
      host(const ChatBubble(isUser: false, text: '**要点**\n\n第一段正文\n\n第二段正文')),
    );
    // 正文（MarkdownBody selectable）与统一文字控件都是 SelectableText。
    expect(find.byType(SelectableText), findsWidgets);
    // 统一控件自带右键菜单（复制/全选/复制全部）：能力在控件上，不在外层。
    final withMenu = tester
        .widgetList<SelectableText>(find.byType(SelectableText))
        .where((w) => w.contextMenuBuilder != null);
    expect(withMenu, isNotEmpty);
    expect(find.textContaining('第一段正文', findRichText: true), findsWidgets);
  });

  testWidgets('思考正文、子 Agent 输出、命令行同样都走可选可复制控件', (tester) async {
    await tester.pumpWidget(
      host(
        const ChatBubble(
          isUser: false,
          text: '正文',
          thinking: '思考原文',
          thinkingCollapsed: false,
          subAgents: [
            (
              task: '调研任务',
              step: '正在读代码',
              thought: '',
              output: '结论正文',
              running: false,
              status: 'done',
            ),
          ],
        ),
      ),
    );
    expect(find.byType(SelectableText), findsWidgets);
    // 思考正文与子 Agent 正文都渲染成可选控件（不是裸 Text）。
    expect(find.textContaining('思考原文', findRichText: true), findsWidgets);
    expect(find.textContaining('结论正文', findRichText: true), findsWidgets);
  });

  testWidgets('子 Agent 整块缩进：标题行与预览都右于块左缘，竖线贯穿整块', (tester) async {
    await tester.pumpWidget(
      host(
        const ChatBubble(
          isUser: false,
          text: '答案',
          subAgents: [
            (
              task: '调研任务',
              step: '正在读代码',
              thought: '',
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

  testWidgets('思考进行中可以点标题收起、再点展开（不再只能一直占版面）', (tester) async {
    Future<void> pump({required bool collapsed}) async {
      await tester.pumpWidget(
        host(
          StreamingBlock(
            reasoning: '推理第一行\n推理第二行',
            content: collapsed ? '正文已开始' : '',
            tool: null,
            parts: const [],
          ),
        ),
      );
    }

    await pump(collapsed: false);
    // 思考中默认展开原文，点标题可收起。
    expect(find.text('思考中'), findsOneWidget);
    expect(find.textContaining('推理第一行', findRichText: true), findsWidgets);
    await tester.tap(find.text('思考中'));
    await tester.pump();
    expect(find.textContaining('推理第一行', findRichText: true), findsNothing);
    expect(find.text('思考中 · 2 行'), findsOneWidget);
    // 再点一下恢复原文。
    await tester.tap(find.text('思考中 · 2 行'));
    await tester.pump();
    expect(find.textContaining('推理第一行', findRichText: true), findsWidgets);
    expect(find.text('思考中'), findsOneWidget);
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
