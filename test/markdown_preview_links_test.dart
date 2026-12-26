import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/chat_code_block.dart';
import 'package:my_ide/ui/chat_file_links.dart';
import 'package:my_ide/ui/file_preview.dart';
import 'package:my_ide/ui/markdown_skin.dart';
import 'package:my_ide/workspace/workspace_controller.dart';

import 'support/safe_delete.dart';

/// 文件预览内本地链接/图片分流 + Markdown 样式补全回归（2026-12-18）：
/// - 相对图片经 imageDirectory 解析到源文件目录（桌面端默认 Image.file）；
/// - 预览链接分流：区内相对 .md → openFile 开标签；区外 `../` 已存在文件被
///   openFile 根 + realpath 围栏 fail-closed 拦截（不借预览外部打开绕过）；
///   http(s) 外链走系统 opener；纯锚点静默；缺失文件 SnackBar；myide-open
///   复用聊天分流（工作区根相对解析）；
/// - 样式表补 h4-h6/del/hr/表头底色，亮暗同源。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<Env> pumpPreview(
    WidgetTester tester, {
    Map<String, String> files = const {},
    String guideRel = 'guide.md',
    String? content,
  }) async {
    // 真实异步 I/O（createTemp/openFolder/compute）必须在 tester.runAsync 内：
    // testWidgets 的 fake-async 区不调度 dart:io 的 Future，直接 await 会永久挂起。
    final dir = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('md_preview_link_'),
    ))!;
    addTearDown(() {
      safeDeleteDir(dir);
    });
    files.forEach((rel, text) {
      final f = File('${dir.path}/$rel');
      f.createSync(recursive: true);
      f.writeAsStringSync(text);
    });
    final guide = File('${dir.path}/$guideRel');
    if (!guide.existsSync()) {
      guide.createSync(recursive: true);
      guide.writeAsStringSync('# Guide\n');
    }

    final ws = WorkspaceController();
    addTearDown(ws.dispose);
    await tester.runAsync(() => ws.openFolder(dir.path));

    final opened = <String>[];
    final body = content ?? guide.readAsStringSync();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildIdeTheme(Brightness.dark),
        home: ThemeScope(
          controller: ThemeController(),
          child: WorkspaceScope(
            controller: ws,
            child: Scaffold(
              body: MarkdownPreviewView(
                content: body,
                sourcePath: guide.path,
                externalOpener: (t) async {
                  opened.add(t);
                  return true;
                },
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final context = tester.element(find.byType(MarkdownPreviewView));
    return Env(
      dir: dir,
      ws: ws,
      opened: opened,
      context: context,
      guide: guide,
    );
  }

  Future<void> invokeLink(
    WidgetTester tester,
    Env env,
    String href, {
    String? sourcePath,
  }) async {
    await tester.runAsync(
      () => handlePreviewLinkTap(
        env.context,
        href,
        sourcePath: sourcePath ?? env.guide.path,
        externalOpener: (t) async {
          env.opened.add(t);
          return true;
        },
      ),
    );
    await tester.pump();
  }

  testWidgets('样式表补全 h4-6/del/hr/表头底色，亮暗 token 取值不同', (
    tester,
  ) async {
    final env = await pumpPreview(tester, content: '# H1\n');
    final sheet = appMarkdownStyleSheet(env.context, IdeColors.dark);

    expect(sheet.h4?.fontSize, 13.5);
    expect(sheet.h5?.fontSize, 13);
    expect(sheet.h6?.fontSize, 12.5);
    // 标题字重归皮肤统一管辖（trae 默认皮肤 w700），不再写死 w600。
    expect(
      sheet.h4?.fontWeight,
      MarkdownSkinTheme.of(MarkdownSkin.trae, IdeColors.dark).headingWeight,
    );
    expect(sheet.del?.decoration, TextDecoration.lineThrough);

    final hr = sheet.horizontalRuleDecoration! as BoxDecoration;
    final border = hr.border! as Border;
    expect(border.top.width, 1);
    expect(border.top.color, IdeColors.dark.borderStrong);

    final head = sheet.tableHeadCellsDecoration! as BoxDecoration;
    expect(head.color, IdeColors.dark.panelHover);
    // 亮暗两套 panelHover 必须不同，否则表头底色不随主题切换。
    expect(IdeColors.dark.panelHover != IdeColors.light.panelHover, isTrue);
  });

  testWidgets('imageDirectory 指向源文件目录并补尾部分隔符', (tester) async {
    final env = await pumpPreview(
      tester,
      guideRel: 'docs/g.md',
      content: '# x\n',
    );
    final body = tester.widget<MarkdownBody>(find.byType(MarkdownBody));
    final parent = File(env.guide.path).parent.path;
    final expected = parent.endsWith(Platform.pathSeparator)
        ? parent
        : '$parent${Platform.pathSeparator}';
    expect(body.imageDirectory, expected);
  });

  testWidgets('区内相对 md 链接 → openFile 开标签，不走外部 opener', (
    tester,
  ) async {
    final env = await pumpPreview(
      tester,
      files: {
        'docs/guide.md': '# Guide\n[other](other.md)\n',
        'docs/other.md': '# Other\n',
      },
      guideRel: 'docs/guide.md',
    );
    await invokeLink(tester, env, 'other.md');

    final expectedPath = p.normalize(
      p.join(env.dir.path, 'docs', 'other.md'),
    );
    expect(env.ws.tabs.any((t) => p.equals(t.path, expectedPath)), isTrue);
    expect(
      env.ws.activePath == null ? null : p.equals(env.ws.activePath!, expectedPath),
      isTrue,
    );
    expect(env.opened, isEmpty);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('区外 ../ 已存在文件被围栏拦截：不开标签、不外部打开', (
    tester,
  ) async {
    final env = await pumpPreview(
      tester,
      files: {'guide.md': '# G\n'},
      guideRel: 'guide.md',
    );
    final name = 'outside_${DateTime.now().microsecondsSinceEpoch}.txt';
    final outside = File('${env.dir.parent.path}/$name')
      ..writeAsStringSync('x');
    addTearDown(() {
      try {
        outside.deleteSync();
      } catch (_) {}
    });
    expect(outside.existsSync(), isTrue);

    await invokeLink(tester, env, '../$name');

    expect(env.ws.tabs.any((t) => t.path.contains(name)), isFalse);
    // 工作区作用域存在时，区外目标 fail-closed：不退化到外部打开绕过围栏。
    expect(env.opened, isEmpty);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('http 外链走系统 opener，不开文件标签', (tester) async {
    final env = await pumpPreview(tester);
    await invokeLink(tester, env, 'https://example.com/a');

    expect(env.opened, ['https://example.com/a']);
    expect(env.ws.tabs, isEmpty);
  });

  testWidgets('纯锚点 #x 静默：不打开、不报错、无找不到提示', (tester) async {
    final env = await pumpPreview(tester);
    await invokeLink(tester, env, '#section');

    expect(env.opened, isEmpty);
    expect(env.ws.tabs, isEmpty);
    expect(find.textContaining('找不到'), findsNothing);
  });

  testWidgets('相对缺失文件 → SnackBar 提示，不外部打开', (tester) async {
    final env = await pumpPreview(tester);
    await invokeLink(tester, env, 'nope.md');
    await tester.pump();

    expect(find.text('找不到文件：nope.md'), findsOneWidget);
    expect(env.opened, isEmpty);
    expect(env.ws.tabs, isEmpty);
  });

  testWidgets('myide-open 链接复用聊天分流，按工作区根打开', (tester) async {
    final env = await pumpPreview(
      tester,
      files: {'docs/other.md': '# Other\n'},
    );
    final href = 'myide-open:${Uri.encodeComponent('docs/other.md')}';
    await invokeLink(tester, env, href);

    final expectedPath = p.normalize(
      p.join(env.dir.path, 'docs', 'other.md'),
    );
    expect(env.ws.tabs.any((t) => p.equals(t.path, expectedPath)), isTrue);
    expect(env.opened, isEmpty);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}

class Env {
  Env({
    required this.dir,
    required this.ws,
    required this.opened,
    required this.context,
    required this.guide,
  });

  final Directory dir;
  final WorkspaceController ws;
  final List<String> opened;
  final BuildContext context;
  final File guide;
}
