import 'dart:io';

import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/code_editor.dart';
import 'package:my_ide/ui/file_preview.dart';
import 'package:my_ide/workspace/workspace_controller.dart';

import 'support/safe_delete.dart';

/// Markdown 文件「编辑 / 预览」切换回归（任务清单 2026-12-18 缺口）：
/// - .md 默认仍是代码编辑器，头部出现编辑/预览切换；非 md 文本无此切换；
/// - 切预览渲染 MarkdownBody（复用聊天代码块构建器），内容取编辑器实时文本
///   （含未保存改动，而非重新读盘）；
/// - IndexedStack 保活 CodeEditorPane：预览⇄编辑不销毁重建，GlobalKey 的
///   State 同一实例，未保存文本保留。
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
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      waited += 50;
      await tester.pump();
      if (condition()) return;
    }
    fail('pumpUntil 条件超时未满足');
  }

  late Directory dir;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('md_preview_test_');
  });
  tearDown(() => safeDeleteDir(dir));

  test('isMarkdownFilePath 覆盖 md/markdown、大小写与伪装后缀', () {
    expect(isMarkdownFilePath('a.md'), isTrue);
    expect(isMarkdownFilePath('A.MD'), isTrue);
    expect(isMarkdownFilePath('x.markdown'), isTrue);
    expect(isMarkdownFilePath('x.Markdown'), isTrue);
    expect(isMarkdownFilePath('x.txt'), isFalse);
    expect(isMarkdownFilePath('x.dart'), isFalse);
    expect(isMarkdownFilePath('x.md.txt'), isFalse);
    expect(isMarkdownFilePath('xmarkdown'), isFalse);
  });

  testWidgets('md 默认编辑态：编辑器 + 切换头，未进预览无渲染内容', (
    tester,
  ) async {
    final md = File('${dir.path}/notes.md');
    md.writeAsStringSync('# 标题\n\n正文内容\n');
    final key = GlobalKey<CodeEditorPaneState>();

    await tester.pumpWidget(
      host(
        FilePreviewPane(
          tab: OpenEditorTab(
            path: md.path,
            name: 'notes.md',
            kind: FileKind.text,
          ),
          editorKey: key,
        ),
      ),
    );
    await pumpUntil(
      tester,
      () => key.currentState?.currentText.contains('正文内容') ?? false,
    );

    expect(find.byType(MarkdownEditorPane), findsOneWidget);
    expect(find.byType(CodeEditorPane), findsOneWidget);
    expect(find.text('Markdown'), findsOneWidget);
    expect(find.text('预览'), findsOneWidget);
    // 尚未切到预览：预览 child 为空 data，没有代码块/复制入口。
    expect(find.byTooltip('复制代码'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('切预览渲染实时内容，切回编辑保活同一 State 与未保存文本', (
    tester,
  ) async {
    final md = File('${dir.path}/doc.md');
    md.writeAsStringSync(
      '# Hello\n\n- one\n- two\n\n```dart\nvoid main() {}\n```\n',
    );
    final key = GlobalKey<CodeEditorPaneState>();

    final oldPhysical = tester.view.physicalSize;
    final oldRatio = tester.view.devicePixelRatio;
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.physicalSize = oldPhysical;
      tester.view.devicePixelRatio = oldRatio;
    });

    await tester.pumpWidget(
      host(
        FilePreviewPane(
          tab: OpenEditorTab(
            path: md.path,
            name: 'doc.md',
            kind: FileKind.text,
          ),
          editorKey: key,
        ),
      ),
    );
    await pumpUntil(
      tester,
      () => key.currentState?.currentText.contains('void main') ?? false,
    );

    final stateBefore = key.currentState;
    expect(stateBefore, isNotNull);

    // 制造未保存改动（磁盘仍是旧内容 # Hello）：预览必须抓控制器实时文本。
    key.currentState!.controllerForTest.text =
        '# 改过的标题\n\n未保存内容 XYZ\n\n```dart\nvoid main() {}\n```\n';
    await tester.pump();

    // 进入预览。
    await tester.tap(find.text('预览'));
    await tester.pump();
    await pumpUntil(
      tester,
      () => find.text('改过的标题').evaluate().isNotEmpty,
    );

    // 预览渲染：MarkdownBody + 聊天同款代码块构建器（语言标签/复制钮）。
    expect(find.byType(MarkdownBody), findsOneWidget);
    expect(find.byTooltip('复制代码'), findsOneWidget);
    // 实时未保存内容上屏（磁盘旧内容是 Hello，证明读的是编辑器而非读盘）。
    expect(find.text('改过的标题'), findsOneWidget);
    // 编辑器被 IndexedStack 保活：预览态它 offstage（默认 finder 跳过隐藏
    // 子树），但 element/State 仍在树中未销毁，GlobalKey currentState 同一实例。
    expect(
      find.byType(CodeEditorPane, skipOffstage: false),
      findsOneWidget,
    );
    expect(key.currentState, isNotNull);
    expect(identical(key.currentState, stateBefore), isTrue);

    // 切回编辑：同一 State，未保存文本仍在。
    await tester.tap(find.text('Markdown'));
    await tester.pump();
    expect(find.byType(CodeEditorPane), findsOneWidget);
    expect(identical(key.currentState, stateBefore), isTrue);
    expect(key.currentState!.currentText, contains('未保存内容 XYZ'));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('预览模式芯片有按钮/选中语义，聚焦后 Enter 可切换', (
    tester,
  ) async {
    final md = File('${dir.path}/a11y.md');
    md.writeAsStringSync('# A11y 标题\n');
    final key = GlobalKey<CodeEditorPaneState>();

    await tester.pumpWidget(
      host(
        FilePreviewPane(
          tab: OpenEditorTab(
            path: md.path,
            name: 'a11y.md',
            kind: FileKind.text,
          ),
          editorKey: key,
        ),
      ),
    );
    await pumpUntil(
      tester,
      () => key.currentState?.currentText.contains('A11y') ?? false,
    );

    final editText = find.text('Markdown');
    final previewText = find.text('预览');
    expect(editText, findsOneWidget);
    expect(previewText, findsOneWidget);

    Finder chipSemantics(String label) => find
        .ancestor(
          of: find.text(label),
          matching: find.byWidgetPredicate(
            (w) => w is Semantics && w.properties.button == true,
          ),
        )
        .first;

    final editNode = tester.getSemantics(chipSemantics('Markdown'));
    expect(editNode.flagsCollection.isButton, isTrue);
    expect(editNode.flagsCollection.isSelected, Tristate.isTrue);

    final detectorFinder = find
        .ancestor(
          of: previewText,
          matching: find.byType(FocusableActionDetector),
        )
        .first;
    final detector = tester.widget<FocusableActionDetector>(detectorFinder);
    detector.focusNode?.requestFocus();
    await tester.pump();
    expect(detector.focusNode?.hasFocus, isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await pumpUntil(
      tester,
      () => find.byType(MarkdownBody).evaluate().isNotEmpty,
    );
    expect(find.byType(MarkdownBody), findsOneWidget);

    final previewNode = tester.getSemantics(chipSemantics('预览'));
    expect(previewNode.flagsCollection.isButton, isTrue);
    expect(previewNode.flagsCollection.isSelected, Tristate.isTrue);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('非 md 文本不出现 Markdown 切换，直接是编辑器', (tester) async {
    final txt = File('${dir.path}/a.txt');
    txt.writeAsStringSync('plain text body\n');
    final key = GlobalKey<CodeEditorPaneState>();

    await tester.pumpWidget(
      host(
        FilePreviewPane(
          tab: OpenEditorTab(
            path: txt.path,
            name: 'a.txt',
            kind: FileKind.text,
          ),
          editorKey: key,
        ),
      ),
    );
    await pumpUntil(
      tester,
      () => key.currentState?.currentText.contains('plain text body') ?? false,
    );

    expect(find.byType(MarkdownEditorPane), findsNothing);
    expect(find.byType(MarkdownPreviewView), findsNothing);
    expect(find.byType(MarkdownBody), findsNothing);
    expect(find.byType(CodeEditorPane), findsOneWidget);
    expect(find.text('预览'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}
