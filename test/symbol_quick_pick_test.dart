import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/lsp/lsp_client.dart';
import 'package:my_ide/lsp/symbol_index.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/ui/symbol_quick_pick.dart';
import 'package:path/path.dart' as p;

/// 「转到符号」对话框的交互回归：输入过滤、↑↓ 选择、Enter 返回位置、
/// Esc 关闭。索引层用真实临时项目喂数据。
void main() {
  late Directory temp;
  late String modelFile;

  setUpAll(() async {
    temp = await Directory.systemTemp.createTemp('my_ide_symbol_pick_');
    modelFile = p.join(temp.path, 'model.dart');
    await File(modelFile).writeAsString('''
class SessionStore {}
class SettingsStore {}
''');
    await File(p.join(temp.path, 'main.dart')).writeAsString('''
import 'model.dart';

void boot() {
  final SessionStore s = SessionStore();
  s.hashCode;
}
''');
    await SymbolIndex.instance.bindProject(temp.path);
  });

  tearDownAll(() async {
    await SymbolIndex.instance.bindProject(null);
    await temp.delete(recursive: true);
  });

  /// 挂载一个宿主页面并点开对话框，返回值写入 [sink]。
  Future<void> open(WidgetTester tester, List<LspLocation?> sink) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildIdeTheme(Brightness.light),
        home: Builder(
          builder: (ctx) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () async {
                  final picked = await showSymbolQuickPick(
                    ctx,
                    rootPath: temp.path,
                  );
                  sink.add(picked);
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  testWidgets('打开后列出全部符号，输入前缀过滤', (tester) async {
    await open(tester, []);
    expect(find.text('SessionStore'), findsWidgets);
    expect(find.text('SettingsStore'), findsWidgets);

    await tester.enterText(find.byType(TextField), 'Sett');
    await tester.pumpAndSettle();
    expect(find.text('SessionStore'), findsNothing);
    expect(find.text('SettingsStore'), findsWidgets);
  });

  testWidgets('Enter 返回选中符号的位置', (tester) async {
    final sink = <LspLocation?>[];
    await open(tester, sink);
    await tester.enterText(find.byType(TextField), 'SessionStore');
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(sink, hasLength(1));
    expect(sink.single, isNotNull);
    expect(p.equals(sink.single!.filePath, modelFile), isTrue);
  });

  testWidgets('Esc 关闭且不返回位置', (tester) async {
    final sink = <LspLocation?>[];
    await open(tester, sink);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    expect(sink.single, isNull);
  });

  testWidgets('无匹配时展示空态文案', (tester) async {
    await open(tester, []);
    await tester.enterText(find.byType(TextField), 'zzz_not_exist');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的符号'), findsOneWidget);
  });

  testWidgets('页脚展示结果计数', (tester) async {
    await open(tester, []);
    expect(find.textContaining('个结果'), findsOneWidget);
  });
}
