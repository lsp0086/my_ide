import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/ide_shell.dart';

/// 连续工具活动聚合卡（用户口径「多个连续调用工具应该收起来和任务清单
/// 一样」）：收起成一条 pill，点开就地展开；单条工具活动不做二次点击门槛。
///
/// 断言口径：
/// - 收起态：只有摘要行，detail 里的内容一个都不渲染（findsNothing）；
/// - 展开态：detail 就地出现，不弹任何对话框；
/// - 单条：直显原组件（摘要行不存在，正文可见）。

Widget _host(Widget child, {double width = 360}) => MaterialApp(
  theme: buildIdeTheme(Brightness.dark),
  home: ThemeScope(
    controller: ThemeController(),
    child: Scaffold(
      body: SizedBox(
        width: width,
        child: Align(alignment: Alignment.topLeft, child: child),
      ),
    ),
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('摘要文案只列有内容的类目，顺序 命令 → 文件 → 只读活动', () {
    expect(ConversationToolActivityCard.summaryOf(commands: 3), '3 条命令');
    expect(
      ConversationToolActivityCard.summaryOf(commands: 3, files: 2),
      '3 条命令 · 2 个文件改动',
    );
    expect(
      ConversationToolActivityCard.summaryOf(
        commands: 1,
        files: 1,
        counts: {'reads': 4},
      ),
      '1 条命令 · 1 个文件改动 · 已读取 4 个文件',
    );
    expect(ConversationToolActivityCard.summaryOf(), '工具活动');
  });

  test('条目 ≥2 才收起：单条直显，不做“点开才发现只有一行”', () {
    expect(ConversationToolActivityCard.shouldCollapseForTest(), isFalse);
    expect(
      ConversationToolActivityCard.shouldCollapseForTest(commands: 1),
      isFalse,
    );
    expect(
      ConversationToolActivityCard.shouldCollapseForTest(files: 1),
      isFalse,
    );
    expect(
      ConversationToolActivityCard.shouldCollapseForTest(commands: 2),
      isTrue,
    );
    expect(
      ConversationToolActivityCard.shouldCollapseForTest(commands: 1, files: 1),
      isTrue,
    );
    // 文件改动与只读活动各算 1 个条目（它们在展开态里本就成组）。
    expect(
      ConversationToolActivityCard.shouldCollapseForTest(
        files: 1,
        counts: {'reads': 1},
      ),
      isTrue,
    );
  });

  testWidgets('收起态只露摘要行，点开就地展开 detail（无弹窗）', (tester) async {
    await tester.pumpWidget(
      _host(
        ConversationToolActivityCard(
          summary: '3 条命令 · 2 个文件改动',
          detail: const [
            Text('detail-cmd-1'),
            Text('detail-cmd-2'),
            Text('detail-file-1'),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('3 条命令 · 2 个文件改动'), findsOneWidget);
    expect(find.text('detail-cmd-1'), findsNothing);
    expect(find.byKey(const ValueKey('conversationToolActivityDetail')),
        findsNothing);

    // 点收起的 pill 行（展开后卡片变高，点卡片中心会落到 detail 里）。
    await tester.tap(find.text('3 条命令 · 2 个文件改动'));
    await tester.pumpAndSettle();

    expect(find.text('detail-cmd-1'), findsOneWidget);
    expect(find.text('detail-cmd-2'), findsOneWidget);
    expect(find.text('detail-file-1'), findsOneWidget);
    expect(find.byKey(const ValueKey('conversationToolActivityDetail')),
        findsOneWidget);
    // 就地展开，不走任何对话框。
    expect(find.byType(Dialog), findsNothing);

    // 再点收回去。
    await tester.tap(find.text('3 条命令 · 2 个文件改动'));
    await tester.pumpAndSettle();
    expect(find.text('detail-cmd-1'), findsNothing);
    expect(find.text('3 条命令 · 2 个文件改动'), findsOneWidget);
  });

  testWidgets('initiallyCollapsed=false 时首帧即展开（展开态复用同一套 chrome）',
      (tester) async {
    await tester.pumpWidget(
      _host(
        const ConversationToolActivityCard(
          summary: '2 条命令',
          detail: [Text('always-visible')],
          initiallyCollapsed: false,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('always-visible'), findsOneWidget);
    expect(find.text('2 条命令'), findsOneWidget);
  });
}
