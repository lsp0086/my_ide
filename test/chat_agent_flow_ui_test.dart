import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/diff_view.dart';
import 'package:my_ide/ui/ide_shell.dart';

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

  Future<ConversationTasksModel> loadedModel(List<TodoEntry> entries) async {
    final model = ConversationTasksModel(loader: (_, _) async => entries);
    await model.sync(sessionId: 'session', rootPath: '/workspace');
    return model;
  }

  testWidgets('思考过程默认折叠，展开后限高且可滚动、可选择', (tester) async {
    final text = List.generate(
      40,
      (i) => '第${i + 1}行思考：检查状态、布局与边界条件。',
    ).join('\n');
    await tester.pumpWidget(host(ThinkingBlock(text: text), width: 280));

    expect(find.text('思考过程'), findsOneWidget);
    expect(find.byKey(const ValueKey('thinkingExpandedBox')), findsNothing);
    // T3：折叠态=单行轻行（Trae 口径），不露尾部预览，首尾行都不可见。
    expect(find.textContaining('第40行思考'), findsNothing);
    expect(find.textContaining('第1行思考'), findsNothing);

    await tester.tap(find.text('思考过程'));
    await tester.pump();
    final expanded = find.byKey(const ValueKey('thinkingExpandedBox'));
    expect(expanded, findsOneWidget);
    expect(tester.getSize(expanded).height, lessThanOrEqualTo(220));
    expect(find.byType(SelectableText), findsOneWidget);

    final scrollable = find.descendant(
      of: find.byKey(const ValueKey('thinkingExpandedScroll')),
      matching: find.byType(Scrollable),
    );
    final position = tester.state<ScrollableState>(scrollable.first).position;
    expect(position.maxScrollExtent, greaterThan(0));
    await tester.drag(
      find.byKey(const ValueKey('thinkingExpandedScroll')),
      const Offset(0, -140),
    );
    await tester.pump();
    expect(position.pixels, greaterThan(0));

    await tester.tap(find.text('思考过程'));
    await tester.pump();
    expect(expanded, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('思考块展开即接续尾部，外部折叠态变化同步', (tester) async {
    final text = List.generate(
      40,
      (i) => '第${i + 1}行思考：检查状态、布局与边界条件。',
    ).join('\n');
    await tester.pumpWidget(host(ThinkingBlock(text: text), width: 280));

    await tester.tap(find.text('思考过程'));
    await tester.pump();
    final scrollable = find.descendant(
      of: find.byKey(const ValueKey('thinkingExpandedScroll')),
      matching: find.byType(Scrollable),
    );
    final position = tester.state<ScrollableState>(scrollable.first).position;
    // 折叠预览看的是末尾：展开后滚动位置应贴底，而不是跳回开头。
    expect(position.maxScrollExtent, greaterThan(0));
    expect(position.pixels, closeTo(position.maxScrollExtent, 1));

    // 外部 collapsed 由 false 变 true：同一子树应重新收起（didUpdateWidget）。
    await tester.pumpWidget(
      host(
        ThinkingBlock(key: const ValueKey('tb'), text: text, collapsed: false),
        width: 280,
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('thinkingExpandedBox')), findsOneWidget);
    await tester.pumpWidget(
      host(
        ThinkingBlock(key: const ValueKey('tb'), text: text, collapsed: true),
        width: 280,
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('thinkingExpandedBox')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('外部折叠态展开同样接续尾部（didUpdateWidget 路径）', (tester) async {
    final text = List.generate(
      40,
      (i) => '第${i + 1}行思考：检查状态、布局与边界条件。',
    ).join('\n');
    const key = ValueKey('tb-ext');
    await tester.pumpWidget(
      host(ThinkingBlock(key: key, text: text, collapsed: true), width: 280),
    );
    // 折叠 → 外部展开（同一 key，走 didUpdateWidget 复用 State）。
    await tester.pumpWidget(
      host(ThinkingBlock(key: key, text: text, collapsed: false), width: 280),
    );
    await tester.pump();
    final position = tester
        .state<ScrollableState>(
          find
              .descendant(
                of: find.byKey(const ValueKey('thinkingExpandedScroll')),
                matching: find.byType(Scrollable),
              )
              .first,
        )
        .position;
    expect(position.maxScrollExtent, greaterThan(0));
    expect(position.pixels, closeTo(position.maxScrollExtent, 1));
  });

  testWidgets('思考块头部提供复制整段思考入口，反馈后回落', (tester) async {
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

    await tester.pumpWidget(
      host(const ThinkingBlock(text: '第一段思考\n第二段思考'), width: 280),
    );
    // T3：复制入口仅在展开态显示（折叠单行无操作钮）。
    expect(find.byTooltip('复制思考'), findsNothing);
    await tester.tap(find.text('思考过程'));
    await tester.pump();
    await tester.tap(find.byTooltip('复制思考'));
    await tester.pump();
    expect(copied, '第一段思考\n第二段思考');
    expect(find.byTooltip('已复制'), findsOneWidget);
    // 反馈 1.5s 后回落。
    await tester.pump(const Duration(milliseconds: 1600));
    expect(find.byTooltip('复制思考'), findsOneWidget);
  });

  testWidgets('思考块折叠切换回调回写（宿主持久化入口）', (tester) async {
    final writes = <bool>[];
    await tester.pumpWidget(
      host(
        ThinkingBlock(text: '长推理', onCollapsedChanged: writes.add),
        width: 280,
      ),
    );

    // 默认折叠 → 点开：回调收到 collapsed=false。
    await tester.tap(find.text('思考过程'));
    await tester.pump();
    expect(writes, [false]);
    // 再点收起：回调收到 collapsed=true。
    await tester.tap(find.text('思考过程'));
    await tester.pump();
    expect(writes, [false, true]);
    expect(tester.takeException(), isNull);
  });

  test('连续空行折叠纯函数（流式尾块与完成后 Markdown 口径一致）', () {
    // 多步思考/工具轮之间累积的空行：折叠成一个段落间隔，不再渲染大段空白。
    final text = '第一步结论\n\n\n\n\n\n\n\n第二步结论\n\n\n\n\n\n\n\n最终结论';
    final compact = AgentRunner.compactBlankLines(text);
    expect(compact, isNot(contains('\n\n\n')));
    expect(compact, contains('第一步结论'));
    expect(compact, contains('最终结论'));
  });

  testWidgets('子 Agent 进行中耗时随定时器自刷新，不依赖父级重建', (tester) async {
    final started = DateTime(2026, 1, 1, 12);
    var now = started;
    debugSubAgentClockForTest = () => now;
    addTearDown(() => debugSubAgentClockForTest = DateTime.now);

    Widget stream() => host(
      StreamingBlock(
        reasoning: '',
        content: '',
        tool: null,
        subAgents: [
          (
            task: '长任务',
            step: '读取文件',
            thought: '',
            output: '',
            startedAt: started,
            running: true,
            steps: [],
          ),
        ],
      ),
      width: 280,
    );

    await tester.pumpWidget(stream());
    expect(find.text('进行中 0s'), findsOneWidget);

    // 时钟前进后只推进定时器：没有任何父级重建，数字也要自己长。
    now = started.add(const Duration(seconds: 3));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('进行中 3s'), findsOneWidget);

    // 完成后定时器停掉：不再有待触发的周期定时器。
    await tester.pumpWidget(
      host(
        const StreamingBlock(reasoning: '', content: '答完', tool: null),
        width: 280,
      ),
    );
    await tester.pump(const Duration(seconds: 3));
    expect(tester.takeException(), isNull);
  });

  testWidgets('流式思考：正文开始后收成一行摘要，不再与正文争版面', (tester) async {
    await tester.pumpWidget(
      host(
        const StreamingBlock(reasoning: '推理内容第一行', content: '', tool: null),
        width: 280,
      ),
    );
    // 正文未开始：进度行报「模型思考中」，同时思考原文要直接可见
    // （限高滚动，用户能读懂模型在推什么；此前只露一行「思考中」）。
    expect(find.text('模型思考中'), findsOneWidget);
    expect(find.textContaining('推理内容第一行'), findsOneWidget);

    await tester.pumpWidget(
      host(
        const StreamingBlock(reasoning: '推理内容第一行', content: '开始作答', tool: null),
        width: 280,
      ),
    );
    // 正文开始：思考收为摘要行，推理原文不再铺开，进度行切「正在输出回答」。
    expect(find.text('正在输出回答'), findsOneWidget);
    expect(find.text('模型思考中'), findsNothing);
    expect(find.textContaining('已思考'), findsOneWidget);
    expect(find.textContaining('推理内容第一行'), findsNothing);
    expect(find.textContaining('开始作答'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('子 Agent 卡：状态 pill、展开限高', (tester) async {
    final longOutput = List.generate(
      60,
      (i) => '第${i + 1}行子 Agent 输出',
    ).join('\n');
    await tester.pumpWidget(
      host(
        ChatBubble(
          isUser: false,
          text: '答案',
          subAgents: [
            (
              task: '调研A',
              step: '',
              thought: '',
              output: longOutput,
              running: false,
              status: 'done',
              steps: [],
              durationMs: null,
            ),
            (
              task: '调研B',
              step: '读取 b.dart',
              thought: '',
              output: '',
              running: true,
              status: 'done',
              steps: [],
              durationMs: null,
            ),
          ],
        ),
        width: 280,
      ),
    );

    expect(find.text('已完成'), findsOneWidget);
    expect(find.text('进行中'), findsOneWidget);
    // 运行中卡显示实时动态。
    expect(find.textContaining('读取 b.dart'), findsOneWidget);

    // 展开长输出：限高 220 内滚动，不把整条流顶走。
    await tester.tap(find.text('调研A'));
    await tester.pump();
    final boxes = tester.widgetList<ConstrainedBox>(
      find.byType(ConstrainedBox),
    );
    expect(
      boxes.any((b) => b.constraints.maxHeight == 220),
      isTrue,
      reason: '子 Agent 展开输出应与思考块同口径限高',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('子 Agent 卡：完成态无 output 时回退展示 thought 摘要', (tester) async {
    await tester.pumpWidget(
      host(
        const ChatBubble(
          isUser: false,
          text: '答案',
          subAgents: [
            (
              task: '调研C',
              step: '读了 c.dart',
              thought: '',
              output: '',
              running: false,
              status: 'done',
              steps: [],
              durationMs: null,
            ),
          ],
        ),
        width: 280,
      ),
    );
    expect(find.textContaining('读了 c.dart'), findsOneWidget);
    expect(find.text('（无输出）'), findsNothing);
  });

  testWidgets('子 Agent 卡：失败/超时/取消按状态着色，不再一律「已完成」', (tester) async {
    await tester.pumpWidget(
      host(
        const ChatBubble(
          isUser: false,
          text: '答案',
          subAgents: [
            (
              task: '失败任务',
              step: '',
              thought: '',
              output: 'boom',
              running: false,
              status: 'failed',
              steps: [],
              durationMs: null,
            ),
            (
              task: '超时任务',
              step: '',
              thought: '',
              output: 'timeout',
              running: false,
              status: 'timeout',
              steps: [],
              durationMs: null,
            ),
            (
              task: '取消任务',
              step: '',
              thought: '',
              output: 'cancelled',
              running: false,
              status: 'cancelled',
              steps: [],
              durationMs: null,
            ),
          ],
        ),
        width: 280,
      ),
    );

    expect(find.text('失败'), findsOneWidget);
    expect(find.text('超时'), findsOneWidget);
    expect(find.text('已取消'), findsOneWidget);
    expect(find.text('已完成'), findsNothing);

    final colors = buildIdeTheme(Brightness.dark).extension<IdeColors>()!;
    Color pillColor(String label) {
      final text = tester.widget<Text>(find.text(label));
      return text.style!.color!;
    }

    expect(pillColor('失败'), colors.statusError);
    expect(pillColor('超时'), colors.statusWarn);
    expect(pillColor('已取消'), colors.textMuted);
  });

  testWidgets('子 Agent 卡：失败预览取末行错误，正常仍取首行', (tester) async {
    await tester.pumpWidget(
      host(
        const ChatBubble(
          isUser: false,
          text: '答案',
          subAgents: [
            (
              task: '失败任务',
              step: '',
              thought: '',
              output: '开始读取 a.dart\n中间步骤\n错误：文件不存在',
              running: false,
              status: 'failed',
              steps: [],
              durationMs: null,
            ),
            (
              task: '成功任务',
              step: '',
              thought: '',
              output: '结论：一切正常\n补充细节',
              running: false,
              status: 'done',
              steps: [],
              durationMs: null,
            ),
          ],
        ),
        width: 280,
      ),
    );
    // 失败：错误在末尾，预览必须是末行。
    expect(find.text('错误：文件不存在'), findsOneWidget);
    expect(find.text('开始读取 a.dart'), findsNothing);
    // 成功：首行摘要。
    expect(find.text('结论：一切正常'), findsOneWidget);
  });

  testWidgets('子 Agent 卡展开后输出增长：停在底部跟随，上翻不跟随', (tester) async {
    String out(int n) => List.generate(n, (i) => '子任务第${i + 1}行输出').join('\n');
    Widget bubble(int n) => host(
      ChatBubble(
        isUser: false,
        text: '答案',
        subAgents: [
          (
            task: '长任务',
            step: '',
            thought: '',
            output: out(n),
            running: false,
            status: 'done',
            steps: [],
            durationMs: null,
          ),
        ],
      ),
      width: 280,
    );
    ScrollPosition pos() => tester
        .state<ScrollableState>(
          find
              .descendant(
                of: find.byType(Scrollbar),
                matching: find.byType(Scrollable),
              )
              .first,
        )
        .position;

    await tester.pumpWidget(bubble(60));
    await tester.tap(find.text('长任务'));
    await tester.pump();
    expect(pos().maxScrollExtent, greaterThan(0));
    expect(pos().pixels, closeTo(pos().maxScrollExtent, 1));

    // 增量到达且停在底部：跟随。
    await tester.pumpWidget(bubble(70));
    await tester.pump();
    expect(pos().pixels, closeTo(pos().maxScrollExtent, 1));

    // 上翻后增量不再拽回底部。
    pos().jumpTo(0);
    await tester.pump();
    await tester.pumpWidget(bubble(80));
    await tester.pump();
    expect(pos().maxScrollExtent, greaterThan(80));
    expect(pos().pixels, 0);
  });

  testWidgets('图片缩略图 ref 变化后显示新图（data URL 直接解码）', (tester) async {
    // 1×1 透明 PNG 与另一个不同字节的合法 PNG。
    const pngA =
        'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJ'
        'AAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==';
    const pngB =
        'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJ'
        'AAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';
    await tester.pumpWidget(host(const ChatImageThumb(ref: pngA), width: 200));
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget);
    // 比字节内容而非 Image 对象：Image.memory 每次 build 都新建包装对象，
    // identical 恒为 false，抓不到回归。
    List<int> bytesOf() =>
        (tester.widget<Image>(find.byType(Image)).image as MemoryImage).bytes;
    final first = bytesOf();

    // 同一元素复用、ref 换成另一张：必须重载，不能沿用旧 future 的图。
    await tester.pumpWidget(host(const ChatImageThumb(ref: pngB), width: 200));
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget);
    final second = bytesOf();
    expect(second, isNot(equals(first)), reason: '换成新图而非旧缓存');
  });

  testWidgets('审批卡差异用统一 diff 视图：单行号列、旧行 - 新行 +', (tester) async {
    await tester.pumpWidget(
      host(ApprovalDiff(oldText: 'a\nb\nc', newText: 'a\nB\nc'), width: 300),
    );

    // 公共前后缀作上下文，中间旧 b 删、新 B 增：两行都出现在同一 diff 流里。
    expect(find.byType(DiffView), findsOneWidget);
    final view = tester.widget<DiffView>(find.byType(DiffView));
    expect(view.dense, isTrue);
    expect(view.diff, contains('-b'));
    expect(view.diff, contains('+B'));
    expect(view.diff, startsWith('@@ '));
    // 紧凑模式只保留一列行号：不再渲染"旧版/新版"两栏标题。
    expect(find.textContaining('旧版（'), findsNothing);
    expect(find.textContaining('新版（'), findsNothing);
  });

  test('任务模型按代际丢弃切会话前的慢读取', () async {
    final loads = <String, Completer<List<TodoEntry>>>{
      'old': Completer<List<TodoEntry>>(),
      'new': Completer<List<TodoEntry>>(),
    };
    final model = ConversationTasksModel(
      loader: (_, sessionId) => loads[sessionId]!.future,
    );
    addTearDown(model.dispose);

    final oldLoad = model.sync(sessionId: 'old', rootPath: '/workspace');
    final newLoad = model.sync(sessionId: 'new', rootPath: '/workspace');
    loads['new']!.complete(const [
      TodoEntry(id: 'done', content: '新会话已完成', status: 'completed'),
      TodoEntry(id: 'doing', content: '新会话当前任务', status: 'in_progress'),
    ]);
    await newLoad;
    loads['old']!.complete(const [
      TodoEntry(id: 'old', content: '旧会话任务', status: 'in_progress'),
    ]);
    await oldLoad;

    expect(model.todos.map((e) => e.content), ['新会话已完成', '新会话当前任务']);
    expect(model.doneCount, 1);
    expect(model.currentTask?.content, '新会话当前任务');
  });

  test('任务模型 dispose 后慢读取不再通知', () async {
    final pending = Completer<List<TodoEntry>>();
    final model = ConversationTasksModel(loader: (_, _) => pending.future);
    var notifications = 0;
    model.addListener(() => notifications++);
    final load = model.sync(sessionId: 'session', rootPath: '/workspace');
    model.dispose();
    pending.complete(const [
      TodoEntry(id: 'late', content: '晚到任务', status: 'pending'),
    ]);
    await load;
    expect(notifications, 0);
  });

  testWidgets('任务卡默认收起，展开后状态分层且长清单限高', (tester) async {
    final entries = List<TodoEntry>.generate(
      50,
      (i) => TodoEntry(
        id: '$i',
        content: i == 0
            ? '已完成任务 0'
            : i == 1
            ? '当前任务 1'
            : '待办任务 $i',
        status: i == 0
            ? 'completed'
            : i == 1
            ? 'in_progress'
            : 'pending',
      ),
    );
    final model = await loadedModel(entries);
    addTearDown(model.dispose);
    await tester.pumpWidget(
      host(ConversationTaskCard(model: model), width: 280),
    );

    expect(find.text('1/50 个任务已完成'), findsOneWidget);
    expect(find.byKey(const ValueKey('conversationTaskList')), findsNothing);

    await tester.tap(find.text('1/50 个任务已完成'));
    await tester.pump();
    final list = find.byKey(const ValueKey('conversationTaskList'));
    expect(list, findsOneWidget);
    expect(tester.getSize(list).height, lessThanOrEqualTo(200));

    final colors = buildIdeTheme(Brightness.dark).extension<IdeColors>()!;
    final active = tester.widget<Container>(
      find.byKey(const ValueKey('conversationTaskRow-1')),
    );
    expect((active.decoration! as BoxDecoration).color, colors.accentSoft);
    expect(
      tester.widget<Text>(find.text('当前任务 1')).style?.fontWeight,
      FontWeight.w600,
    );
    expect(
      tester.widget<Text>(find.text('待办任务 2')).style?.color,
      colors.textMuted,
    );
    expect(
      tester.widget<Text>(find.text('已完成任务 0')).style?.decoration,
      TextDecoration.lineThrough,
    );

    await tester.drag(list, const Offset(0, -160));
    await tester.pump();
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('1/50 个任务已完成'));
    await tester.pump();
    expect(list, findsNothing);
  });

  testWidgets('流式摘要贴底部（仅次进度行之上）并随任务更新，无当前任务时隐藏', (tester) async {
    var entries = const [
      TodoEntry(id: 'done', content: '已完成', status: 'completed'),
      TodoEntry(id: 'doing', content: '正在检查对话流', status: 'in_progress'),
    ];
    final model = ConversationTasksModel(loader: (_, _) async => entries);
    await model.sync(sessionId: 'session', rootPath: '/workspace');
    addTearDown(model.dispose);
    await tester.pumpWidget(
      host(
        StreamingBlock(
          reasoning: '推理内容',
          content: '',
          tool: null,
          tasks: model,
        ),
        width: 280,
      ),
    );

    final summary = find.byKey(
      const ValueKey('conversationCurrentTaskSummary'),
    );
    expect(summary, findsOneWidget);
    expect(find.text('正在检查对话流'), findsOneWidget);
    expect(find.text('1/2'), findsOneWidget);
    // R-PROGRESS-BOTTOM 同口径：任务摘要不再紧跟 Agent 头，而是落到
    // 流式块末尾——在思考/正文之后、进度行之前，内容再长也不会被顶出视口。
    expect(
      tester.getTopLeft(summary).dy,
      greaterThan(
        tester
            .getTopLeft(find.byKey(const ValueKey('streamingThinkingBlock')))
            .dy,
      ),
    );
    expect(
      tester.getTopLeft(summary).dy,
      lessThan(
        tester.getTopLeft(find.byKey(const ValueKey('runProgressLine'))).dy,
      ),
    );

    entries = const [
      TodoEntry(id: 'done', content: '已完成', status: 'completed'),
      TodoEntry(id: 'doing', content: '更新后的当前任务', status: 'in_progress'),
    ];
    await model.reload();
    await tester.pump();
    expect(find.text('更新后的当前任务'), findsOneWidget);

    entries = const [
      TodoEntry(id: 'pending', content: '仅待办', status: 'pending'),
    ];
    await model.reload();
    await tester.pump();
    expect(summary, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('长工具摘要在窄面板单行省略且不溢出（进度行缩写后单行省略）', (tester) async {
    const tool = '正在读取一个非常长的工具说明，包含文件路径、参数与执行状态，必须收敛为一行而不是撑破面板';
    await tester.pumpWidget(
      host(
        const StreamingBlock(reasoning: '', content: '', tool: tool),
        width: 280,
      ),
    );

    // 在途工具并入顶部进度行：文案先缩成「执行工具：<类目 24 字…>」，
    // 再由进度行自身单行省略兜底（窄面板不撑破）。
    final text = tester.widget<Text>(
      find.textContaining('执行工具：${runProgressToolLabelForTest(tool)}'),
    );
    expect(text.maxLines, 1);
    expect(text.overflow, TextOverflow.ellipsis);
    expect(tester.getSize(find.byType(StreamingBlock)).width, 280);
    expect(tester.takeException(), isNull);
  });

  testWidgets('审批/提问卡作为列表尾部随滚动，不固定挤压聊天区', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildIdeTheme(Brightness.dark),
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 300,
              height: 240,
              child: ChatHistoryShardList(
                messageCount: 3,
                resetKey: 'session',
                controller: controller,
                streamingTail: const Text('流式尾部'),
                interactionTail: Container(
                  key: const ValueKey('approvalTail'),
                  height: 280,
                  color: Colors.amber,
                  child: const Text('审批卡'),
                ),
                itemBuilder: (context, index) =>
                    SizedBox(height: 40, child: Text('消息 $index')),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    // 尾卡在列表末尾，初始视口未滚到底时惰性构建不保证可见；
    // 关键口径是：列表可滚动承载高尾卡且无溢出异常。
    expect(tester.takeException(), isNull);

    controller.jumpTo(controller.position.maxScrollExtent);
    await tester.pump();
    // 高尾卡底部对齐视口底部：证明审批卡在列表内随滚动承载，
    // 而不是作为列表外固定子项挤压聊天区。
    expect(find.byKey(const ValueKey('approvalTail')), findsOneWidget);
    final listRect = tester.getRect(find.byType(ChatHistoryShardList));
    final tailRect = tester.getRect(find.byKey(const ValueKey('approvalTail')));
    expect(tailRect.bottom, lessThanOrEqualTo(listRect.bottom + 1));
    expect(tester.takeException(), isNull);
  });

  test('聊天区审批卡只在交互尾部构建一次（不再固定夹在列表与输入区之间）', () async {
    final src = await File('lib/ui/ide_shell_chat_build.dart').readAsString();
    expect(src.contains('interactionTail: _pendingInteractionTail'), isTrue);
    expect(
      RegExp(r'_ApprovalCard\(').allMatches(src).length,
      1,
      reason: '审批卡应只在 _pendingInteractionTail 中构建',
    );
  });

  testWidgets('用户气泡编辑重发与复制同一行，且不额外增加气泡高度', (tester) async {
    Widget hostBubble({VoidCallback? edit}) => MaterialApp(
      theme: buildIdeTheme(Brightness.dark),
      home: ThemeScope(
        controller: ThemeController(),
        child: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 320,
              child: ChatBubble(isUser: true, text: '测试消息', onEditResend: edit),
            ),
          ),
        ),
      ),
    );

    await tester.pumpWidget(hostBubble(edit: () {}));
    final editIcon = find.byIcon(Icons.edit_note_rounded);
    final copyIcon = find.byIcon(Icons.copy_rounded);
    expect(editIcon, findsOneWidget);
    expect(copyIcon, findsOneWidget);
    expect(
      tester.getCenter(editIcon).dy,
      closeTo(tester.getCenter(copyIcon).dy, 0.1),
      reason: '编辑重发应与复制同行',
    );
    final withEdit = tester.getSize(find.byType(ChatBubble)).height;

    await tester.pumpWidget(hostBubble(edit: null));
    final withoutEdit = tester.getSize(find.byType(ChatBubble)).height;
    expect(withEdit, withoutEdit, reason: '编辑入口不应额外占一行气泡高度');
    expect(tester.takeException(), isNull);
  });

  testWidgets('助手气泡无蓝条无底面、满宽直排（对照 Trae 截图轮）', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildIdeTheme(Brightness.dark),
        home: ThemeScope(
          controller: ThemeController(),
          child: const Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 320,
                child: ChatBubble(isUser: false, text: '答案'),
              ),
            ),
          ),
        ),
      ),
    );

    // 蓝条已删：无 assistantAccentBar 节点。
    expect(find.byKey(const ValueKey('assistantAccentBar')), findsNothing);
    // 气泡面透明无边框：正文直排（思考/命令/文件子卡自带面）。
    final surfaceFinder = find.byKey(const ValueKey('chatBubbleSurface'));
    final surface = tester.widget<Container>(surfaceFinder);
    final deco = surface.decoration! as BoxDecoration;
    expect(deco.color, Colors.transparent);
    expect(deco.border, isNull);
    // padding 归零：正文左缘即列表边距（去 14+12 双层缩进）。
    expect(surface.padding, EdgeInsets.zero);
    expect(tester.takeException(), isNull);
  });

  testWidgets('流式正文全量渲染并去掉尾部空行', (tester) async {
    // 12 行正文 + 尾部空行：流式期与完成态同口径，全量渲染。
    final text = List.generate(12, (i) => '正文第${i + 1}行').join('\n');
    await tester.pumpWidget(
      host(
        StreamingBlock(reasoning: '', content: '$text\n\n\n', tool: null),
        width: 280,
      ),
    );
    // 全部行可见（尾部空行仍被去掉）。
    expect(find.textContaining('正文第1行'), findsOneWidget);
    expect(find.textContaining('正文第5行'), findsOneWidget);
    expect(find.textContaining('正文第12行'), findsOneWidget);
    expect(find.textContaining('正文第13行'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('流式思考手动展开后，推理增长时停在底部跟随、上翻不跟随', (tester) async {
    String reasoning(int n) =>
        List.generate(n, (i) => '推理第${i + 1}行').join('\n');
    Widget block(int n) => host(
      StreamingBlock(reasoning: reasoning(n), content: '作答中', tool: null),
      width: 280,
    );
    ScrollPosition pos() => tester
        .state<ScrollableState>(
          find
              .descendant(
                of: find.byKey(const ValueKey('streamingThinkingBlock')),
                matching: find.byType(Scrollable),
              )
              .first,
        )
        .position;

    await tester.pumpWidget(block(60));
    await tester.tap(find.textContaining('已思考'));
    await tester.pump();
    expect(pos().maxScrollExtent, greaterThan(0));
    expect(pos().pixels, closeTo(pos().maxScrollExtent, 1));

    // 推理继续增长且停在底部：跟随，新推理不被顶出视口。
    await tester.pumpWidget(block(70));
    await tester.pump();
    expect(pos().pixels, closeTo(pos().maxScrollExtent, 1));

    // 用户上翻读旧推理：增长不再拽回底部。
    pos().jumpTo(0);
    await tester.pump();
    await tester.pumpWidget(block(80));
    await tester.pump();
    expect(pos().maxScrollExtent, greaterThan(80));
    expect(pos().pixels, 0);
  });

  testWidgets('流式思考摘要化后可点开回看推理，正文再变时复位', (tester) async {
    final long = List.generate(60, (i) => '推理第${i + 1}行').join('\n');
    await tester.pumpWidget(
      host(
        StreamingBlock(reasoning: long, content: '开始作答', tool: null),
        width: 280,
      ),
    );
    // 摘要态：只显示行数，正文不铺开。
    expect(find.textContaining('已思考'), findsOneWidget);
    expect(find.textContaining('推理第60行'), findsNothing);

    // 点摘要行：展开回看（限高滚动，全文可见）。
    await tester.tap(find.textContaining('已思考'));
    await tester.pump();
    expect(find.textContaining('推理第60行'), findsOneWidget);
    expect(find.textContaining('推理第1行'), findsOneWidget);
    final boxes = tester.widgetList<ConstrainedBox>(
      find.byType(ConstrainedBox),
    );
    expect(boxes.any((b) => b.constraints.maxHeight == 220), isTrue);

    // 正文继续流式（collapsed 再次翻转）：手动展开态复位，回到摘要。
    await tester.pumpWidget(
      host(
        StreamingBlock(reasoning: long, content: '', tool: null),
        width: 280,
      ),
    );
    await tester.pump();
    expect(find.text('模型思考中'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('流式首帧空内容显示「正在请求模型」进度行，出内容后切阶段', (tester) async {
    await tester.pumpWidget(
      host(
        const StreamingBlock(reasoning: '', content: '', tool: null),
        width: 280,
      ),
    );
    expect(find.text('正在请求模型'), findsOneWidget);

    await tester.pumpWidget(
      host(
        const StreamingBlock(reasoning: '', content: '开始作答', tool: null),
        width: 280,
      ),
    );
    expect(find.text('正在请求模型'), findsNothing);
    expect(find.textContaining('开始作答'), findsOneWidget);
  });

  testWidgets('运行中进度行分阶段：轮首「正在请求模型」/有活动后「正在等待模型下一步」', (tester) async {
    // 轮首无任何活动：「思考中」。
    await tester.pumpWidget(
      host(
        const StreamingBlock(reasoning: '', content: '', tool: null),
        width: 280,
      ),
    );
    expect(find.text('正在请求模型'), findsOneWidget);
    expect(find.text('正在等待模型下一步'), findsNothing);

    // 本轮已跑过命令、模型尚未回下一步：换「正在等待下一步」
    // （此前 commands 非空即整行隐藏，等模型窗口底部空白）。
    await tester.pumpWidget(
      host(
        StreamingBlock(
          reasoning: '',
          content: '',
          tool: null,
          commands: const [
            (
              command: 'ls',
              output: '',
              ok: true,
              exitCode: 0,
              imageRefs: [],
              background: false,
            ),
          ],
        ),
        width: 280,
      ),
    );
    expect(find.text('正在等待模型下一步'), findsOneWidget);
    expect(find.text('正在请求模型'), findsNothing);

    // 只读工具活动计数同口径。
    await tester.pumpWidget(
      host(
        const StreamingBlock(
          reasoning: '',
          content: '',
          tool: null,
          toolCounts: {'reads': 2},
        ),
        width: 280,
      ),
    );
    // 带工具计数时尾巴会附「（工具 2 次）」，按前缀匹配阶段名。
    expect(find.textContaining('正在等待模型下一步'), findsOneWidget);

    // 模型在流式（正文/推理已出）或工具在途：不进等待提示。
    await tester.pumpWidget(
      host(
        const StreamingBlock(
          reasoning: '',
          content: '作答中',
          tool: null,
          toolCounts: {'reads': 2},
        ),
        width: 280,
      ),
    );
    expect(find.text('正在请求模型'), findsNothing);
    expect(find.text('正在等待模型下一步'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('等待提示文字走 Trae 光效扫过：ShaderMask 持续动画不抛错', (tester) async {
    await tester.pumpWidget(
      host(
        const StreamingBlock(reasoning: '', content: '', tool: null),
        width: 280,
      ),
    );
    final shimmer = find.byType(ShimmerStatusText);
    expect(shimmer, findsOneWidget);
    expect(
      find.descendant(of: shimmer, matching: find.byType(ShaderMask)),
      findsOneWidget,
    );

    // 光效为 3s linear infinite：跨多个周期推进不抛错、不悬挂。
    await tester.pump(const Duration(seconds: 7));
    expect(tester.takeException(), isNull);
    expect(find.text('正在请求模型'), findsOneWidget);

    // 出正文后进度行不消失（常显阶段行），文案切到「正在输出回答」：
    // 光效随阶段续跑，不销毁也不重建子树。
    await tester.pumpWidget(
      host(
        const StreamingBlock(reasoning: '', content: '开始作答', tool: null),
        width: 280,
      ),
    );
    expect(shimmer, findsOneWidget);
    expect(find.text('正在输出回答'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('上下文环按占用阈值换色，悬浮含占用率与 token', (tester) async {
    final colors = buildIdeTheme(Brightness.dark).extension<IdeColors>()!;
    Color ringColor(WidgetTester t) => t
        .widget<CircularProgressIndicator>(
          find.byType(CircularProgressIndicator),
        )
        .color!;

    Future<void> pump(double ratio) => tester.pumpWidget(
      host(
        ChatBubble(
          isUser: false,
          text: '答案',
          contextUsed: (ratio * 100).round(),
          contextLimit: 100,
          promptTokens: 1200,
          completionTokens: 300,
          showFooterMeta: true,
        ),
        width: 280,
      ),
    );

    await pump(0.5);
    expect(ringColor(tester), colors.accent);
    await pump(0.8);
    expect(ringColor(tester), colors.statusWarn);
    await pump(0.95);
    expect(ringColor(tester), colors.statusError);
    // 悬浮气泡：占用率 + 已用/上限 + 本轮 ↑↓ token。
    final tip = tester.widget<Tooltip>(find.byType(Tooltip).first);
    expect(tip.message, contains('上下文占用 95%'));
    expect(tip.message, contains('↑1.2k ↓300 tokens'));
  });

  testWidgets('用户长消息超过 12 行折叠，可展开再收起', (tester) async {
    final text = List.generate(20, (i) => '日志第${i + 1}行').join('\n');
    await tester.pumpWidget(
      host(ChatBubble(isUser: true, text: text), width: 320),
    );
    expect(find.text('展开全部（共 20 行）'), findsOneWidget);
    // 折叠态正文限 12 行并省略。
    Text body() => tester.widget<Text>(find.text(text));
    expect(body().maxLines, 12);
    expect(body().overflow, TextOverflow.ellipsis);

    await tester.tap(find.text('展开全部（共 20 行）'));
    await tester.pump();
    expect(find.text('收起'), findsOneWidget);
    expect(body().maxLines, isNull);

    await tester.tap(find.text('收起'));
    await tester.pump();
    expect(find.text('展开全部（共 20 行）'), findsOneWidget);
    expect(body().maxLines, 12);
  });

  testWidgets('气泡复制：思考在前正文在后，并提示已复制', (tester) async {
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

    await tester.pumpWidget(
      host(
        const ChatBubble(
          isUser: false,
          text: '正文答案',
          thinking: '推理过程',
          showFooterMeta: true,
        ),
        width: 320,
      ),
    );
    await tester.tap(find.byTooltip('复制内容'));
    await tester.pump();

    // 思考不丢：剪贴板里必须先有推理再有正文。
    expect(copied, contains('推理过程'));
    expect(copied, contains('正文答案'));
    expect(copied!.indexOf('推理过程'), lessThan(copied!.indexOf('正文答案')));
    expect(find.text('已复制到剪贴板'), findsOneWidget);
  });

  test('发送/停止键角色同源：interrupt 在途为停止，queue 在途仍排队发送', () {
    // interrupt 模式在途：停止（可取消在跑的任务）。
    expect(
      composerSendActionForTest(
        sessionRunning: true,
        hasProject: false,
        interruptMode: true,
      ),
      ComposerSendAction.stop,
    );
    expect(
      composerSendActionForTest(
        sessionRunning: true,
        hasProject: true,
        interruptMode: true,
      ),
      ComposerSendAction.stop,
    );
    // queue 模式在途：仍是发送（入队，不打断当前轮）。
    expect(
      composerSendActionForTest(
        sessionRunning: true,
        hasProject: true,
        interruptMode: false,
      ),
      ComposerSendAction.send,
    );
    // 空闲且有项目：发送。
    expect(
      composerSendActionForTest(
        sessionRunning: false,
        hasProject: true,
        interruptMode: false,
      ),
      ComposerSendAction.send,
    );
    // 空闲且无项目：禁用。
    expect(
      composerSendActionForTest(
        sessionRunning: false,
        hasProject: false,
        interruptMode: false,
      ),
      ComposerSendAction.disabled,
    );
  });

  test('发送/停止键悬浮说明随状态变化（窄面板隐藏 hint 时仍可发现）', () {
    // interrupt 在途：说明停止的后果（排队保留）。
    expect(
      composerSendTooltipForTest(
        sessionRunning: true,
        hasProject: true,
        interruptMode: true,
      ),
      contains('停止'),
    );
    // queue 在途：说明是排队发送，不打断本轮。
    final queued = composerSendTooltipForTest(
      sessionRunning: true,
      hasProject: true,
      interruptMode: false,
    );
    expect(queued, contains('排队'));
    // 空闲有项目：说明会发送，并提示运行中的排队分派。
    final idle = composerSendTooltipForTest(
      sessionRunning: false,
      hasProject: true,
      interruptMode: false,
    );
    expect(idle, contains('发送'));
    expect(idle, contains('排队'));
    // 无项目：说明为什么点了没用。
    expect(
      composerSendTooltipForTest(
        sessionRunning: false,
        hasProject: false,
        interruptMode: false,
      ),
      contains('打开项目'),
    );
  });

  testWidgets('连续工具活动收起成一条 pill，点开就地展开命令与文件行', (tester) async {
    await tester.pumpWidget(
      host(
        ChatBubble(
          isUser: false,
          text: '答案',
          commands: const [
            (
              command: 'ls -1',
              output: 'one',
              ok: true,
              exitCode: 0,
              imageRefs: <String>[],
              background: false,
            ),
            (
              command: 'pwd',
              output: '/tmp',
              ok: true,
              exitCode: 0,
              imageRefs: <String>[],
              background: false,
            ),
          ],
          files: const ['a.dart', 'b.dart'],
        ),
        width: 320,
      ),
    );
    // 收起态：只露一行摘要，副作用（命令/文件行）全藏起来。
    expect(find.text('2 条命令 · 2 个文件改动'), findsOneWidget);
    expect(find.text('ls -1'), findsNothing);
    expect(find.text('a.dart'), findsNothing);
    expect(
      find.byKey(const ValueKey('conversationToolActivityDetail')),
      findsNothing,
    );

    // 点摘要就地展开，命令与文件行原样回来。
    await tester.tap(find.text('2 条命令 · 2 个文件改动'));
    await tester.pumpAndSettle();
    expect(find.text('ls -1'), findsOneWidget);
    expect(find.text('a.dart'), findsOneWidget);
    expect(find.byType(Dialog), findsNothing);
  });

  testWidgets('文件改动 8 个以内直显，超过 8 个才折叠为汇总入口', (tester) async {
    await tester.pumpWidget(
      host(
        ChatBubble(
          isUser: false,
          text: '答案',
          files: const ['a.dart', 'b.dart', 'c.dart', 'd.dart'],
          keptFiles: const ['a.dart'],
        ),
        width: 320,
      ),
    );
    // 聚合卡口径：文件改动算 1 个条目，4 个不触发收起，全部直显、不出弹窗入口。
    expect(find.text('d.dart'), findsOneWidget);
    expect(find.text('本轮共改动 4 个文件，点击查看全部'), findsNothing);
    // 已保留文件不再给回退入口（无 versionId 时行内只有文件名）。
    expect(find.text('a.dart'), findsOneWidget);
  });

  testWidgets('文件改动超过 8 个直显 8 行 + 保留汇总入口', (tester) async {
    final files = [for (var i = 1; i <= 10; i++) 'f$i.dart'];
    await tester.pumpWidget(
      host(ChatBubble(isUser: false, text: '答案', files: files), width: 320),
    );
    expect(find.text('f8.dart'), findsOneWidget);
    expect(find.text('f9.dart'), findsNothing);
    expect(find.text('本轮共改动 10 个文件，点击查看全部'), findsOneWidget);
  });
}
