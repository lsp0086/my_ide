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

  BoxDecoration barDecoration(WidgetTester tester, int index) {
    final container = tester.widget<Container>(
      find
          .byKey(const ValueKey('commandBlockStatusBar'))
          .at(index),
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
            ),
            (
              command: 'grep needle f.txt',
              output: 'needle here',
              ok: true,
              exitCode: 0,
              imageRefs: <String>[],
            ),
            (
              command: 'make build',
              output: 'boom',
              ok: false,
              exitCode: 2,
              imageRefs: <String>[],
            ),
          ],
        ),
      ),
    );

    // 执行即开新块：3 条命令 3 个块，块头各带 `$ 命令`。
    expect(find.byType(CommandBlock), findsNWidgets(3));
    expect(find.text(r'$ ls -1'), findsOneWidget);
    expect(find.text(r'$ grep needle f.txt'), findsOneWidget);
    expect(find.text(r'$ make build'), findsOneWidget);
    // 折叠态首行预览逐块可见。
    expect(find.text('a.txt'), findsOneWidget);
    expect(find.text('needle here'), findsOneWidget);
    expect(find.text('boom'), findsOneWidget);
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

    // 折叠态：首行预览 + 隐藏行数提示（去尾空行后 4 行，隐藏 3 行）。
    expect(find.text('line1'), findsOneWidget);
    expect(find.text('已隐藏 3 行'), findsOneWidget);
    expect(find.text('line2'), findsNothing);
    expect(find.text('line4'), findsNothing);

    // 块头点击展开：全文可见，隐藏提示消失。
    await tester.tap(find.text(r'$ cat big.log'));
    await tester.pump();
    expect(find.text('已隐藏 3 行'), findsNothing);
    expect(find.textContaining('line2'), findsOneWidget);
    expect(find.textContaining('line4'), findsOneWidget);

    // 再点击折叠：预览与隐藏提示回来。
    await tester.tap(find.text(r'$ cat big.log'));
    await tester.pump();
    expect(find.text('line1'), findsOneWidget);
    expect(find.text('已隐藏 3 行'), findsOneWidget);
    expect(find.text('line2'), findsNothing);
  });

  testWidgets('H13 成功/失败色条与 exit code 标记', (tester) async {
    final colors = buildIdeTheme(Brightness.dark).extension<IdeColors>()!;

    // 成功块（exit 0）：色条绿。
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
    expect(barDecoration(tester, 0).color, colors.statusOk);
    expect(find.text('exit 0'), findsOneWidget);

    // 失败块（exit 2）：色条红 + exit 2。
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
    expect(barDecoration(tester, 0).color, colors.statusError);
    expect(find.text('exit 2'), findsOneWidget);

    // 无 exitCode 的失败：色条同样红。
    await tester.pumpWidget(
      host(const CommandBlock(command: 'oops', output: 'x', ok: false)),
    );
    expect(barDecoration(tester, 0).color, colors.statusError);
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
}
