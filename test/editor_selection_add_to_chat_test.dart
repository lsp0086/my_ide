import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ui/editor_selection_ref.dart';
import 'package:my_ide/ui/ide_shell.dart' show splitUserAttachments;

String _src(String rel) => File(rel).readAsStringSync();

void main() {
  group('选区引用 EditorSelectionRef', () {
    test('工作区内路径收敛为相对路径，行号闭区间与行数正确', () {
      final ref = EditorSelectionRef.build(
        path: '/w/lib/a.dart',
        rootPath: '/w',
        startLine: 12,
        endLine: 20,
        text: 'final a = 1;\nfinal b = 2;',
      )!;
      expect(ref.displayPath, 'lib/a.dart');
      expect(ref.insideWorkspace, isTrue);
      expect(ref.lineCount, 9);
      expect(ref.lineLabel, '第 12–20 行');
      expect(ref.locationLabel, 'lib/a.dart:12–20');
      expect(ref.previewLine, 'final a = 1;');
      expect(ref.refId, '/w/lib/a.dart:12:20');
    });

    test('区外路径保留绝对路径并标 区外', () {
      final ref = EditorSelectionRef.build(
        path: '/other/x.dart',
        rootPath: '/w',
        startLine: 3,
        endLine: 3,
        text: 'x',
      )!;
      expect(ref.displayPath, '/other/x.dart');
      expect(ref.insideWorkspace, isFalse);
      expect(ref.lineLabel, '第 3 行');
      expect(ref.locationLabel, '/other/x.dart:3');
    });

    test('空选区不产出引用；预览行跳过空行', () {
      expect(
        EditorSelectionRef.build(
          path: '/w/a.dart',
          rootPath: '/w',
          startLine: 1,
          endLine: 2,
          text: '  \n\t\n',
        ),
        isNull,
      );
      final ref = EditorSelectionRef.build(
        path: '/w/a.dart',
        rootPath: '/w',
        startLine: 1,
        endLine: 3,
        text: '\n\n  void main() {}',
      )!;
      expect(ref.previewLine, 'void main() {}');
    });

    test('进上下文的超长选区保留头尾并注明截断', () {
      final big = List.generate(1500, (i) => 'line $i').join('\n');
      final ref = EditorSelectionRef.build(
        path: '/w/a.dart',
        rootPath: '/w',
        startLine: 1,
        endLine: 1500,
        text: big,
      )!;
      final ctx = ref.contextText;
      expect(ctx.startsWith('line 0'), isTrue);
      expect(ctx.contains('中间已截断'), isTrue);
      expect(ctx.endsWith('line 1499'), isTrue);
      expect(ctx.length < big.length, isTrue);
      // 短选区原样返回。
      final small = EditorSelectionRef.build(
        path: '/w/a.dart',
        rootPath: '/w',
        startLine: 1,
        endLine: 1,
        text: 'x = 1;',
      )!;
      expect(small.contextText, 'x = 1;');
    });
  });

  group('发送时的选区上下文与历史回看', () {
    test('历史气泡能从【用户附件】块里认出「片段」行', () {
      final parsed = splitUserAttachments(
        '改一下这段\n\n【用户附件】\n'
        '- 片段：`lib/a.dart` 第 12–20 行（9 行）\n'
        '  ```\n  final a = 1;\n  ```\n'
        '- 文件：`lib/b.dart`（2 KB）\n',
      );
      expect(parsed.text, '改一下这段');
      expect(parsed.attachments, hasLength(2));
      expect(parsed.attachments.first.isSelection, isTrue);
      expect(parsed.attachments.first.name, 'a.dart');
      expect(parsed.attachments.first.rangeLabel, contains('第 12–20 行'));
      expect(parsed.attachments.last.isSelection, isFalse);
      expect(parsed.attachments.last.sizeLabel, '2 KB');
    });

    test('上下文拼装口径：片段行带文件+行号，并提示别整文件重写', () {
      final src = _src('lib/ui/ide_shell_chat_attachments.dart');
      expect(src, contains("'- 片段：`\${sel.displayPath}` \${sel.lineLabel}"));
      expect(src, contains('sel.contextText'));
      expect(src, contains('不要假设该文件其它部分，也不要整文件重写'));
    });
  });

  group('入口接线（右键菜单 + ⌘L）', () {
    test('编辑器右键菜单有「添加到对话」并走 addSelectionToChat', () {
      final menu = _src('lib/ui/code_inline_edit.dart');
      expect(menu, contains("value: 'addToChat'"));
      expect(menu, contains("'添加到对话'"));
      expect(
        menu,
        contains("if (action == 'addToChat') addSelectionToChat();"),
      );
    });

    test('编辑器暴露 currentSelectionRef 并经桥交给对话面板', () {
      final editor = _src('lib/ui/code_editor.dart');
      expect(editor, contains('EditorSelectionRef? get currentSelectionRef'));
      expect(editor, contains('EditorSelectionBridge.addToChat(ref)'));
      // 只读/大文件未展开时不出选区引用。
      expect(editor, contains('if (widget.readOnly) return null;'));
    });

    test('裸 ⌘L = 添加到对话，⇧⌘L 仍是选中当前行', () {
      final shell = _src('lib/ui/ide_shell.dart');
      expect(shell, contains('_addEditorSelectionToChat()'));
      expect(shell, contains('_editorKey.currentState?.selectCurrentLine();'));
      expect(shell, contains("'先在编辑器里选中一段代码，再按 ⌘L'"));
    });

    test('对话面板登记/注销选区消费者（面板卸载后不悬空）', () {
      final chat = _src('lib/ui/ide_shell_chat.dart');
      expect(
        chat,
        contains('EditorSelectionBridge.onAddToChat = _addSelectionToChat;'),
      );
      expect(
        chat,
        contains('EditorSelectionBridge.release(_addSelectionToChat);'),
      );
      // 去重：同文件同范围重复添加不再加一份。
      expect(chat, contains('a.dedupeKey == attachment.dedupeKey'));
    });
  });

  group('输入区 chip 条：单行紧凑 + 横向滚动', () {
    test('选区块只留 文件名:行号，宽 160，点击跳文件', () {
      final src = _src('lib/ui/ide_shell_chat_attachments.dart');
      // 不再展示选中原文首行：只显示 文件名 + 行区间。
      expect(src.contains('Text.rich('), isFalse, reason: '原文预览已去掉');
      expect(src, contains("':\${sel.startLine}'"));
      expect(src.contains('sel.name'), isTrue);
      expect(src, contains('BoxConstraints(maxWidth: 160)'));
      // 行区间与全文退到悬停提示。
      expect(src, contains('（\${sel.lineCount} 行）'));
      expect(src, contains("waitDuration: const Duration(milliseconds: 300)"));
      // 点一下落到该文件那一行；文件没了给提示，不静默失败。
      expect(src, contains('_openSelectionTarget'));
      expect(src, contains('ws.openFileAt(abs, line: sel.startLine - 1'));
      expect(src, contains('找不到文件：'));
      final ref = _src('lib/ui/editor_selection_ref.dart');
      expect(ref, contains('String get name'));
    });

    test('附件区改为横向滚动条，竖向滚轮转横向、可按住拖', () {
      final src = _src('lib/ui/ide_shell_chat_attachments.dart');
      expect(src, contains('class _ComposerChipStrip'));
      expect(src, contains('scrollDirection: Axis.horizontal'));
      expect(src, contains('onPointerSignal'));
      expect(src, contains('onHorizontalDragUpdate'));
      expect(src, contains('ClampingScrollPhysics'));
      // 常显细滚动条：一行 chip 放不下时用户要能看出来还能横着滚。
      expect(src, contains('thumbVisibility: true'));
      // 调用点不再用 Wrap + 120px 限高。
      final build = _src('lib/ui/ide_shell_chat_build.dart');
      expect(build, contains('_ComposerChipStrip('));
      expect(build.contains('maxHeight: 120'), isFalse);
    });
  });
}
