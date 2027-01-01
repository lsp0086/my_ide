import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/ui/ide_shell.dart';

/// 对话流底部「已更改 xxx」行的 Trae 式只读 diff：
/// 点行原地展开该文件 unified diff，再点收起；diff 由
/// CheckpointStore.lineDiff 现算，不落进会话 JSON。
String _readLib(String relPath) {
  final base = File('lib/$relPath');
  var out = base.readAsStringSync();
  final stem = relPath.split('/').last.replaceAll('.dart', '');
  final parts = base.parent.listSync().whereType<File>().where((f) {
    final name = f.uri.pathSegments.last;
    return name.startsWith('${stem}_') && name.endsWith('.dart');
  }).toList()..sort((a, b) => a.path.compareTo(b.path));
  for (final f in parts) {
    out += f.readAsStringSync();
  }
  return out;
}

Widget _host(Widget child) => MaterialApp(
  theme: buildIdeTheme(Brightness.dark),
  home: Scaffold(body: SelectionArea(child: child)),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('已更改行 = 只读 diff 入口', () {
    test('底部行仍按用户口径逐条「已更改 xxx」，且不再自绘裸 Text', () {
      final ui = _readLib('ui/ide_shell.dart');
      expect(ui, contains('class ChangedFilesFooter'));
      expect(ui, contains("'已更改 \$path'"));
      // 旧的纯文字 footer 已迁出：不再有内联 _changedFilesFooter 方法。
      expect(ui.contains('Widget _changedFilesFooter('), isFalse);
      expect(
        _readLib('ui/ide_shell_chat_streaming.dart'),
        contains('ChangedFilesFooter(paths: changedFiles)'),
      );
    });

    test('展开态交给 DiffView 只读渲染：不给回退气泡/勾选回退', () {
      final src = File(
        'lib/ui/ide_shell_chat_changed_diff.dart',
      ).readAsStringSync();
      expect(src, contains('DiffView(diff: diff, dense: true)'));
      expect(
        src.contains('showRevertBubble:'),
        isFalse,
        reason: '对话流内联 diff 必须只读，不能带回退气泡',
      );
      expect(src.contains('onRevertHunk:'), isFalse);
      expect(
        src,
        contains('maxHeight: 240'),
        reason: '内联面板高度封顶，长 diff 不把对话流顶长',
      );
      // diff 不落盘：数据源是 CheckpointStore 现算；用 lineDiffForTurn 而不是
      // lineDiff——轮末 ai-edit 节点对末步已写文件是零差异，直接用 lineDiff
      // 只剩两行文件头（"说改了却看不到内容"）。
      expect(src, contains('store.lineDiffForTurn(versionId, path)'));
    });

    testWidgets('点一行展开再点收起，无版本库时给明确提示', (tester) async {
      await tester.pumpWidget(
        _host(ChangedFilesFooter(paths: const ['lib/a.dart', 'lib/b.dart'])),
      );
      expect(find.textContaining('已更改 lib/a.dart'), findsOneWidget);
      expect(find.textContaining('已更改 lib/b.dart'), findsOneWidget);

      await tester.tap(find.textContaining('已更改 lib/a.dart'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('当前环境没有版本库'),
        findsOneWidget,
        reason: '无 CheckpointScope 时不得静默无反应',
      );

      await tester.tap(find.textContaining('已更改 lib/a.dart'));
      await tester.pumpAndSettle();
      expect(find.textContaining('当前环境没有版本库'), findsNothing);
    });

    testWidgets('超过 4 条折成「另有 N 个」，最新一条仍在最下方', (tester) async {
      await tester.pumpWidget(
        _host(
          ChangedFilesFooter(
            paths: const [
              'lib/1.dart',
              'lib/2.dart',
              'lib/3.dart',
              'lib/4.dart',
              'lib/5.dart',
            ],
          ),
        ),
      );
      expect(find.textContaining('另有 1 个文件已更改'), findsOneWidget);
      expect(find.textContaining('已更改 lib/1.dart'), findsNothing);
      expect(find.textContaining('已更改 lib/5.dart'), findsOneWidget);
    });
  });
}
