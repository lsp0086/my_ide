import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/code_editor.dart';
import 'package:my_ide/ui/file_preview.dart';
import 'package:my_ide/workspace/workspace_controller.dart';

import 'support/safe_delete.dart';

/// FileKind.unsupported 预览补口回归（2026-12-19）：
/// - 真二进制（NUL 占比高，looksLikeTextFile=false）不再是死路：显示文件名/
///   大小/扩展名 + 「在系统应用中打开」按钮，点击调注入 opener 并给成功反馈；
/// - 未知扩展名但内容是可解码文本：仍由 _SmartUnsupportedPreview 兜底进
///   CodeEditorPane，不显示外部打开按钮（文本通道优先）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Widget host(Widget child) => MaterialApp(
    theme: buildIdeTheme(Brightness.dark),
    home: ThemeScope(
      controller: ThemeController(),
      child: Scaffold(body: child),
    ),
  );

  Future<void> pumpUntil(
    WidgetTester tester,
    bool Function() condition, {
    int maxMs = 10000,
  }) async {
    var waited = 0;
    while (waited < maxMs) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      waited += 50;
      await tester.pump();
      if (condition()) return;
    }
    fail('pumpUntil 条件超时未满足');
  }

  late Directory dir;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('unsupported_preview_test_');
  });
  tearDown(() => safeDeleteDir(dir));

  testWidgets('二进制：显示大小/类型 + 外部打开按钮，点击调 opener 并反馈', (
    tester,
  ) async {
    final bin = File('${dir.path}/data.bin');
    bin.writeAsBytesSync(List<int>.filled(64, 0));
    String? openedPath;
    var openerCalls = 0;

    await tester.pumpWidget(
      host(
        FilePreviewPane(
          tab: OpenEditorTab(
            path: bin.path,
            name: 'data.bin',
            kind: FileKind.unsupported,
          ),
          externalOpener: (path) async {
            openerCalls++;
            openedPath = path;
            return true;
          },
        ),
      ),
    );
    await tester.pump();

    expect(find.text('暂不支持预览'), findsOneWidget);
    expect(find.textContaining('大小 64 B'), findsOneWidget);
    expect(find.textContaining('类型 .bin'), findsOneWidget);
    expect(find.text('在系统应用中打开'), findsOneWidget);

    await tester.tap(find.text('在系统应用中打开'));
    await tester.pump();
    expect(openerCalls, 1);
    expect(openedPath, bin.path);

    // 成功反馈 SnackBar（opener 返回 true）。
    await pumpUntil(
      tester,
      () => find.text('已交由系统应用打开').evaluate().isNotEmpty,
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('未知扩展名但内容是文本：兜底进代码编辑器，无外部按钮', (
    tester,
  ) async {
    final txt = File('${dir.path}/notes.unknownext');
    txt.writeAsStringSync('hello plain text body\n');
    final key = GlobalKey<CodeEditorPaneState>();

    await tester.pumpWidget(
      host(
        FilePreviewPane(
          tab: OpenEditorTab(
            path: txt.path,
            name: 'notes.unknownext',
            kind: FileKind.unsupported,
          ),
          editorKey: key,
        ),
      ),
    );
    await pumpUntil(
      tester,
      () => key.currentState?.currentText.contains('hello plain text body') ?? false,
    );

    expect(find.byType(CodeEditorPane), findsOneWidget);
    expect(find.text('暂不支持预览'), findsNothing);
    expect(find.text('在系统应用中打开'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}
