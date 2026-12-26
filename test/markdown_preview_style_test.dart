import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/chat_code_block.dart';
import 'package:my_ide/ui/file_preview.dart';

/// Markdown 只读预览排版档位（紧凑 / 标准 / 阅读）回归：
/// - standard 与历史固定样式逐值一致，compact/reading 单调收紧/放宽；
/// - MarkdownPreviewView 阅读档给内容限宽 760 居中，紧凑/标准满宽。
///
/// 头部排版菜单（MarkdownStyleMenuButton）的预览态显隐与编辑/预览保活流程，
/// 由 markdown_preview_toggle_test.dart / document_preview_enhancements_test.dart
/// 覆盖（它们进入预览时该按钮已随头部构建，冒烟通过）。这里不驱动 PopupMenu
/// 弹出路由：showMenu 的 modal 路由在 fake-async + runAsync 环境会让
/// flutter_tester 空闲挂起；也不在本文件混用「直接泵 MarkdownPreviewView」
/// 与「泵完整 FilePreviewPane + CodeEditorPane」两种泵法（selectable 预览与
/// 编辑器同进程混用会在切换用例时残留资源导致 runner 不退出）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Widget host(Widget child) => MaterialApp(
    theme: buildIdeTheme(Brightness.dark),
    home: ThemeScope(
      controller: ThemeController(),
      child: Scaffold(body: child),
    ),
  );

  testWidgets('三档度量：standard=历史值，compact 更密、reading 更松', (
    tester,
  ) async {
    late BuildContext ctx;
    await tester.pumpWidget(
      host(
        Builder(
          builder: (context) {
            ctx = context;
            return const SizedBox();
          },
        ),
      ),
    );

    final std = appMarkdownStyleSheet(ctx, IdeColors.dark);
    final compact = appMarkdownStyleSheet(
      ctx,
      IdeColors.dark,
      preset: MarkdownPreviewStyle.compact,
    );
    final reading = appMarkdownStyleSheet(
      ctx,
      IdeColors.dark,
      preset: MarkdownPreviewStyle.reading,
    );

    // standard 必须与参数化前的固定值完全一致（聊天 + 旧预览零回归）。
    expect(std.p?.fontSize, 13);
    expect(std.p?.height, 1.45);
    expect(std.h4?.fontSize, 13.5);
    expect(std.h5?.fontSize, 13);
    expect(std.h6?.fontSize, 12.5);
    expect(std.blockSpacing, 8);
    expect(std.listIndent, 24);
    expect(std.tableCellsPadding, const EdgeInsets.fromLTRB(12, 8, 12, 8));
    expect(std.tableHeadCellsPadding, const EdgeInsets.fromLTRB(12, 8, 12, 8));
    // 围栏代码块自 2026-12 起由 ChatCodeBlock 自带卡身/内边距接管，
    // 样式表把 markdown 默认 codeblock 内边距归零（否则卡内双份留白）。
    expect(std.codeblockPadding, EdgeInsets.zero);
    expect(std.blockquotePadding, const EdgeInsets.fromLTRB(10, 6, 8, 6));

    // 紧凑：字号/段距/缩进/单元格纵向内边距全面收紧。
    expect(compact.p?.fontSize, 12.5);
    expect(compact.blockSpacing, lessThan(std.blockSpacing!));
    expect(compact.listIndent, lessThan(std.listIndent!));
    expect(
      compact.tableCellsPadding!.vertical,
      lessThan(std.tableCellsPadding!.vertical),
    );
    expect(compact.code!.fontSize, lessThan(std.code!.fontSize!));

    // 阅读：字号/行距/段距/缩进放宽，长文更舒适。
    expect(reading.p?.fontSize, 14.5);
    expect(reading.p?.height, 1.7);
    expect(reading.h1?.fontSize, 22);
    expect(reading.blockSpacing, greaterThan(std.blockSpacing!));
    expect(reading.listIndent, greaterThan(std.listIndent!));
    expect(
      reading.tableCellsPadding!.vertical,
      greaterThan(std.tableCellsPadding!.vertical),
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('MarkdownPreviewView：阅读档限宽 760，紧凑/标准满宽', (
    tester,
  ) async {
    Widget view(MarkdownPreviewStyle preset) => host(
      MarkdownPreviewView(
        content: '# 标题\n\n正文内容\n\n- one\n- two\n',
        preset: preset,
      ),
    );

    // 阅读档：Center + ConstrainedBox(maxWidth 760) 限宽居中。
    await tester.pumpWidget(view(MarkdownPreviewStyle.reading));
    await tester.pump();
    expect(find.byType(MarkdownBody), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (w) => w is ConstrainedBox && w.constraints.maxWidth == 760,
      ),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();

    // 紧凑档：满宽，不套阅读限宽。
    await tester.pumpWidget(view(MarkdownPreviewStyle.compact));
    await tester.pump();
    expect(find.byType(MarkdownBody), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (w) => w is ConstrainedBox && w.constraints.maxWidth == 760,
      ),
      findsNothing,
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();

    // 标准档：同样无限宽（与历史预览一致）。
    await tester.pumpWidget(view(MarkdownPreviewStyle.standard));
    await tester.pump();
    expect(find.byType(MarkdownBody), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (w) => w is ConstrainedBox && w.constraints.maxWidth == 760,
      ),
      findsNothing,
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}
