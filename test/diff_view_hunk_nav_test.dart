import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/ui/diff_view.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Widget host(Widget child, {double height = 300}) => MaterialApp(
    theme: buildIdeTheme(Brightness.dark),
    home: Scaffold(
      body: SizedBox(height: height, child: Center(child: child)),
    ),
  );

  // 两个变更块之间夹 40 行上下文：内容超出 300px 视口，跳转有真实滚动。
  String buildDiff() {
    final ctx = List.generate(40, (i) => ' ctx line $i').join('\n');
    return '''--- a/f.dart
+++ b/f.dart
@@ -1,3 +1,3 @@
 ctx head
-OLD1
+NEW1
$ctx
@@ -50,3 +50,3 @@
 ctx tail
-OLD2
+NEW2
''';
  }

  testWidgets('变更块 <2 不渲染导航徽标', (tester) async {
    const single = '''--- a/f.dart
+++ b/f.dart
@@ -1,2 +1,2 @@
-a
+b
''';
    await tester.pumpWidget(host(const DiffView(diff: single)));
    expect(find.byTooltip('下一处变更'), findsNothing);
    expect(find.text('1/1'), findsNothing);
  });

  testWidgets('导航徽标循环跳转变更块并滚动定位', (tester) async {
    await tester.pumpWidget(
      host(DiffView(diff: buildDiff(), showHunkNav: true)),
    );

    expect(find.text('1/2'), findsOneWidget);
    expect(find.byTooltip('上一处变更'), findsOneWidget);

    // 下一处：1/2 → 2/2，列表滚动量增加。
    await tester.tap(find.byTooltip('下一处变更'));
    await tester.pump();
    await tester.pumpAndSettle();
    expect(find.text('2/2'), findsOneWidget);
    // 外层 ListView 的 Scrollable（SelectableText 行内也有，取树序首个）。
    final scrollable = tester.state<ScrollableState>(
      find
          .descendant(
            of: find.byType(DiffView),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    expect(scrollable.position.pixels, greaterThan(0));

    // 再下一处：循环回 1/2。
    await tester.tap(find.byTooltip('下一处变更'));
    await tester.pump();
    await tester.pumpAndSettle();
    expect(find.text('1/2'), findsOneWidget);

    // 上一处：循环到 2/2（末块）。
    await tester.tap(find.byTooltip('上一处变更'));
    await tester.pump();
    await tester.pumpAndSettle();
    expect(find.text('2/2'), findsOneWidget);
  });

  testWidgets('showHunkNav 缺省关闭：审批卡等窄容器不受影响', (tester) async {
    await tester.pumpWidget(host(DiffView(diff: buildDiff())));
    expect(find.byTooltip('下一处变更'), findsNothing);
    expect(find.text('1/2'), findsNothing);
  });
}