import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/diagnostics/diagnostics_store.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/problems_panel.dart';
import 'package:my_ide/workspace/workspace_controller.dart';

/// C1 回归：Problems 过滤行（错误/警告/信息/提示 4 chip + 旧 Spacer）在
/// 240px 最窄侧栏（_minExplorer）下曾确定性 RenderFlex 横向溢出。改为
/// 横向滚动后，窄宽不溢出、4 个过滤开关仍全部在树且可点。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('240 窄侧栏过滤行不溢出，4 个严重级 chip 可见', (tester) async {
    final diagnostics = DiagnosticsStore();
    final workspace = WorkspaceController();
    addTearDown(workspace.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildIdeTheme(Brightness.dark),
        home: ThemeScope(
          controller: ThemeController(),
          child: WorkspaceScope(
            controller: workspace,
            child: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: 240,
                  child: ProblemsPanel(
                    diagnostics: diagnostics,
                    workspace: workspace,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 布局期溢出/依赖异常会被 takeException 捕获；为空即无 RenderFlex overflow。
    expect(tester.takeException(), isNull);
    // 精确匹配 chip 文案（头部摘要“问题 · 0 错误 · 0 警告”也含错误/警告，
    // 不能用 textContaining 子串匹配）。
    expect(find.text('错误 0'), findsOneWidget);
    expect(find.text('警告 0'), findsOneWidget);
    expect(find.text('信息 0'), findsOneWidget);
    expect(find.text('提示 0'), findsOneWidget);
    // 过滤行横向滚动（窄屏可滑动查看全部开关）。
    expect(
      find.descendant(
        of: find.byType(ProblemsPanel),
        matching: find.byType(SingleChildScrollView),
      ),
      findsWidgets,
    );
  });
}
