import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/file_preview.dart';

/// 回归：Markdown 预览必须支持**跨块**选择，复制内容与视觉选区一致。
///
/// 缺陷态：`MarkdownBody(selectable: true)` 把标题/段落/列表/代码块各自渲染成
/// 独立 SelectableText，彼此不共享选区。用户从段落拖到代码块时只有起点那块
/// 被选中，粘出来"不是所选的那一片"（用户实测的"直接复制错位"）。
/// 修法：`selectable: false` + 外层 SelectionArea 统一管选区，代码块在
/// SelectionArea 内退化成普通 Text（否则拖选进代码块会被它自己的选区截断）。
void main() {
  testWidgets('预览用 SelectionArea 管选区，MarkdownBody 不再各块独立可选', (
    tester,
  ) async {
    const data = '''
# 标题

第一段中文，包含 **粗体** 与 `行内码`。

- 列表项一
- 列表项二

```dart
final x = 1;
```
''';
    await tester.pumpWidget(
      MaterialApp(
        theme: buildIdeTheme(Brightness.dark),
        home: ThemeScope(
          controller: ThemeController(),
          child: Scaffold(
            body: MarkdownPreviewView(content: data, sourcePath: '/tmp/a.md'),
          ),
        ),
      ),
    );
    await tester.pump();

    // 1) 跨块选择容器存在（且包住全部正文）。
    final areas = find.byType(SelectionArea);
    expect(areas, findsOneWidget);
    expect(
      find.descendant(of: areas, matching: find.byType(Column)),
      findsWidgets,
      reason: 'SelectionArea 必须包住正文列，否则跨块选择不成立',
    );

    // 2) MarkdownBody 不再自己开可选性（否则每块一个独立 SelectableText）。
    final body = tester.widget<MarkdownBody>(find.byType(MarkdownBody));
    expect(body.selectable, isFalse);

    // 3) 预览里不应再有自带选区的 SelectableText（含代码块），
    //    全部交给 SelectionArea 才能连续拖选。
    expect(
      find.byType(SelectableText, skipOffstage: false),
      findsNothing,
      reason: 'SelectionArea 内嵌 SelectableText 会截断跨块拖选',
    );
  });
}
