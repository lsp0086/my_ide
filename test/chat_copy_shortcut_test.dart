import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ui/ide_shell.dart';

/// 对话流「右键复制 ↔ ⌘C/Ctrl+C 同一件事」：
///  - 快捷键与右键菜单「复制」都走 [copyChatSelectionOf]，复制的是同一段选区；
///  - 没有选区时不复制（按键可以留给别的控件）；
///  - ⌘C 绑定只在对话列表子树内生效，不截输入框的复制；
///  - 菜单文案直接标出快捷键。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('selectAll 后 copyChatSelectionOf 把整列选区写进剪贴板', (tester) async {
    final key = GlobalKey<SelectionAreaState>();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SelectionArea(
            key: key,
            child: const Column(
              children: [Text('第一条消息正文'), Text('第二条消息正文')],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final messenger = tester.binding.defaultBinaryMessenger;
    final copies = <String>[];
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        final args = call.arguments;
        if (args is Map) copies.add('${args['text']}');
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );

    // 没有选区：快捷键不动作，也不污染剪贴板。
    expect(copyChatSelectionOf(key), isFalse);
    expect(copies, isEmpty);

    // 程序化全选（等价于用户拖选整列），再走同一个复制入口。
    chatSelectionRegionOf(key)!.selectAll(SelectionChangedCause.keyboard);
    await tester.pump();
    expect(chatSelectionIsNotEmpty(chatSelectionRegionOf(key)!), isTrue);
    expect(copyChatSelectionOf(key), isTrue);
    await tester.pump();

    expect(copies, isNotEmpty);
    expect(copies.last, contains('第一条消息正文'));
    expect(copies.last, contains('第二条消息正文'));
  });

  test('快捷键与右键共用同一复制入口，菜单标注 ⌘C/Ctrl+C', () {
    final src = File('lib/ui/ide_shell_chat_build.dart').readAsStringSync();
    expect(
      src,
      contains("const SingleActivator(LogicalKeyboardKey.keyC, meta: true)"),
      reason: '对话流要有 ⌘C 绑定',
    );
    expect(
      src,
      contains("const SingleActivator(LogicalKeyboardKey.keyC, control: true)"),
      reason: 'Windows/Linux 要有 Ctrl+C 绑定',
    );
    expect(
      src,
      contains('child: selectionArea,'),
      reason: '快捷键必须只包住对话列表，不能连输入框一起包（否则会截走输入框的复制）',
    );
    expect(
      src,
      contains('contextMenuBuilder: _chatSelectionContextMenu'),
      reason: '对话流右键菜单要自定义，才能标出快捷键',
    );
    expect(src, contains("'复制  ⌘C'"), reason: '右键「复制」要标 ⌘C');
    expect(src, contains("'全选  ⌘A'"), reason: '右键「全选」要标 ⌘A');
    expect(
      src,
      contains('copyChatSelectionOf(_chatSelectionKey)'),
      reason: '快捷键必须复用右键菜单那条复制入口',
    );
  });

  test('单块文字（无外层选区）的右键菜单同样标注快捷键', () {
    final blocks = File('lib/ui/ide_shell_chat_blocks.dart').readAsStringSync();
    expect(blocks, contains("isMac ? '复制  ⌘C' : '复制  Ctrl+C'"));
    expect(blocks, contains("isMac ? '全选  ⌘A' : '全选  Ctrl+A'"));
    expect(blocks, contains("Platform.isMacOS"));
  });
}
