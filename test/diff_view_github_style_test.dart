import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/ui/diff_view.dart';

/// 差异视图 GitHub 风格：左旧行号 / 右新行号 / 标记列 / 代码列；
/// 文件头一行「路径 + 增删条数」替代逐行 `---/+++`；没有真实增删时给说明。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Widget host(Widget child, {double height = 300, double width = 520}) =>
      MaterialApp(
        theme: buildIdeTheme(Brightness.dark),
        home: Scaffold(
          body: SizedBox(
            height: height,
            width: width,
            child: Center(child: child),
          ),
        ),
      );

  const diff =
      '--- a/lib/a.dart\n'
      '+++ b/lib/a.dart\n'
      '@@ -1,3 +1,4 @@\n'
      ' keep1\n'
      '-old2\n'
      '+new2\n'
      '+new3\n'
      ' keep4\n';

  testWidgets('文件头一行给路径与增删条数，不再逐行打印 ---/+++', (tester) async {
    await tester.pumpWidget(host(const DiffView(diff: diff)));

    // GitHub 文件头：去掉 a/ b/ 前缀的路径 + 统计。
    expect(find.text('lib/a.dart'), findsOneWidget);
    expect(find.text('+2'), findsOneWidget);
    expect(find.text('-1'), findsOneWidget);
    // 旧 meta 行不再作为独立行渲染。
    expect(find.textContaining('--- a/lib/a.dart'), findsNothing);
    expect(find.textContaining('+++ b/lib/a.dart'), findsNothing);
  });

  testWidgets('双行号列：旧侧与新侧行号都在，且带 +/- 标记', (tester) async {
    await tester.pumpWidget(host(const DiffView(diff: diff)));

    // 上下文行 keep1：旧 1 / 新 1；删除行 old2：旧 2；新增行 new2：新 2。
    // 双列渲染下同一数字可能出现多次，只断言存在。
    expect(find.text('1'), findsWidgets);
    expect(find.text('2'), findsWidgets);
    expect(find.text('4'), findsWidgets, reason: '新侧第 4 行 keep4 必须出现');
    expect(find.text('+'), findsWidgets);
    expect(find.text('-'), findsWidgets);
    // hunk 头保留为色带。
    expect(find.text('@@ -1,3 +1,4 @@'), findsOneWidget);
    // 代码内容原样。
    expect(find.text('old2'), findsOneWidget);
    expect(find.text('new3'), findsOneWidget);
  });

  testWidgets('dense 也保留双行号列（此前合成一列看不出改在哪侧）', (tester) async {
    await tester.pumpWidget(host(const DiffView(diff: diff, dense: true)));

    expect(find.text('lib/a.dart'), findsOneWidget);
    expect(find.text('old2'), findsOneWidget);
    expect(find.text('new2'), findsOneWidget);
    // 行号列成对：new2 对应新侧 2、old2 对应旧侧 2。
    expect(find.text('2'), findsWidgets);
  });

  testWidgets('只有文件头（内容与快照一致）时给明确说明而不是空白', (tester) async {
    const headerOnly = '--- a/x.md\n+++ b/x.md\n';
    await tester.pumpWidget(host(const DiffView(diff: headerOnly, dense: true)));

    expect(find.text('x.md'), findsOneWidget);
    expect(find.textContaining('没有实际增删'), findsOneWidget);
    // 没有真实增删就不该给 +N/-N。
    expect(find.text('+0'), findsNothing);
  });

  testWidgets('showFileHeader=false 不渲染文件头（审批卡等自带标题处）', (tester) async {
    await tester.pumpWidget(
      host(const DiffView(diff: diff, dense: true, showFileHeader: false)),
    );
    expect(find.text('lib/a.dart'), findsNothing);
    expect(find.text('+2'), findsNothing);
    expect(find.text('old2'), findsOneWidget);
  });

  testWidgets('hasChanges 只认真实增删行', (tester) async {
    expect(DiffView.hasChanges(diff), isTrue);
    expect(DiffView.hasChanges('--- a/x\n+++ b/x\n'), isFalse);
    expect(DiffView.hasChanges(''), isFalse);
  });
}
