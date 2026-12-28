import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/ide_shell.dart';
import 'package:my_ide/workspace/workspace_controller.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'support/safe_delete.dart';

/// H18 文件树交互包：
/// (a) 全部折叠（批量收拢；目录点击懒展开加载，默认前两层展开）；
/// (b) git 状态着色（modified/untracked/deleted 语义色）；
/// (c) 移动/重命名重名冲突明确报错（指明冲突路径）。
/// 口径变更："全部展开"入口按"不做项"移除（见 任务清单.md「不做项」），
/// 本组不再覆盖批量展开与目录数上限。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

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

  Widget host(Widget child) => MaterialApp(
    theme: buildIdeTheme(Brightness.dark),
    home: ThemeScope(
      controller: ThemeController(),
      child: Scaffold(body: child),
    ),
  );

  group('H18(a) 全部折叠', () {
    testWidgets('点击目录懒加载子行，全部折叠收拢子树', (tester) async {
      final dir = await tester.runAsync(
        () => Directory.systemTemp.createTemp('h18_tree_'),
      );
      addTearDown(() {
        if (dir!.existsSync()) {
          safeDeleteDirSync(dir);
        }
      });
      Directory('${dir!.path}/a/sub').createSync(recursive: true);
      Directory('${dir.path}/b').createSync();
      File('${dir.path}/top.txt').writeAsStringSync('top');
      File('${dir.path}/a/a.txt').writeAsStringSync('A');
      File('${dir.path}/a/sub/deep.txt').writeAsStringSync('deep');
      File('${dir.path}/b/b.txt').writeAsStringSync('B');

      final ws = WorkspaceController();
      addTearDown(ws.dispose);
      // macOS /var 是指向 /private/var 的符号链接：expandDir 的 realpath
      // 门禁（_insideAnyRootAfterRealpath）对非规范化根会误判区外静默拒绝，
      // 懒展开全部失效。openFolder 传规范化真实路径。
      final realDir = await tester.runAsync(
        () async => dir.resolveSymbolicLinksSync(),
      );
      await tester.runAsync(() => ws.openFolder(realDir ?? dir.path));

      await tester.pumpWidget(host(FileExplorerPanel(workspace: ws)));
      await pumpUntil(tester, () => find.text('a').evaluate().isNotEmpty);

      // 默认形态已改为「只展开项目根」，一级目录是收拢态（用户口径：
      // 文件列表不要默认展开）。因此第一次点击 = 展开并懒加载二级子行，
      // 第二次点击 = 收拢，子树整体消失。
      expect(find.text('sub'), findsNothing);
      await tester.tap(find.text('a'));
      await pumpUntil(tester, () => find.text('sub').evaluate().isNotEmpty);
      expect(find.text('a.txt'), findsOneWidget);

      await tester.tap(find.text('a'));
      await tester.pump();
      expect(find.text('sub'), findsNothing);
      expect(find.text('a.txt'), findsNothing);

      // 重新展开后，sub 位于二级：单击即展开并懒加载三级子行 deep.txt。
      await tester.tap(find.text('a'));
      await pumpUntil(tester, () => find.text('sub').evaluate().isNotEmpty);
      await tester.tap(find.text('sub'));
      await pumpUntil(tester, () => find.text('deep.txt').evaluate().isNotEmpty);

      // 全部折叠：只剩根目录行，一级及以下子行全部收拢。
      // T-EXPLORER-MENU：批量折叠已从头部图标迁入 "..." 溢出菜单——
      // 先点「更多操作」开菜单，再点「全部折叠」菜单项。
      await tester.tap(find.byTooltip('更多操作'));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(find.text('全部折叠'));
      await tester.pump();
      expect(find.text('sub'), findsNothing);
      expect(find.text('deep.txt'), findsNothing);
      expect(find.text('a.txt'), findsNothing);
      expect(find.text('top.txt'), findsNothing);
      // 根目录行本身保留（批量折叠只收拢子树）。
      expect(find.textContaining('h18_tree_'), findsOneWidget);
    });
  });

  group('H18(b) git 状态着色', () {
    testWidgets('modified 黄 / untracked 绿 / 干净文件默认色', (tester) async {
      final dir = await tester.runAsync(
        () => Directory.systemTemp.createTemp('h18_git_'),
      );
      addTearDown(() {
        if (dir!.existsSync()) {
          safeDeleteDirSync(dir);
        }
      });

      Future<ProcessResult> git(List<String> args) => Process.run(
        'git',
        ['-c', 'safe.directory=*', ...args],
        workingDirectory: dir!.path,
      );
      // 沙箱/受限环境 git 被拦截：跳过而非误判（与 git_staging_test 同口径）。
      var gitReady = false;
      var initErr = '';
      await tester.runAsync(() async {
        final init = await git(['init']);
        if (init.exitCode != 0) {
          initErr = '${init.stderr}';
          return;
        }
        gitReady = true;
        await git(['config', 'user.email', 't@example.com']);
        await git(['config', 'user.name', 'tester']);
        await git(['config', 'commit.gpgsign', 'false']);
        await File(p.join(dir!.path, 'base.txt')).writeAsString('base\n');
        await File(p.join(dir.path, 'mod.txt')).writeAsString('v1\n');
        await git(['add', '-A']);
        await git(['commit', '-m', 'init']);
        await File(p.join(dir.path, 'mod.txt')).writeAsString('v2\n');
        await File(p.join(dir.path, 'new.txt')).writeAsString('new\n');
      });
      if (!gitReady) {
        // ignore: avoid_print
        print('SKIP h18-git: git init 被环境拦截：$initErr');
        return;
      }

      final ws = WorkspaceController();
      addTearDown(ws.dispose);
      await tester.runAsync(() => ws.openFolder(dir!.path));

      await tester.pumpWidget(host(FileExplorerPanel(workspace: ws)));
      await pumpUntil(tester, () => find.text('mod.txt').evaluate().isNotEmpty);
      // 等 git 状态表刷新落定（loadTree 后异步跑 git status）。
      await tester.runAsync(() => ws.debugGitStatusForTest());
      await tester.pump();

      final colors = buildIdeTheme(Brightness.dark).extension<IdeColors>()!;
      expect(
        tester.widget<Text>(find.text('mod.txt')).style?.color,
        colors.statusWarn,
        reason: 'modified 文件名应着黄色（statusWarn）',
      );
      expect(
        tester.widget<Text>(find.text('new.txt')).style?.color,
        colors.statusOk,
        reason: 'untracked 文件名应着绿色（statusOk）',
      );
      expect(
        tester.widget<Text>(find.text('base.txt')).style?.color,
        colors.textSecondary,
        reason: '干净文件保持默认色',
      );
    });
  });

  group('H18(c) 移动/重命名重名冲突报错', () {
    late Directory root;
    late WorkspaceController c;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      root = await Directory.systemTemp.createTemp('h18_rename_');
      c = WorkspaceController();
      await c.openFolder(root.path);
      File(p.join(root.path, 'a.txt')).writeAsStringSync('A');
      // 同目录撞名用例的冲突目标（缺它时 a.txt→b.txt 是合法重命名）。
      File(p.join(root.path, 'b.txt')).writeAsStringSync('B');
      Directory(p.join(root.path, 'sub')).createSync();
      File(p.join(root.path, 'sub', 'b.txt')).writeAsStringSync('B');
    });

    tearDown(() async {
      await c.closeWorkspace();
      c.dispose();
      if (await root.exists()) {
        await root.delete(recursive: true);
      }
    });

    test('同目录重命名撞名：报错指明冲突文件名', () async {
      final r = await c.renamePathDetailed(
        p.join(root.path, 'a.txt'),
        'b.txt',
      );
      expect(r.path, isNull);
      // 冲突文案必须带冲突路径，不再与"名称无效"混为一句。
      expect(r.error, '目标已存在：b.txt');
      // 源与目标均未动。
      expect(File(p.join(root.path, 'a.txt')).existsSync(), isTrue);
      expect(File(p.join(root.path, 'sub', 'b.txt')).readAsStringSync(), 'B');
    });

    test('跨目录 move 撞名：报错指明冲突相对路径', () async {
      final r = await c.renamePathDetailed(
        p.join(root.path, 'a.txt'),
        'sub/b.txt',
      );
      expect(r.path, isNull);
      // 报错文案按平台分隔符（Windows 为 sub\b.txt）——先规范再断言，
      // 不把平台差异钉成用例失败。
      final expected = '目标已存在：${'sub/b.txt'.replaceAll('/', p.separator)}';
      expect(r.error, expected, reason: '跨目录冲突必须能定位到子目录');
      expect(File(p.join(root.path, 'a.txt')).existsSync(), isTrue);
    });

    test('无冲突时重命名照常成功（回归对照）', () async {
      final r = await c.renamePathDetailed(p.join(root.path, 'a.txt'), 'c.txt');
      expect(r.path, isNotNull);
      expect(r.error, isNull);
      expect(File(p.join(root.path, 'c.txt')).readAsStringSync(), 'A');
    });

    test('B44 目录重命名成功且内容完整迁移（原占位实现恒 ENOTEMPTY）', () async {
      final r = await c.renamePathDetailed(
        p.join(root.path, 'sub'),
        'sub2',
      );
      expect(r.error, isNull);
      expect(r.path, p.join(root.path, 'sub2'));
      expect(File(p.join(root.path, 'sub2', 'b.txt')).readAsStringSync(), 'B');
      expect(Directory(p.join(root.path, 'sub')).existsSync(), isFalse);
    });

    test('B44 目录跨目录 move 成功（自动建父目录+内容迁移）', () async {
      final r = await c.renamePathDetailed(
        p.join(root.path, 'sub'),
        'deep/nest/sub2',
      );
      expect(r.error, isNull);
      expect(
        File(p.join(root.path, 'deep', 'nest', 'sub2', 'b.txt'))
            .readAsStringSync(),
        'B',
      );
      expect(Directory(p.join(root.path, 'sub')).existsSync(), isFalse);
    });

    test('B44 目录重命名撞名：报错且源目录内容不动', () async {
      Directory(p.join(root.path, 'subx')).createSync();
      final r = await c.renamePathDetailed(
        p.join(root.path, 'sub'),
        'subx',
      );
      expect(r.path, isNull);
      expect(r.error, '目标已存在：subx');
      expect(File(p.join(root.path, 'sub', 'b.txt')).readAsStringSync(), 'B');
    });
  });
}
