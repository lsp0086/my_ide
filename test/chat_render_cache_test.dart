// 聊天渲染缓存与浏览器控制台回归：聊天文件链接化结果缓存（同文本二次一致、
// 不存在文件不链）、Markdown 样式表按 IdeColors 实例缓存、控制台清空快照/撤销往返
// 保留 seq。行为可测项走真实断言与 widget 测试。按功能域从自检回归集归位（原 D1/D3/E4）。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/browser/browser_console.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/ui/chat_code_block.dart';
import 'package:my_ide/ui/chat_file_links.dart';

void main() {
  group('linkify 结果缓存（行为）', () {
    test('生产路径生成链接且同文本二次走缓存输出一致', () async {
      final root = await Directory.systemTemp.createTemp('linkify-');
      addTearDown(() async {
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      });
      await Directory('${root.path}/lib').create(recursive: true);
      await File('${root.path}/lib/a.dart').writeAsString('void main(){}');
      final text = 'see lib/a.dart please';
      final r1 = linkifyChatFileRefs(text, rootPath: root.path);
      expect(r1, contains('myide-open:'), reason: '存在的文件应成链接');
      final r2 = linkifyChatFileRefs(text, rootPath: root.path);
      expect(r2, r1, reason: '同文本二次走结果缓存，输出一致');
      // 不存在的文件不成链接（exists 判定仍生效）。
      final r3 = linkifyChatFileRefs('see lib/nope.dart', rootPath: root.path);
      expect(r3, isNot(contains('myide-open:')));
    });
  });

  group('Markdown 样式表缓存（widget）', () {
    testWidgets('appMarkdownStyleSheet 同 IdeColors 实例二次取同实例', (tester) async {
      BuildContext? ctx;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildIdeTheme(Brightness.dark),
          home: Builder(builder: (c) {
            ctx = c;
            return const SizedBox.shrink();
          }),
        ),
      );
      await tester.pump();
      final colors = IdeColors.of(ctx!);
      final s1 = appMarkdownStyleSheet(ctx!, colors);
      final s2 = appMarkdownStyleSheet(ctx!, colors);
      expect(identical(s1, s2), isTrue, reason: '同 IdeColors 实例命中缓存');
    });
  });

  group('控制台清空撤销（行为）', () {
    test('clearAndSnapshot + restoreAll 往返，seq 原样保留', () {
      final store = BrowserConsoleStore();
      store
        ..pushText('log', 'msg1')
        ..pushText('error', 'msg2')
        ..pushText('log', 'msg3');
      expect(store.entries.length, 3);
      final snap = store.clearAndSnapshot();
      expect(snap.length, 3);
      expect(store.entries, isEmpty, reason: '清空后为空');
      store.restoreAll(snap);
      expect(store.entries.length, 3, reason: '撤销回填');
      expect(
        store.entries.map((e) => e.seq).toList(),
        snap.map((e) => e.seq).toList(),
        reason: 'seq 原样保留（tail/entriesFromSeq 口径不乱）',
      );
      expect(
        store.entries.map((e) => e.message).toList(),
        snap.map((e) => e.message).toList(),
      );
    });
  });
}
