import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/chat_mention.dart';
import 'package:my_ide/workspace/workspace_controller.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('parseMentionContext', () {
    test('chip 模式：@ 前缀（含空前缀=全量）', () {
      final bare = parseMentionContext('@', 1);
      expect(bare, isNotNull);
      expect(bare!.hasSeparator, isFalse);
      expect(bare.kindText, '');
      expect(bare.tokenStart, 0);

      final fi = parseMentionContext('@fi', 3);
      expect(fi!.hasSeparator, isFalse);
      expect(fi.kindText, 'fi');

      final spaced = parseMentionContext('hello @file', 11);
      expect(spaced!.tokenStart, 6);
      expect(spaced.kindText, 'file');
    });

    test('argument 模式：空白/冒号分隔 + 参数字串', () {
      final space = parseMentionContext('@file lib/ma', 12);
      expect(space!.hasSeparator, isTrue);
      expect(space.kindText, 'file');
      expect(space.argQuery, 'lib/ma');

      final colon = parseMentionContext('@file:lib/a.dart', 16);
      expect(colon!.hasSeparator, isTrue);
      expect(colon.argQuery, 'lib/a.dart');

      final bareSep = parseMentionContext('@file ', 6);
      expect(bareSep!.hasSeparator, isTrue);
      expect(bareSep.argQuery, '');
    });

    test('词中 @ 不触发（S2-11 边界口径）', () {
      expect(parseMentionContext('me@problems.io', 15), isNull);
      expect(parseMentionContext('a@file', 5), isNull);
    });

    test('非法 kind 前缀不弹窗', () {
      expect(parseMentionContext('@email', 6), isNull);
      expect(parseMentionContext('@filex', 6), isNull);
      expect(parseMentionContext('@', 0), isNull); // 光标在 @ 前
    });

    test('多个 @token 取光标所在的最右一个', () {
      final ctx = parseMentionContext('@file a.dart @folder', 20);
      expect(ctx!.kindText, 'folder');
      expect(ctx.tokenStart, 13);
    });

    test('光标越界返回 null', () {
      expect(parseMentionContext('@file', 99), isNull);
      expect(parseMentionContext('@file', -1), isNull);
    });
  });

  group('mentionChipCandidates', () {
    test('空前缀全量 8 条；前缀过滤；file/folder keepOpen', () {
      expect(mentionChipCandidates('').length, 8);
      final f = mentionChipCandidates('f');
      expect(f.map((c) => c.id), ['file', 'folder']);
      expect(f.every((c) => c.keepOpen), isTrue);
      // 'fi' 只命中 file（folder 前缀是 fo）。
      expect(mentionChipCandidates('fi').map((c) => c.id), ['file']);

      final problems = mentionChipCandidates('problems');
      expect(problems.single.id, 'problems');
      expect(problems.single.keepOpen, isFalse);
      expect(problems.single.insertText, '@problems ');
    });
  });

  group('mentionPathCandidates', () {
    const root = '/w';
    final tree = <WorkspaceFile>[
      WorkspaceFile(
        path: root,
        name: 'w',
        isDirectory: true,
        children: [
          WorkspaceFile(
            path: '/w/lib',
            name: 'lib',
            isDirectory: true,
            children: [
              WorkspaceFile(
                path: '/w/lib/main.dart',
                name: 'main.dart',
                isDirectory: false,
              ),
            ],
          ),
          WorkspaceFile(
            path: '/w/README.md',
            name: 'README.md',
            isDirectory: false,
          ),
          WorkspaceFile(
            path: '/w/.hidden',
            name: '.hidden',
            isDirectory: false,
          ),
          WorkspaceFile(
            path: '/w/docs',
            name: 'docs',
            isDirectory: true,
            children: [
              WorkspaceFile(
                path: '/w/docs/guide.md',
                name: 'guide.md',
                isDirectory: false,
              ),
            ],
          ),
        ],
      ),
    ];

    test('文件候选：跳过根节点与点开头条目，深度优先排序', () {
      final files = mentionPathCandidates(
        tree: tree,
        rootPath: root,
        directories: false,
        query: '',
      );
      // 深度升序、同深度按相对路径字典序（docs/ < lib/）。
      expect(files.map((c) => c.id), ['README.md', 'docs/guide.md', 'lib/main.dart']);
      expect(files.first.insertText, '@file README.md');
    });

    test('查询子串匹配且大小写不敏感', () {
      final files = mentionPathCandidates(
        tree: tree,
        rootPath: root,
        directories: false,
        query: 'MAIN',
      );
      expect(files.map((c) => c.id), ['lib/main.dart']);

      final dirs = mentionPathCandidates(
        tree: tree,
        rootPath: root,
        directories: true,
        query: 'do',
      );
      expect(dirs.map((c) => c.id), ['docs']);
      expect(dirs.single.insertText, '@folder docs');
    });

    test('limit 封顶', () {
      final many = <WorkspaceFile>[
        for (var i = 0; i < 20; i++)
          WorkspaceFile(
            path: '/w/f$i.dart',
            name: 'f$i.dart',
            isDirectory: false,
          ),
      ];
      final files = mentionPathCandidates(
        tree: many,
        rootPath: root,
        directories: false,
        query: '',
      );
      expect(files.length, 8);
    });

    test('chip 插入文本与解析器闭环：@file → argument 模式', () {
      const chip = MentionCandidate(
        id: 'file',
        label: '@file',
        hint: '',
        insertText: '@file ',
        keepOpen: true,
      );
      final ctx = parseMentionContext(chip.insertText, chip.insertText.length);
      expect(ctx, isNotNull);
      expect(ctx!.hasSeparator, isTrue);
      expect(ctx.kindText, 'file');
    });
  });

  group('ChatMentionPopup', () {
    testWidgets('渲染候选列表，点选回调带索引', (tester) async {
      final picked = <int>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: buildIdeTheme(Brightness.dark),
          home: ThemeScope(
            controller: ThemeController(),
            child: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: 320,
                  child: ChatMentionPopup(
                    candidates: mentionChipCandidates(''),
                    selected: 0,
                    onPick: picked.add,
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      expect(find.text('@file'), findsOneWidget);
      expect(find.text('@skill'), findsOneWidget);
      expect(find.text('引用单个文件内容'), findsOneWidget);

      await tester.tap(find.text('@folder'));
      await tester.pump();
      expect(picked, [1]);
    });

    testWidgets('候选少时弹层按内容收缩（不恒高 260 留空框）', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildIdeTheme(Brightness.dark),
          home: ThemeScope(
            controller: ThemeController(),
            child: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: 320,
                  child: ChatMentionPopup(
                    candidates: mentionChipCandidates('fi'), // 仅 file 1 条
                    selected: 0,
                    onPick: (_) {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      expect(find.text('@file'), findsOneWidget);
      final h = tester.getSize(find.byType(ChatMentionPopup)).height;
      expect(h, lessThan(120), reason: '1 条候选不应恒撑 260 高，实际 $h');
    });
  });
}