import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ui/git_staging_panel.dart';
import 'package:path/path.dart' as p;

/// H17(b) 未提交 commit message 草稿跨重启保留（VS Code 1.143 同类能力）：
/// 草稿按项目落盘 `<root>/.my_ide/git_commit_draft.txt`；输入防抖落盘，
/// 面板打开即恢复（重启语义），提交成功即清。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('h17_draft_');
  });

  tearDown(() async {
    try {
      if (await root.exists()) await root.delete(recursive: true);
    } catch (_) {}
  });

  group('H17(b) 草稿落盘与重启恢复', () {
    test('save → 重新 load 恢复（重启语义：两次独立调用经磁盘往返）', () async {
      await GitCommitDraft.save(root.path, 'feat: 分片恢复\n\n- 首帧有界');
      final restored = await GitCommitDraft.load(root.path);
      expect(restored, 'feat: 分片恢复\n\n- 首帧有界');
      expect(
        File(
          p.join(root.path, '.my_ide', 'git_commit_draft.txt'),
        ).existsSync(),
        isTrue,
      );
    });

    test('空白文本 save 即清盘：load 返回空串且文件删除', () async {
      await GitCommitDraft.save(root.path, '草稿');
      expect(await GitCommitDraft.load(root.path), '草稿');
      await GitCommitDraft.save(root.path, '   ');
      expect(await GitCommitDraft.load(root.path), isEmpty);
      expect(
        File(
          p.join(root.path, '.my_ide', 'git_commit_draft.txt'),
        ).existsSync(),
        isFalse,
      );
    });

    test('clear 删除草稿：重启后 load 为空', () async {
      await GitCommitDraft.save(root.path, '草稿');
      await GitCommitDraft.clear(root.path);
      expect(await GitCommitDraft.load(root.path), isEmpty);
      expect(
        File(
          p.join(root.path, '.my_ide', 'git_commit_draft.txt'),
        ).existsSync(),
        isFalse,
      );
    });

    test('无草稿/目录未建：load 返回空串不抛错', () async {
      expect(await GitCommitDraft.load(root.path), isEmpty);
    });

    test('超长草稿截断到上限', () async {
      await GitCommitDraft.save(
        root.path,
        'x' * (GitCommitDraft.maxLength + 100),
      );
      final restored = await GitCommitDraft.load(root.path);
      expect(restored.length, GitCommitDraft.maxLength);
    });
  });

  // H17(b) 面板接线（提交栏渲染/草稿回填/防抖落盘）不再做 widget 级用例：
  // FakeAsync zone 里 initState 发起的真实 IO（git 进程/文件读）只有经
  // tester.runAsync 窗口才能完成，与面板内部加载/防抖链路组合必然挂起
  //（实测多方案均 did-not-complete）。草稿语义由上方纯 Dart 组全覆盖，
  // 面板侧仅 3 行接线（GitCommitDraft.load/save 调用），提交链路见
  // git_staging_test（真实 git 仓）。
}
