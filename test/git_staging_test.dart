import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:my_ide/version/git_staging.dart';
import 'package:my_ide/ui/version_panel.dart' show nodeNamingPromptForTest;
import 'package:path/path.dart' as p;

/// H10 Git hunk 级暂存（Zed 1.11.0 同类能力）校验：
/// hunk 解析（纯函数）+ 部分暂存后索引/工作区状态正确（真实临时 git 仓）。
/// H19 最近 3 条提交主题采集与 AI 拟名 prompt 携带样例同文件覆盖。
void main() {
  // —— 纯函数：parseGitDiffHunks ————————————————————————————————

  group('H10 parseGitDiffHunks 解析', () {
    const sampleDiff = '''
diff --git a/lib/a.dart b/lib/a.dart
index 1111111..2222222 100644
--- a/lib/a.dart
+++ b/lib/a.dart
@@ -1,4 +1,5 @@
 context one
-removed line
+added line one
+added line two
 context two
@@ -20,3 +21,4 @@ trailing ctx
 tail one
-tail removed
+tail added
 tail two
diff --git a/pic.bin b/pic.bin
index 3333333..4444444 100644
Binary files a/pic.bin and b/pic.bin differ
diff --git a/gone.txt b/gone.txt
deleted file mode 100644
index 5555555..0000000
--- a/gone.txt
+++ /dev/null
@@ -1 +0,0 @@
-goodbye
diff --git a/new.txt b/new.txt
new file mode 100644
index 0000000..6666666
--- /dev/null
+++ b/new.txt
@@ -0,0 +1 @@
+hello
''';

    test('多文件 diff 拆为「文件 → hunk」两级结构，行号口径正确', () {
      final files = parseGitDiffHunks(sampleDiff);
      expect(files, hasLength(4));

      final a = files[0];
      expect(a.displayPath, 'lib/a.dart');
      expect(a.isNewFile, isFalse);
      expect(a.isDeletedFile, isFalse);
      expect(a.isBinary, isFalse);
      expect(a.hunks, hasLength(2));
      // 头保留 meta 行原样（apply 拼回依赖）。
      expect(a.headerLines.first, startsWith('diff --git a/lib/a.dart'));
      expect(a.fileHeaderText, endsWith('\n'));

      final h1 = a.hunks[0];
      expect(h1.oldStart, 1);
      expect(h1.oldCount, 4);
      expect(h1.newStart, 1);
      expect(h1.newCount, 5);
      expect(h1.addedCount, 2);
      expect(h1.removedCount, 1);
      expect(h1.lines, contains('-removed line'));
      expect(h1.lines, contains('+added line two'));

      final h2 = a.hunks[1];
      expect(h2.oldStart, 20);
      expect(h2.oldCount, 3);
      expect(h2.newStart, 21);
      expect(h2.newCount, 4);
      expect(h2.addedCount, 1);
      expect(h2.removedCount, 1);
    });

    test('二进制文件不产 hunk；新增/删除文件路径落到 /dev/null 正确侧', () {
      final files = parseGitDiffHunks(sampleDiff);
      final bin = files[1];
      expect(bin.isBinary, isTrue);
      expect(bin.hunks, isEmpty);
      expect(bin.displayPath, 'pic.bin');

      final gone = files[2];
      expect(gone.isDeletedFile, isTrue);
      expect(gone.oldPath, 'gone.txt');
      expect(gone.newPath, isEmpty);
      expect(gone.displayPath, 'gone.txt');
      expect(gone.hunks.single.removedCount, 1);

      final created = files[3];
      expect(created.isNewFile, isTrue);
      expect(created.oldPath, isEmpty);
      expect(created.newPath, 'new.txt');
      expect(created.hunks.single.addedCount, 1);
    });

    test('单数字 hunk 头（,1 省略）按 count=1 解析；空 diff 返回空', () {
      final files = parseGitDiffHunks('''
diff --git a/x.txt b/x.txt
--- a/x.txt
+++ b/x.txt
@@ -2 +2 @@
-old
+new
''');
      final h = files.single.hunks.single;
      expect(h.oldStart, 2);
      expect(h.oldCount, 1);
      expect(h.newStart, 2);
      expect(h.newCount, 1);

      expect(parseGitDiffHunks(''), isEmpty);
      expect(parseGitDiffHunks('   \n'), isEmpty);
    });

    test('patchText 拼回可独立 apply 的补丁（文件头 + hunk 原文）', () {
      final files = parseGitDiffHunks(sampleDiff);
      final a = files[0];
      final patch = a.hunks[0].patchText(a.fileHeaderText);
      expect(patch, startsWith('diff --git a/lib/a.dart b/lib/a.dart\n'));
      expect(patch, contains('@@ -1,4 +1,5 @@\n'));
      // 末行是 hunk 尾部上下文（截取到下一个 @@ 前的全部 body 行）。
      expect(patch, endsWith(' context two\n'));
      expect(patch, contains('+added line two\n'));
      // 第二块同样可独立成补丁（段尾上下文摘要保留在头内）。
      final patch2 = a.hunks[1].patchText(a.fileHeaderText);
      expect(patch2, contains('@@ -20,3 +21,4 @@'));
      expect(patch2, endsWith(' tail two\n'));
    });
  });

  // —— 真实 git 仓：部分暂存后状态 ————————————————————————————

  group('H10 GitStaging 真仓部分暂存', () {
    late Directory root;
    late bool gitAvailable;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('h10-stage-');
      gitAvailable = true;
    });

    tearDown(() async {
      if (await root.exists()) {
        await root.delete(recursive: true).catchError((_) => root);
      }
    });

    Future<ProcessResult> git(List<String> args) => Process.run(
      'git',
      ['-c', 'safe.directory=*', ...args],
      workingDirectory: root.path,
    );

    /// 沙箱/Trae 受限环境下 git 可能被拦截：跳过而非误判产品回归
    /// （与 checkpoint_regression_test.dart 同口径）。
    Future<void> initRepo() async {
      final initRes = await git(['init']);
      if (initRes.exitCode != 0) {
        gitAvailable = false;
        // ignore: avoid_print
        print('SKIP git_staging: git init 被环境拦截：${initRes.stderr}');
        return;
      }
      await git(['config', 'init.defaultBranch', 'master']);
      await git(['config', 'user.email', 't@example.com']);
      await git(['config', 'user.name', 'tester']);
      // 两处改动相隔 >2*3 行上下文：-U3 下必拆两个 hunk。
      await File(
        p.join(root.path, 'note.txt'),
      ).writeAsString(_baselineContent());
      final addRes = await git(['add', 'note.txt']);
      final commitRes = await git(['commit', '-m', 'init: baseline']);
      if (addRes.exitCode != 0 || commitRes.exitCode != 0) {
        gitAvailable = false;
        // ignore: avoid_print
        print('SKIP git_staging: git add/commit 被环境拦截');
      }
    }

    String stagedBlob() {
      final res = Process.runSync('git', [
        '-c', 'safe.directory=*',
        'show', ':note.txt',
      ], workingDirectory: root.path);
      expect(res.exitCode, 0, reason: 'git show 失败：${res.stderr}');
      return '${res.stdout}';
    }

    test('两处改动拆两 hunk；stage 一块后索引/工作区各含一半改动', () async {
      await initRepo();
      if (!gitAvailable) return;

      // 初始：工作区与索引一致，两侧均无改动。
      final empty = await GitStaging.load(root.path);
      expect(empty.repoOk, isTrue, reason: empty.error);
      expect(empty.unstaged, isEmpty);
      expect(empty.staged, isEmpty);

      // 写入两处改动。
      await File(p.join(root.path, 'note.txt')).writeAsString(
        _bothChangedContent(),
      );
      var snap = await GitStaging.load(root.path);
      expect(snap.repoOk, isTrue, reason: snap.error);
      expect(snap.unstaged, hasLength(1));
      final file = snap.unstaged.single;
      expect(file.displayPath, 'note.txt');
      expect(file.hunks, hasLength(2), reason: '相距 >6 行的两处改动应拆两块');
      expect(snap.staged, isEmpty);
      expect(snap.unstagedHunkCount, 2);

      // 只 stage 第一块（A-OLD → A-NEW）。
      final stageRes = await GitStaging.applyHunk(
        root.path,
        file.hunks[0].patchText(file.fileHeaderText),
        cached: true,
        reverse: false,
      );
      expect(stageRes.$1, isTrue, reason: stageRes.$2);

      // 部分暂存后状态：索引含第一处改动、不含第二处；工作区两处都在；
      // 未暂存组只剩第二块，已暂存组只有第一块。
      snap = await GitStaging.load(root.path);
      expect(snap.staged, hasLength(1));
      expect(snap.staged.single.hunks, hasLength(1));
      expect(snap.stagedHunkCount, 1);
      expect(snap.unstaged.single.hunks, hasLength(1));
      expect(snap.unstaged.single.hunks.single.lines, contains('+B-NEW'));
      expect(snap.unstaged.single.hunks.single.lines, isNot(contains('+A-NEW')));

      final indexContent = stagedBlob();
      expect(indexContent, contains('A-NEW'));
      expect(indexContent, isNot(contains('B-NEW')));
      expect(indexContent, isNot(contains('A-OLD')));
      expect(
        await File(p.join(root.path, 'note.txt')).readAsString(),
        _bothChangedContent(),
      );
    });

    test('unstage 把已暂存块退回索引；discard 只还原该块工作区改动', () async {
      await initRepo();
      if (!gitAvailable) return;

      await File(p.join(root.path, 'note.txt')).writeAsString(
        _bothChangedContent(),
      );
      var snap = await GitStaging.load(root.path);
      final unstagedFile = snap.unstaged.single;

      // stage 第一块 → unstage 回去：索引回基线。
      final stageRes = await GitStaging.applyHunk(
        root.path,
        unstagedFile.hunks[0].patchText(unstagedFile.fileHeaderText),
        cached: true,
        reverse: false,
      );
      expect(stageRes.$1, isTrue, reason: stageRes.$2);
      snap = await GitStaging.load(root.path);
      final stagedFile = snap.staged.single;
      final unstageRes = await GitStaging.applyHunk(
        root.path,
        stagedFile.hunks[0].patchText(stagedFile.fileHeaderText),
        cached: true,
        reverse: true,
      );
      expect(unstageRes.$1, isTrue, reason: unstageRes.$2);
      expect(stagedBlob(), _baselineContent(), reason: 'unstage 后索引回基线');
      expect(
        await File(p.join(root.path, 'note.txt')).readAsString(),
        _bothChangedContent(),
        reason: 'unstage 不动工作区',
      );

      // discard 第二块（B）：只还原该块，A 的改动仍留在工作区。
      snap = await GitStaging.load(root.path);
      final rest = snap.unstaged.single;
      expect(rest.hunks, hasLength(2));
      final bHunk = rest.hunks.last;
      expect(bHunk.lines, contains('+B-NEW'));
      final discardRes = await GitStaging.applyHunk(
        root.path,
        bHunk.patchText(rest.fileHeaderText),
        cached: false,
        reverse: true,
      );
      expect(discardRes.$1, isTrue, reason: discardRes.$2);
      final worktree = await File(p.join(root.path, 'note.txt')).readAsString();
      expect(worktree, contains('A-NEW'), reason: 'discard 第二块不影响第一块');
      expect(worktree, contains('B-OLD'), reason: 'B 处还原为已暂存内容');
      expect(worktree, isNot(contains('B-NEW')));
    });

    test('非 git 目录 repoOk=false 并给错误文案；applyHunk 失败返回原因', () async {
      final plain = await Directory.systemTemp.createTemp('h10-plain-');
      addTearDown(() => plain.delete(recursive: true).catchError((_) => plain));
      final snap = await GitStaging.load(plain.path);
      expect(snap.repoOk, isFalse);
      expect(snap.error, isNotNull);

      final res = await GitStaging.applyHunk(
        plain.path,
        'diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n',
        cached: true,
        reverse: false,
      );
      expect(res.$1, isFalse);
      expect(res.$2, isNotEmpty);
    });
  });

  // —— H19：最近 3 条提交风格样例 ——————————————————————————————

  group('H19 提交风格样例', () {
    test('nodeNamingPromptForTest 携带最近 3 条样例且超量截断、空样例省略段', () {
      final info = CheckpointInfo(
        id: 'v1',
        message: '修改 3 个文件',
        createdAt: DateTime(2026, 1, 1),
        kind: 'ai-edit',
        files: const ['a.dart', 'b.dart'],
      );
      final prompt = nodeNamingPromptForTest(info, [
        'fix: 修复分页越界',
        'feat: 新增回收站入口',
        'docs: 更新README',
        'chore: 多余的第4条',
      ]);
      expect(prompt, contains('最近提交风格样例'));
      expect(prompt, contains('- fix: 修复分页越界'));
      expect(prompt, contains('- feat: 新增回收站入口'));
      expect(prompt, contains('- docs: 更新README'));
      expect(prompt, isNot(contains('多余的第4条')), reason: '样例最多取 3 条');
      expect(prompt, contains('节点类型：ai-edit'));
      expect(prompt, contains('涉及文件（2 个）'));

      final noSample = nodeNamingPromptForTest(info, const []);
      expect(noSample, isNot(contains('最近提交风格样例')));
      // 空白样例过滤后等价空列表。
      final blankOnly = nodeNamingPromptForTest(info, ['  ', '']);
      expect(blankOnly, isNot(contains('最近提交风格样例')));
    });

    test('recentCommitSubjects 真仓返回 n 条新→旧主题；非仓返回空', () async {
      final root = await Directory.systemTemp.createTemp('h19-log-');
      addTearDown(() => root.delete(recursive: true).catchError((_) => root));
      final emptyRepo = await Directory.systemTemp.createTemp('h19-empty-');
      addTearDown(
        () => emptyRepo.delete(recursive: true).catchError((_) => emptyRepo),
      );
      Future<ProcessResult> gitIn(Directory dir, List<String> args) =>
          Process.run(
            'git',
            ['-c', 'safe.directory=*', ...args],
            workingDirectory: dir.path,
          );
      final initRes = await gitIn(root, ['init']);
      if (initRes.exitCode != 0) {
        // ignore: avoid_print
        print('SKIP h19-log: git init 被环境拦截：${initRes.stderr}');
        return;
      }
      await gitIn(root, ['config', 'init.defaultBranch', 'master']);
      await gitIn(root, ['config', 'user.email', 't@example.com']);
      await gitIn(root, ['config', 'user.name', 'tester']);
      final f = File(p.join(root.path, 'x.txt'));
      for (final msg in const ['first: base', 'second: edit', 'third: fix']) {
        await f.writeAsString('$msg\n');
        await gitIn(root, ['add', 'x.txt']);
        final c = await gitIn(root, ['commit', '-m', msg]);
        expect(c.exitCode, 0, reason: '${c.stderr}'.trim());
      }
      final subjects = await GitStaging.recentCommitSubjects(root.path, n: 3);
      expect(subjects, ['third: fix', 'second: edit', 'first: base'],
          reason: '新→旧顺序');
      // n 截断：只取 2 条。
      final two = await GitStaging.recentCommitSubjects(root.path, n: 2);
      expect(two, ['third: fix', 'second: edit']);
      // 空仓（无提交）与非仓库目录都返回空，不抛错。
      final emptyInit = await gitIn(emptyRepo, ['init']);
      expect(emptyInit.exitCode, 0, reason: '${emptyInit.stderr}'.trim());
      expect(await GitStaging.recentCommitSubjects(emptyRepo.path), isEmpty);
      expect(await GitStaging.recentCommitSubjects(root.parent.path), isEmpty);
    });
  });
}

String _baselineContent() => '''
line1
line2
line3
A-OLD
line5
line6
line7
line8
line9
line10
line11
line12
B-OLD
line14
'''
    .trim();

String _bothChangedContent() => '''
line1
line2
line3
A-NEW
line5
line6
line7
line8
line9
line10
line11
line12
B-NEW
line14
'''
    .trim();
