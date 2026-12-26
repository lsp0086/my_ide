import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/ide_shell.dart';

/// H13 终端命令块（Contour 口径）：每条命令输出聚合为块、成功/失败
/// 色条（exit code）、块头点击折叠/展开（长输出「已隐藏 N 行」）、
/// 复制输出/Rerun。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Widget host(Widget child) => MaterialApp(
    theme: buildIdeTheme(Brightness.dark),
    home: ThemeScope(
      controller: ThemeController(),
      child: Scaffold(body: SingleChildScrollView(child: child)),
    ),
  );

  BoxDecoration pillDecoration(WidgetTester tester, int index) {
    final container = tester.widget<Container>(
      find.byKey(const ValueKey('commandBlockStatusPill')).at(index),
    );
    return container.decoration! as BoxDecoration;
  }

  testWidgets('H13 每条命令输出聚合为独立块（分块渲染）', (tester) async {
    await tester.pumpWidget(
      host(
        CommandsGroup(
          commands: const [
            (
              command: 'ls -1',
              output: 'a.txt\nb.txt\n',
              ok: true,
              exitCode: 0,
              imageRefs: <String>[],
              background: false,
            ),
            (
              command: 'grep needle f.txt',
              output: 'needle here',
              ok: true,
              exitCode: 0,
              imageRefs: <String>[],
              background: false,
            ),
            (
              command: 'make build',
              output: 'boom',
              ok: false,
              exitCode: 2,
              imageRefs: <String>[],
              background: false,
            ),
          ],
        ),
      ),
    );

    // 执行即开新块：3 条命令 3 个块，块身显示原始命令（T5 后无 $ 加工）。
    expect(find.byType(CommandBlock), findsNWidgets(3));
    expect(find.text('ls -1'), findsOneWidget);
    expect(find.text('grep needle f.txt'), findsOneWidget);
    expect(find.text('make build'), findsOneWidget);
    // 折叠窄条（Trae 口径）只给命令 + 单行摘要：多行成功块报隐藏行数，
    // 单行成功块内联原文结果；失败块默认展开，错误行直接可见。
    expect(find.text('a.txt'), findsNothing);
    expect(find.text('已隐藏 1 行'), findsOneWidget);
    expect(find.text('needle here'), findsOneWidget);
    expect(find.text('boom'), findsOneWidget);
  });

  testWidgets('命令输出里的终端转义序列被剥掉，不显示成乱码', (tester) async {
    // 真实命令（ls --color / npm / cargo / pytest）输出几乎都带 ANSI 色码。
    const colored =
        '\u001b[32m✓\u001b[0m 编译通过\n'
        '\u001b[1m\u001b[31merror:\u001b[0m undefined symbol foo\n'
        '\u001b]8;;https://example.com\u0007链接\u001b]8;;\u0007';
    await tester.pumpWidget(
      host(
        const CommandBlock(
          command: 'make build',
          output: colored,
          ok: false,
          exitCode: 2,
        ),
      ),
    );
    await tester.pump();

    // 展开正文（失败块默认展开）不得含 ESC / BEL 等控制字符。
    final texts = tester
        .widgetList<SelectableText>(find.byType(SelectableText))
        .map((t) => t.data ?? '')
        .toList();
    expect(texts, isNotEmpty);
    for (final t in texts) {
      expect(t.contains('\u001b'), isFalse, reason: 'ESC 未剥离：$t');
      expect(t.contains('\u0007'), isFalse, reason: 'BEL 未剥离：$t');
      expect(t.contains('[32m'), isFalse, reason: '残留 SGR 片段：$t');
      expect(t.contains(']8;;'), isFalse, reason: '残留 OSC 片段：$t');
    }
    // 可见文本保留。
    expect(texts.any((t) => t.contains('编译通过')), isTrue);
    expect(texts.any((t) => t.contains('error:')), isTrue);
    expect(texts.any((t) => t.contains('链接')), isTrue);
  });

  testWidgets('H13 长输出折叠显「已隐藏 N 行」，块头点击展开/再折叠', (tester) async {
    await tester.pumpWidget(
      host(
        const CommandBlock(
          command: 'cat big.log',
          output: 'line1\nline2\nline3\nline4\n',
          ok: true,
          exitCode: 0,
        ),
      ),
    );

    // 折叠态：单行窄条只留隐藏行数提示（去尾空行后 4 行，隐藏 3 行），
    // 不再预览首行——Trae 卡同样不在折叠行里铺内容。
    expect(find.text('line1'), findsNothing);
    expect(find.text('已隐藏 3 行'), findsOneWidget);
    expect(find.text('line2'), findsNothing);
    expect(find.text('line4'), findsNothing);

    // 块身点击展开：全文可见，隐藏提示消失。
    await tester.tap(find.text('cat big.log'));
    await tester.pump();
    expect(find.text('已隐藏 3 行'), findsNothing);
    expect(find.textContaining('line2'), findsOneWidget);
    expect(find.textContaining('line4'), findsOneWidget);

    // 再点击折叠：隐藏提示回来、正文收回。
    await tester.tap(find.text('cat big.log'));
    await tester.pump();
    expect(find.text('line1'), findsNothing);
    expect(find.text('已隐藏 3 行'), findsOneWidget);
    expect(find.text('line2'), findsNothing);
  });

  testWidgets('单行输出展开不做高度过渡（避免几像素滑入抖动）', (tester) async {
    await tester.pumpWidget(
      host(
        const CommandBlock(
          command: 'echo ok',
          output: 'ok',
          ok: true,
          exitCode: 0,
        ),
      ),
    );

    // 折叠态（单行预览）与展开态（单行全文）同高：不套高度过渡。
    expect(find.byType(AnimatedSize), findsNothing);
    await tester.tap(find.text('echo ok'));
    await tester.pump();
    expect(find.text('ok'), findsOneWidget);
    expect(find.byType(AnimatedSize), findsNothing);

    // 多行输出仍保留 160ms 过渡。
    await tester.pumpWidget(
      host(
        const CommandBlock(
          command: 'cat big.log',
          output: 'line1\nline2\nline3\n',
          ok: true,
          exitCode: 0,
        ),
      ),
    );
    expect(
      tester.widget<AnimatedSize>(find.byType(AnimatedSize)).duration,
      const Duration(milliseconds: 160),
    );
  });

  testWidgets('T5 成功/失败状态 pill 与 exit code 标记', (tester) async {
    final colors = buildIdeTheme(Brightness.dark).extension<IdeColors>()!;

    // 成功块（exit 0）：pill 绿底（12% 透明度语义色）。
    await tester.pumpWidget(
      host(
        const CommandBlock(
          command: 'echo ok',
          output: 'ok',
          ok: true,
          exitCode: 0,
        ),
      ),
    );
    expect(
      pillDecoration(tester, 0).color,
      colors.statusOk.withValues(alpha: 0.12),
    );
    expect(find.text('成功'), findsOneWidget);

    // 失败块（exit 2）：pill 红底 + exit 2。
    await tester.pumpWidget(
      host(
        const CommandBlock(
          command: 'make build',
          output: 'boom',
          ok: false,
          exitCode: 2,
        ),
      ),
    );
    expect(
      pillDecoration(tester, 0).color,
      colors.statusError.withValues(alpha: 0.12),
    );
    expect(find.text('exit 2'), findsOneWidget);

    // 无 exitCode 的失败：pill 同样红。
    await tester.pumpWidget(
      host(const CommandBlock(command: 'oops', output: 'x', ok: false)),
    );
    expect(
      pillDecoration(tester, 0).color,
      colors.statusError.withValues(alpha: 0.12),
    );
    expect(find.text('失败'), findsOneWidget);
  });

  testWidgets('H13 超过 4 条命令折叠收纳，点击展开全部（分组折叠文案）', (tester) async {
    final commands = List.generate(
      6,
      (i) => (
        command: 'cmd $i',
        output: 'out $i',
        ok: true,
        exitCode: 0,
        imageRefs: const <String>[],
        background: false,
      ),
    );
    await tester.pumpWidget(host(CommandsGroup(commands: commands)));

    // 折叠态只显前 4 块 + 展开入口（含剩余数量文案）。
    expect(find.byType(CommandBlock), findsNWidgets(4));
    expect(find.text('cmd 5'), findsNothing);
    expect(find.text('还有 2 条命令，点击展开（共 6 条）'), findsOneWidget);

    await tester.tap(find.text('还有 2 条命令，点击展开（共 6 条）'));
    await tester.pump();
    expect(find.byType(CommandBlock), findsNWidgets(6));
    expect(find.text('收起命令（共 6 条）'), findsOneWidget);
  });

  testWidgets('H13 块动作：复制输出反馈与 Rerun 回调', (tester) async {
    var reran = '';
    await tester.pumpWidget(
      host(
        CommandBlock(
          command: 'flutter test',
          output: 'All tests passed!',
          ok: true,
          onRerun: (c) => reran = c,
        ),
      ),
    );

    // 复制输出：点击后按钮反馈「已复制」。
    await tester.tap(find.byTooltip('复制输出'));
    await tester.pump();
    expect(find.byTooltip('已复制'), findsOneWidget);

    // Rerun：把原命令交回调用方（接回对话发送链）。
    await tester.tap(find.byTooltip('重新执行'));
    await tester.pump();
    expect(reran, 'flutter test');
  });

  testWidgets('失败但 exit 0：状态文本与 pill 同源，不显示绿色 exit 0', (tester) async {
    final colors = buildIdeTheme(Brightness.dark).extension<IdeColors>()!;
    await tester.pumpWidget(
      host(
        const CommandBlock(
          command: 'false-ok',
          output: 'oops',
          ok: false,
          exitCode: 0,
        ),
      ),
    );
    expect(
      pillDecoration(tester, 0).color,
      colors.statusError.withValues(alpha: 0.12),
    );
    expect(find.text('exit 0'), findsNothing);
    expect(find.text('失败'), findsOneWidget);
  });

  testWidgets('失败命令默认展开输出，成功命令保持折叠', (tester) async {
    await tester.pumpWidget(
      host(
        const CommandBlock(
          command: 'make build',
          output: 'compiling...\nlinker error: undefined symbol foo',
          ok: false,
          exitCode: 2,
        ),
      ),
    );
    // 失败块默认展开：错误上下文直接可见，无需多点一次。
    expect(find.textContaining('compiling...'), findsOneWidget);
    expect(find.textContaining('linker error'), findsOneWidget);
    expect(find.text('已隐藏 1 行'), findsNothing);

    // 点击折叠后回到单行窄条：只报隐藏行数，不预览末行原文。
    await tester.tap(find.text('make build'));
    await tester.pump();
    expect(find.text('linker error: undefined symbol foo'), findsNothing);
    expect(find.text('compiling...'), findsNothing);
    expect(find.text('已隐藏 1 行'), findsOneWidget);
  });

  testWidgets('失败块展开即贴底显示错误行（错误总在输出末尾）', (tester) async {
    final longOutput = List.generate(
      80,
      (i) => '编译第 ${i + 1} 行：处理模块 m$i',
    ).join('\n');
    await tester.pumpWidget(
      host(
        CommandBlock(
          command: 'make build',
          output: '$longOutput\nerror: undefined symbol foo',
          ok: false,
          exitCode: 2,
        ),
      ),
    );
    await tester.pump();
    // 失败默认展开且滚动贴底：末行错误直接在视口内，无需手滚。
    final scrollable = find.descendant(
      of: find.byType(Scrollbar),
      matching: find.byType(Scrollable),
    );
    final position = tester.state<ScrollableState>(scrollable.first).position;
    expect(position.maxScrollExtent, greaterThan(0));
    expect(position.pixels, closeTo(position.maxScrollExtent, 1));

    // 用户折叠后再展开：仍贴底（展开动作本身也接续尾部）。
    await tester.tap(find.text('make build'));
    await tester.pump();
    await tester.tap(find.text('make build'));
    await tester.pump();
    final again = tester.state<ScrollableState>(scrollable.first).position;
    expect(again.pixels, closeTo(again.maxScrollExtent, 1));
  });

  testWidgets('ok 真但 exit 非 0：pill 红即默认展开（初值与成败同源）', (tester) async {
    final colors = buildIdeTheme(Brightness.dark).extension<IdeColors>()!;
    await tester.pumpWidget(
      host(
        const CommandBlock(
          command: 'weird-tool',
          output: 'first line\nsecond line',
          ok: true,
          exitCode: 2,
        ),
      ),
    );
    // pill 红：块必须同样按失败对待（展开），不能"红 pill + 折叠"。
    expect(
      pillDecoration(tester, 0).color,
      colors.statusError.withValues(alpha: 0.12),
    );
    expect(find.text('已隐藏 1 行'), findsNothing);
    expect(find.textContaining('second line'), findsOneWidget);
  });

  testWidgets('失败跳转后位置指示 N/M 同步，并从此处继续下一条', (tester) async {
    final commands = List.generate(
      4,
      (i) => (
        command: 'cmd $i',
        output: 'out $i',
        ok: i != 1,
        exitCode: i == 1 ? 1 : 0,
        imageRefs: const <String>[],
        background: false,
      ),
    );
    await tester.pumpWidget(host(CommandsGroup(commands: commands)));

    await tester.tap(find.byTooltip('下一条失败'));
    await tester.pump();
    // 失败在第 2 块：指示必须是 2/4（此前只写失败游标，指示不更新）。
    expect(find.text('2/4'), findsOneWidget);

    // 从此处继续「下一条」：落在第 3 块。
    await tester.tap(find.byTooltip('下一条命令'));
    await tester.pump();
    expect(find.text('3/4'), findsOneWidget);
  });

  testWidgets('流式输出增量不重置用户展开态，仅成败翻转才按初值重置', (tester) async {
    Widget block(String output, {bool ok = true}) =>
        host(CommandBlock(command: 'npm run watch', output: output, ok: ok));

    await tester.pumpWidget(block('line1\nline2'));
    expect(find.text('已隐藏 1 行'), findsOneWidget);

    // 用户展开。
    await tester.tap(find.text('npm run watch'));
    await tester.pump();
    expect(find.text('已隐藏 1 行'), findsNothing);

    // 输出增量重建（ok 不变）：保持展开。
    await tester.pumpWidget(block('line1\nline2\nline3'));
    await tester.pump();
    expect(find.text('已隐藏 1 行'), findsNothing);

    // 成败翻转（成功→失败）：按新初值展开（失败默认展开）。
    await tester.pumpWidget(block('line1\nline2\nline3', ok: false));
    await tester.pump();
    expect(find.text('已隐藏 1 行'), findsNothing);
  });

  testWidgets('展开态流式输出增长：停在底部跟随，上翻后不跟随', (tester) async {
    String out(int lines) =>
        List.generate(lines, (i) => '编译第 ${i + 1} 行：处理模块 m$i').join('\n');
    Widget block(int lines) =>
        host(CommandBlock(command: 'make watch', output: out(lines), ok: true));
    // 每次重建后 ScrollPosition 可能被替换：按当前树重新取，不缓存旧实例。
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

    await tester.pumpWidget(block(80));
    // 成功块默认折叠：先展开（展开动作本身贴底）。
    await tester.tap(find.text('make watch'));
    await tester.pump(const Duration(milliseconds: 200));
    expect(pos().maxScrollExtent, greaterThan(0));
    expect(pos().pixels, closeTo(pos().maxScrollExtent, 1));

    // 输出继续增长且用户停在底部：跟随贴底，新输出不被顶出视口。
    await tester.pumpWidget(block(120));
    await tester.pump(const Duration(milliseconds: 200));
    expect(pos().pixels, closeTo(pos().maxScrollExtent, 1));

    // 用户上翻查看旧输出：增量不再把视口拽回底部。
    pos().jumpTo(0);
    await tester.pump();
    await tester.pumpWidget(block(160));
    await tester.pump(const Duration(milliseconds: 200));
    expect(pos().maxScrollExtent, greaterThan(80));
    expect(pos().pixels, 0);
  });

  testWidgets('跳转条：首次「下一条」落在第 1 块并显示位置 N/M', (tester) async {
    final commands = List.generate(
      3,
      (i) => (
        command: 'cmd $i',
        output: 'out $i',
        ok: true,
        exitCode: 0,
        imageRefs: const <String>[],
        background: false,
      ),
    );
    await tester.pumpWidget(host(CommandsGroup(commands: commands)));
    // 未跳转前不显示位置指示。
    expect(find.text('1/3'), findsNothing);

    await tester.tap(find.byTooltip('下一条命令'));
    await tester.pump();
    // 游标初值 -1：首次点击目标是第 1 块（1/3），不是第 2 块。
    expect(find.text('1/3'), findsOneWidget);

    await tester.tap(find.byTooltip('下一条命令'));
    await tester.pump();
    expect(find.text('2/3'), findsOneWidget);
  });

  testWidgets('下一条失败：ok 为真但 exit 非 0 也算失败（与色条同源）', (tester) async {
    await tester.pumpWidget(
      host(
        CommandsGroup(
          commands: const [
            (
              command: 'a',
              output: 'a',
              ok: true,
              exitCode: 0,
              imageRefs: <String>[],
              background: false,
            ),
            (
              command: 'b',
              output: 'b',
              ok: true,
              exitCode: 2,
              imageRefs: <String>[],
              background: false,
            ),
          ],
        ),
      ),
    );
    // 第二条 ok 真但 exit 2：跳转条必须有失败入口。
    expect(find.byTooltip('下一条失败'), findsOneWidget);
  });

  testWidgets('折叠态跳到隐藏块：自动展开并描边高亮后熄灭', (tester) async {
    final commands = List.generate(
      6,
      (i) => (
        command: 'cmd $i',
        output: 'out $i',
        ok: i != 5,
        exitCode: i == 5 ? 1 : 0,
        imageRefs: const <String>[],
        background: false,
      ),
    );
    await tester.pumpWidget(host(CommandsGroup(commands: commands)));
    // 折叠态只构建前 4 块。
    expect(find.byType(CommandBlock), findsNWidgets(4));

    // 失败在第 6 块（隐藏区）：跳转必须先展开，否则目标块不存在。
    await tester.tap(find.byTooltip('下一条失败'));
    await tester.pumpAndSettle();
    expect(find.byType(CommandBlock), findsNWidgets(6));
    expect(find.text('6/6'), findsOneWidget);

    final target = tester.widget<CommandBlock>(find.byType(CommandBlock).last);
    expect(target.highlighted, isTrue);

    // 1.5s 后描边自动熄灭。
    await tester.pump(const Duration(milliseconds: 1600));
    final after = tester.widget<CommandBlock>(find.byType(CommandBlock).last);
    expect(after.highlighted, isFalse);
  });

  testWidgets('同条数命令集替换（rerun）后块键表重建、高亮熄灭', (tester) async {
    List<
      ({
        String command,
        String output,
        bool ok,
        int? exitCode,
        List<String> imageRefs,
        bool background,
      })
    >
    cmds(String a) => [
      (
        command: a,
        output: 'o',
        ok: true,
        exitCode: 0,
        imageRefs: const <String>[],
        background: false,
      ),
      (
        command: 'b',
        output: 'o',
        ok: true,
        exitCode: 0,
        imageRefs: const <String>[],
        background: false,
      ),
    ];
    await tester.pumpWidget(host(CommandsGroup(commands: cmds('a'))));
    await tester.tap(find.byTooltip('下一条命令'));
    await tester.pump();
    expect(find.text('1/2'), findsOneWidget);

    // 同长度但内容替换：旧 GlobalKey 若复用会滚到错误块。
    await tester.pumpWidget(host(CommandsGroup(commands: cmds('z'))));
    await tester.pump();
    expect(find.text('z'), findsOneWidget);
    expect(find.text('a'), findsNothing);
    final blocks = tester
        .widgetList<CommandBlock>(find.byType(CommandBlock))
        .toList();
    expect(blocks.every((b) => !b.highlighted), isTrue);
  });

  test('失败跳转纯函数：只有一处失败时不原地打转，从头重找', () {
    // 唯一失败块在 1：从 -1 找到 1；再从 1 找又回到 1（循环语义）。
    expect(CommandsGroup.nextFailedIndexForTest([false, true, false], -1), 1);
    expect(CommandsGroup.nextFailedIndexForTest([false, true, false], 1), 1);
    // 多处失败：按顺序前进，末尾回绕到第一处。
    final flags = [false, true, false, true];
    expect(CommandsGroup.nextFailedIndexForTest(flags, -1), 1);
    expect(CommandsGroup.nextFailedIndexForTest(flags, 1), 3);
    expect(CommandsGroup.nextFailedIndexForTest(flags, 3), 1, reason: '回绕');
    // 无失败：-1。
    expect(CommandsGroup.nextFailedIndexForTest([false, false], -1), -1);
    expect(CommandsGroup.nextFailedIndexForTest(const [], 0), -1);
  });

  testWidgets('命令集变短后游标复位：位置指示不越界成 6/2', (tester) async {
    List<
      ({
        String command,
        String output,
        bool ok,
        int? exitCode,
        List<String> imageRefs,
        bool background,
      })
    >
    cmds(int n) => [
      for (var i = 0; i < n; i++)
        (
          command: 'cmd $i',
          output: 'out $i',
          ok: true,
          exitCode: 0,
          imageRefs: const <String>[],
          background: false,
        ),
    ];

    await tester.pumpWidget(host(CommandsGroup(commands: cmds(6))));
    await tester.tap(find.byTooltip('下一条命令'));
    await tester.pump();
    expect(find.text('1/6'), findsOneWidget);

    // 列表替换为 2 条：旧游标 0 仍在范围内但语义已失效，必须复位。
    await tester.pumpWidget(host(CommandsGroup(commands: cmds(2))));
    await tester.pump();
    expect(find.textContaining('/2'), findsNothing, reason: '复位后不显示位置指示');

    // 复位后首次「下一条」仍落在第 1 块（与初次一致）。
    await tester.tap(find.byTooltip('下一条命令'));
    await tester.pump();
    expect(find.text('1/2'), findsOneWidget);
  });

  testWidgets('流式输出增长不重建块键表：展开态与跳转游标都保留', (tester) async {
    List<
      ({
        String command,
        String output,
        bool ok,
        int? exitCode,
        List<String> imageRefs,
        bool background,
      })
    >
    cmds(String output) => [
      (
        command: 'make watch',
        output: output,
        ok: true,
        exitCode: 0,
        imageRefs: const <String>[],
        background: false,
      ),
      (
        command: 'b',
        output: 'o',
        ok: true,
        exitCode: 0,
        imageRefs: const <String>[],
        background: false,
      ),
    ];
    final first = List.generate(20, (i) => '第 ${i + 1} 行').join('\n');
    await tester.pumpWidget(host(CommandsGroup(commands: cmds(first))));
    // 跳到第 1 块并展开看输出。
    await tester.tap(find.byTooltip('下一条命令'));
    await tester.pump();
    expect(find.text('1/2'), findsOneWidget);
    await tester.tap(find.text('make watch'));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('已隐藏 19 行'), findsNothing);
    expect(find.byType(Scrollbar), findsOneWidget);

    // 同一条命令输出继续增长（流式）：不能因为指纹变化重建键表，
    // 否则块 State 重建 → 展开态丢失、游标复位成未跳转。
    await tester.pumpWidget(
      host(CommandsGroup(commands: cmds('$first\n第 21 行'))),
    );
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('1/2'), findsOneWidget, reason: '跳转游标不应被增量复位');
    expect(find.byType(Scrollbar), findsOneWidget, reason: '展开态不应被增量收起');
  });

  test('T5 后非 shell 工具按类型取图标与入口判定，shell 命令正文保持原样', () {
    // 命令正文=原始命令（无 $ 加工）；shellLike 只服务「在终端打开」与图标。
    expect(shellLikeCommandForTest('ls -la'), isTrue);
    expect(shellLikeCommandForTest('browser_open https://a.b'), isFalse);
    expect(shellLikeCommandForTest('fetch_url https://a.b'), isFalse);
    expect(shellLikeCommandForTest('poll_task t1'), isFalse);
    expect(shellLikeCommandForTest('terminal_poll s1'), isFalse);
    expect(shellLikeCommandForTest('mcp__srv__tool'), isFalse);

    expect(commandToolIconForTest('browser_click x'), Icons.public_rounded);
    expect(commandToolIconForTest('fetch_url u'), Icons.link_rounded);
    expect(commandToolIconForTest('poll_task t'), Icons.hourglass_top_rounded);
    expect(
      commandToolIconForTest('terminal_poll s'),
      Icons.hourglass_top_rounded,
    );
    expect(commandToolIconForTest('mcp__srv__tool'), Icons.extension_rounded);
    expect(commandToolIconForTest('npm test'), Icons.terminal_rounded);
  });

  test('子 Agent 卡稳定 key：同名任务按出现序号区分，不产生重复 key', () {
    final keys = subAgentCardKeysForTest(['调研', '实现', '调研']);
    expect(keys.toSet().length, keys.length);
    expect(keys[0], const ValueKey('subagent-调研-0'));
    expect(keys[1], const ValueKey('subagent-实现-0'));
    expect(keys[2], const ValueKey('subagent-调研-1'));
    // 增删其他项后同名任务 key 不变：既有卡片展开态不错挂。
    final afterInsert = subAgentCardKeysForTest(['新任务', '调研', '实现', '调研']);
    expect(afterInsert[1], keys[0]);
    expect(afterInsert[3], keys[2]);
  });

  testWidgets('后台命令块头标注「后台」，前台命令不标', (tester) async {
    await tester.pumpWidget(
      host(
        const CommandBlock(
          command: 'npm run dev',
          output: 'listening',
          ok: true,
          background: true,
        ),
      ),
    );
    expect(find.text('后台'), findsOneWidget);

    await tester.pumpWidget(
      host(const CommandBlock(command: 'echo ok', output: 'ok', ok: true)),
    );
    expect(find.text('后台'), findsNothing);
  });

  testWidgets('「在终端打开」入口：shell 命令显示并可回传，非 shell 工具不显示', (tester) async {
    final opened = <String>[];
    await tester.pumpWidget(
      host(
        CommandBlock(
          command: 'flutter test',
          output: 'ok',
          ok: true,
          exitCode: 0,
          onOpenTerminal: opened.add,
        ),
      ),
    );
    expect(find.byTooltip('在终端打开'), findsOneWidget);
    await tester.tap(find.byTooltip('在终端打开'));
    await tester.pump();
    expect(opened, ['flutter test']);

    // 浏览器工具轨迹不是终端输入：即使回调存在也不提供入口。
    await tester.pumpWidget(
      host(
        CommandBlock(
          command: 'browser_open https://a.b',
          output: 'ok',
          ok: true,
          onOpenTerminal: opened.add,
        ),
      ),
    );
    expect(find.byTooltip('在终端打开'), findsNothing);
    // 未接线（回调为 null）同样不显示。
    await tester.pumpWidget(
      host(const CommandBlock(command: 'ls', output: 'a', ok: true)),
    );
    expect(find.byTooltip('在终端打开'), findsNothing);
  });
}
