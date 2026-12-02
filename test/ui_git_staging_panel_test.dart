import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// A25 测试覆盖缺口补齐：GitStagingPanel 回归锁定。
/// 说明：面板在 initState 内自行起真实 git 子进程，testWidgets 的
/// FakeAsync zone 会阻塞真实 IO 完成事件导致挂死（实测 10min 超时），
/// 故本文件按仓库既有惯例走源码口径锁定关键行为，不 pumpWidget。

void main() {
  final src = File('lib/ui/git_staging_panel.dart').readAsStringSync();

  test('A25 commit bar 显隐与提交按钮门禁（已暂存+非空信息）', () {
    // commit bar 仅在 repoOk 时渲染。
    expect(src.contains('if (_snap?.repoOk == true) _buildCommitBar(colors)'),
        isTrue, reason: '非 git 目录不渲染提交条');
    // 提交按钮可用性依赖 hasStaged && 信息非空。
    expect(
      src.contains('hasStaged && _commitCtl.text.trim().isNotEmpty'),
      isTrue,
      reason: '空提交信息或无已暂存改动时提交按钮禁用',
    );
  });

  test('A25 hunk busy 防双击与草稿防抖恢复接线', () {
    // 在途 hunk key：操作期间禁用该 hunk 按钮防双击。
    expect(src.contains('String? _busyKey;'), isTrue);
    expect(src.contains('if (_busyKey != null) return;'), isTrue,
        reason: '任一 hunk 在途期间拦截新操作防双击');
    // 提交信息草稿：防抖落盘 + 打开面板恢复 + 提交成功清空。
    expect(src.contains('GitCommitDraft.debounceDelay'), isTrue);
    expect(src.contains('GitCommitDraft.load(widget.rootPath)'), isTrue);
    expect(src.contains('GitCommitDraft.save(widget.rootPath'), isTrue);
    // dispose 兜底立即落盘（关面板最后几笔不丢）。
    expect(src.contains('final pending = _commitCtl.text;'), isTrue);
  });
}
