import 'dart:io';

import 'package:path/path.dart' as p;

import 'checkpoint_store.dart';

/// H10 Git hunk 级暂存数据层（Zed 1.11.0 同类能力）：
/// 解析 `git diff`（未暂存/已暂存）为「文件 → hunk」两级结构，
/// 支持按单个 hunk 暂存（apply --cached）/取消暂存（apply --cached -R）/
/// 放弃工作区改动（apply -R）。复用 GitSnapshot.runProcessBounded 有界执行
/// （超时/超限 kill，与既有 git 工具层同口径），不引入新子进程管理。

/// 单个 hunk：`@@ -a,b +c,d @@` 头 + 原始行（含 ' ' / '+' / '-' / '\\' 前缀）。
class GitHunk {
  const GitHunk({
    required this.header,
    required this.lines,
    required this.oldStart,
    required this.oldCount,
    required this.newStart,
    required this.newCount,
  });

  /// 原始 hunk 头（含 `@@ ... @@` 与段尾上下文摘要）。
  final String header;

  /// hunk 体原始行（不含换行符）。
  final List<String> lines;

  final int oldStart;
  final int oldCount;
  final int newStart;
  final int newCount;

  int get addedCount =>
      lines.where((l) => l.startsWith('+') && !l.startsWith('+++')).length;

  int get removedCount =>
      lines.where((l) => l.startsWith('-') && !l.startsWith('---')).length;

  /// 拼出可独立 `git apply` 的补丁文本：文件头 + 本 hunk。
  /// [fileHeader] 须以换行结尾（GitFilePatch.fileHeaderText 保证）。
  String patchText(String fileHeader) =>
      '$fileHeader$header\n${lines.join('\n')}\n';
}

/// 单文件的 diff：meta 头（diff --git/index/---/+++ 等）+ hunk 列表。
class GitFilePatch {
  const GitFilePatch({
    required this.headerLines,
    required this.oldPath,
    required this.newPath,
    required this.isBinary,
    required this.hunks,
  });

  /// `diff --git` 到第一个 `@@` 之间的 meta 行（原样保留，apply 时原样拼回）。
  final List<String> headerLines;

  /// 旧路径（`--- a/x`，新增文件为空串）。
  final String oldPath;

  /// 新路径（`+++ b/x`，删除文件为空串）。
  final String newPath;

  final bool isBinary;
  final List<GitHunk> hunks;

  bool get isNewFile =>
      headerLines.any((l) => l.startsWith('new file mode'));

  bool get isDeletedFile =>
      headerLines.any((l) => l.startsWith('deleted file mode'));

  /// 列表展示路径：优先新路径（新增/修改），删除文件回落旧路径。
  String get displayPath => newPath.isNotEmpty ? newPath : oldPath;

  /// 拼文件头文本（以换行结尾，供 GitHunk.patchText 拼接）。
  String get fileHeaderText => '${headerLines.join('\n')}\n';
}

/// 一次暂存视图快照：未暂存 + 已暂存两组文件 diff。
class GitStagingSnapshot {
  const GitStagingSnapshot({
    required this.repoOk,
    this.error,
    this.unstaged = const [],
    this.staged = const [],
  });

  /// false = 目标目录不是 git 仓库（git 不可用/超时也按此处理并给 error）。
  final bool repoOk;
  final String? error;
  final List<GitFilePatch> unstaged;
  final List<GitFilePatch> staged;

  int get unstagedHunkCount =>
      unstaged.fold(0, (n, f) => n + f.hunks.length);

  int get stagedHunkCount => staged.fold(0, (n, f) => n + f.hunks.length);
}

/// 解析 `git diff` 输出为「文件 → hunk」结构（纯函数，测试可见）。
/// 规则：`diff --git` 开新文件段；meta 行进 header；`@@` 开 hunk 并收集
/// 其后 body 行直到下一个 `@@` / 下一个 `diff --git` / 输出结束。
List<GitFilePatch> parseGitDiffHunks(String diff) {
  final out = <GitFilePatch>[];
  if (diff.trim().isEmpty) return out;
  final lines = diff.split('\n');
  var i = 0;
  while (i < lines.length) {
    if (!lines[i].startsWith('diff --git ')) {
      i++;
      continue;
    }
    final header = <String>[];
    while (i < lines.length &&
        !lines[i].startsWith('@@ ') &&
        !(header.isNotEmpty && lines[i].startsWith('diff --git '))) {
      header.add(lines[i]);
      i++;
    }
    final isBinary = header.any(
      (h) =>
          h.startsWith('GIT binary patch') || h.startsWith('Binary files'),
    );
    final hunks = <GitHunk>[];
    while (i < lines.length && lines[i].startsWith('@@ ')) {
      final hunkHeader = lines[i];
      i++;
      final body = <String>[];
      while (i < lines.length &&
          !lines[i].startsWith('@@ ') &&
          !lines[i].startsWith('diff --git ')) {
        body.add(lines[i]);
        i++;
      }
      // 末尾换行产生的空串剥离；补丁体中部的空上下文行由 git 输出为
      // 单空格前缀行，不受影响。
      while (body.isNotEmpty && body.last.isEmpty) {
        body.removeLast();
      }
      hunks.add(_parseHunk(hunkHeader, body));
    }
    out.add(
      GitFilePatch(
        headerLines: header,
        oldPath: _pathOfSide(header, '--- '),
        newPath: _pathOfSide(header, '+++ '),
        isBinary: isBinary,
        hunks: hunks,
      ),
    );
  }
  return out;
}

GitHunk _parseHunk(String header, List<String> lines) {
  final m = RegExp(
    r'^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@',
  ).firstMatch(header);
  if (m == null) {
    // R-HUNK-UNPARSED 同口径：头解析失败按 0 段落展示，apply 仍用原文。
    return GitHunk(
      header: header,
      lines: lines,
      oldStart: 0,
      oldCount: 0,
      newStart: 0,
      newCount: 0,
    );
  }
  return GitHunk(
    header: header,
    lines: lines,
    oldStart: int.parse(m.group(1)!),
    oldCount: m.group(2) == null ? 1 : int.parse(m.group(2)!),
    newStart: int.parse(m.group(3)!),
    newCount: m.group(4) == null ? 1 : int.parse(m.group(4)!),
  );
}

/// 从 meta 行取路径：`--- a/x` / `+++ b/x`，`/dev/null` 返回空串。
String _pathOfSide(List<String> headerLines, String prefix) {
  for (final line in headerLines) {
    if (!line.startsWith(prefix)) continue;
    var rest = line.substring(prefix.length).trim();
    if (rest == '/dev/null') return '';
    // git 对含特殊字符的路径加双引号：剥引号并还原最小转义。
    if (rest.startsWith('"') && rest.endsWith('"') && rest.length >= 2) {
      rest = rest
          .substring(1, rest.length - 1)
          .replaceAll(r'\"', '"')
          .replaceAll(r'\\', r'\');
    }
    // 剥 a/ 或 b/ 前缀（diff.noprefix 已被调用方固定为 false）。
    if (rest.length > 2 && rest[1] == '/') return rest.substring(2);
    return rest;
  }
  // 纯 rename 等无 ---/+++ 的段（--no-renames 下不应出现）回退 diff 行。
  for (final line in headerLines) {
    if (!line.startsWith('diff --git ')) continue;
    final body = line.substring('diff --git '.length).trim();
    final parts = _splitDiffGitBody(body);
    var picked = prefix == '--- ' ? parts.$1 : parts.$2;
    // 二进制段无 ---/+++，回退侧同样剥 a/ 或 b/ 前缀（与上方主路径
    // rest[1]=='/' 同口径），否则 displayPath 残留 'b/x' 前缀。
    if (picked.startsWith('/') && picked.length > 1) {
      picked = picked.substring(1);
    } else if (picked.length > 2 && picked[1] == '/') {
      picked = picked.substring(2);
    }
    return picked;
  }
  return '';
}

/// `diff --git a/x b/x` 主体切两半：优先按 ` a/ ` 分割，退化为对半。
(String, String) _splitDiffGitBody(String body) {
  final idx = body.indexOf(' b/');
  if (idx > 0) {
    return (body.substring(0, idx).trim(), body.substring(idx + 1).trim());
  }
  final half = body.length ~/ 2;
  return (body.substring(0, half), body.substring(half));
}

/// Git hunk 暂存操作入口。
class GitStaging {
  /// 统一 git 基础参数：safe.directory 放行非本人仓库；禁 fsmonitor 防状态
  /// 查询触发用户 hook（与 GitWorktree._gitBase 同口径）；quotepath=false
  /// 保非 ASCII 路径原样；noprefix/diff 外部驱动固定，保证解析口径稳定。
  static List<String> _base() => const [
    '-c',
    'safe.directory=*',
    '-c',
    'core.fsmonitor=false',
    '-c',
    'core.quotepath=false',
    '-c',
    'diff.noprefix=false',
  ];

  /// 读取未暂存 + 已暂存两组 diff。
  static Future<GitStagingSnapshot> load(String rootPath) async {
    final unstaged = await _runDiff(rootPath, cached: false);
    if (!unstaged.$3) {
      return GitStagingSnapshot(repoOk: false, error: unstaged.$2);
    }
    final staged = await _runDiff(rootPath, cached: true);
    if (!staged.$3) {
      return GitStagingSnapshot(repoOk: false, error: staged.$2);
    }
    return GitStagingSnapshot(
      repoOk: true,
      unstaged: unstaged.$1,
      staged: staged.$1,
    );
  }

  /// 返回 (文件补丁列表, 错误文案, 是否 git 仓库)。
  static Future<(List<GitFilePatch>, String, bool)> _runDiff(
    String rootPath, {
    required bool cached,
  }) async {
    final args = [
      ..._base(),
      '-C',
      rootPath,
      '--no-pager',
      'diff',
      '--no-color',
      '--no-ext-diff',
      '--no-renames',
      '-U3',
      if (cached) '--cached',
    ];
    try {
      final res = await GitSnapshot.runProcessBounded(
        'git',
        args,
        timeout: const Duration(seconds: 10),
      );
      if (res == null) {
        return (<GitFilePatch>[], 'git diff 超时或输出超限', false);
      }
      if (res.exitCode != 0) {
        final err = '${res.stderr}'.trim();
        if (err.contains('not a git repository')) {
          return (<GitFilePatch>[], '当前目录不是 git 仓库', false);
        }
        return (
          <GitFilePatch>[],
          err.isEmpty ? 'git diff 失败' : err,
          false,
        );
      }
      return (parseGitDiffHunks('${res.stdout}'), '', true);
    } catch (e) {
      return (<GitFilePatch>[], 'git diff 失败：$e', false);
    }
  }

  /// 按单 hunk 应用补丁。
  /// [cached]=true 操作索引（暂存/取消暂存），false 操作工作区（放弃改动）；
  /// [reverse]=true 反向应用。
  /// 返回 (是否成功, 失败原因)；补丁经临时文件传入（runProcessBounded 无
  /// stdin 通道，临时目录用后即删）。
  static Future<(bool, String)> applyHunk(
    String rootPath,
    String patch, {
    required bool cached,
    required bool reverse,
  }) async {
    Directory? tmp;
    try {
      tmp = await Directory.systemTemp.createTemp('gitstage-');
      final patchFile = File(p.join(tmp.path, 'hunk.patch'));
      await patchFile.writeAsString(patch, flush: true);
      final args = [
        ..._base(),
        '-C',
        rootPath,
        'apply',
        '--whitespace=nowarn',
        if (cached) '--cached',
        if (reverse) '-R',
        patchFile.path,
      ];
      final res = await GitSnapshot.runProcessBounded(
        'git',
        args,
        timeout: const Duration(seconds: 10),
      );
      if (res == null) return (false, 'git apply 超时或输出超限');
      if (res.exitCode != 0) {
        final err = '${res.stderr}'.trim();
        return (false, err.isEmpty ? 'git apply 失败' : err);
      }
      return (true, '');
    } catch (e) {
      return (false, 'git apply 失败：$e');
    } finally {
      if (tmp != null) {
        try {
          await tmp.delete(recursive: true);
        } catch (_) {}
      }
    }
  }

  /// H19：最近 [n] 条提交消息主题（新→旧，供 AI 拟名学习提交风格）。
  /// 非仓库 / git 不可用 / 无提交返回空列表，不抛错。
  static Future<List<String>> recentCommitSubjects(
    String rootPath, {
    int n = 3,
  }) async {
    final count = n.clamp(1, 20);
    try {
      final res = await GitSnapshot.runProcessBounded(
        'git',
        [
          ..._base(),
          '-C',
          rootPath,
          '--no-pager',
          'log',
          '-n',
          '$count',
          '--pretty=format:%s',
        ],
        timeout: const Duration(seconds: 5),
      );
      if (res == null || res.exitCode != 0) return const [];
      return '${res.stdout}'
          .split('\n')
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList(growable: false);
    } catch (_) {
      return const [];
    }
  }
}
