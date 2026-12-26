import 'dart:io';

import 'package:path/path.dart' as p;

import '../fs/workspace_fs.dart';

/// 快速打开（⌘P）的索引与匹配：纯函数 + 一次异步枚举，便于单测。
///
/// 为什么需要：命令面板只能搜"命令"，找文件必须逐级点开文件树——Trae /
/// VS Code / Codex 都是 ⌘P 按文件名直达，本仓此前缺这一层（用户口径：对照
/// 这些工具的非账号功能找差距）。

/// 与 repo_map 同口径的跳过目录（依赖/构建产物不参与快速打开）。
const kQuickOpenSkipDirs = {
  '.git',
  '.hg',
  '.svn',
  '.idea',
  '.vscode',
  '.trae',
  'node_modules',
  'build',
  '.dart_tool',
  'dist',
  'out',
  'coverage',
  '.next',
  'Pods',
  'DerivedData',
  '__pycache__',
  '.my_ide',
  'vendor',
  '.venv',
  'venv',
  'target',
};

/// 枚举可快速打开的文件（相对 root 的 posix 路径，按路径排序）。
///
/// - 跳过 [kQuickOpenSkipDirs]、`.` 开头目录（`.github` 除外）与空目录；
/// - 敏感文件走 `WorkspaceFs.isSensitiveRelative` 同一门禁（快速打开也不能
///   把 `.env`/私钥文件名暴露出来）；
/// - 硬上限 [max]：大仓不扫全量，达到上限即停止（宁少不卡）。
Future<List<String>> listQuickOpenFiles(
  String rootPath, {
  int max = 5000,
  int maxDepth = 8,
}) async {
  final root = Directory(rootPath);
  if (!await root.exists()) return const [];
  final out = <String>[];

  Future<void> walk(Directory dir, int depth) async {
    if (out.length >= max || depth > maxDepth) return;
    List<FileSystemEntity> entities;
    try {
      entities = await dir.list(followLinks: false).take(2000).toList();
    } catch (_) {
      return;
    }
    entities.sort((a, b) => a.path.compareTo(b.path));
    for (final e in entities) {
      if (out.length >= max) return;
      final name = p.basename(e.path);
      final rel = p.relative(e.path, from: rootPath).replaceAll('\\', '/');
      if (e is Directory) {
        if (kQuickOpenSkipDirs.contains(name)) continue;
        if (name.startsWith('.') && name != '.github') continue;
        if (WorkspaceFs.isSensitiveRelative(rel)) continue;
        await walk(e, depth + 1);
      } else if (e is File) {
        if (WorkspaceFs.isSensitiveRelative(rel)) continue;
        // 系统垃圾文件永不入列（搜它没有意义，空查询还会抢占第一屏）。
        if (name == '.DS_Store' || name == 'Thumbs.db') continue;
        out.add(rel);
      }
    }
  }

  await walk(root, 0);
  // 隐藏文件（`.` 开头）保留可搜（.gitignore/.metadata 也有人要开），但排在
  // 普通文件之后——否则空查询第一屏全是 .flutter-plugins-dependencies 这类。
  out.sort((a, b) {
    final aHidden = p.basename(a).startsWith('.') ? 1 : 0;
    final bHidden = p.basename(b).startsWith('.') ? 1 : 0;
    if (aHidden != bHidden) return aHidden - bHidden;
    return a.compareTo(b);
  });
  return out;
}

/// 一条快速打开命中：相对路径 + 排序分（越大越靠前）。
class QuickOpenHit {
  const QuickOpenHit(this.path, this.score);

  final String path;
  final int score;
}

/// 子序列模糊匹配打分：-1 表示不匹配。
///
/// 打分口径（对齐 VS Code 的直觉，但只保留成本可控的部分）：
/// - 大小写完全相同 +1/字符，忽略大小写命中 +0；
/// - 命中位置紧跟上一个命中（连续）+3；
/// - 命中在文件名段（最后一个 `/` 之后）+6，文件名首字符命中 +8；
/// - 命中在路径分隔符之后（词首）+4；
/// - 查询越短、路径越短越靠前（同分时短路径优先）。
int quickOpenScore(String path, String query) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return 0;
  final lower = path.toLowerCase();
  final nameStart = lower.lastIndexOf('/') + 1;
  var qi = 0;
  var score = 0;
  var lastHit = -2;
  for (var i = 0; i < lower.length && qi < q.length; i++) {
    if (lower[i] != q[qi]) continue;
    if (path[i] == query[qi]) score += 1;
    if (i == lastHit + 1) score += 3;
    if (i >= nameStart) score += 6;
    if (i == nameStart) score += 8;
    if (i == 0 || path[i - 1] == '/' || path[i - 1] == '_' || path[i - 1] == '-') {
      score += 4;
    }
    lastHit = i;
    qi++;
  }
  if (qi < q.length) return -1;
  // 短路径/短文件名略优：避免 `a/b/c/main.dart` 一直压过 `main.dart`。
  score -= path.length ~/ 8;
  score -= (path.lastIndexOf('/') + 1) ~/ 4;
  return score;
}

/// 组合匹配：空 query 时先给 [recent]（最近打开，按传入顺序），再用路径序
/// 补齐；非空时按 [quickOpenScore] 降序，同分按路径字典序（结果稳定不跳）。
List<QuickOpenHit> matchQuickOpenFiles(
  List<String> files,
  String query, {
  List<String> recent = const [],
  int limit = 60,
}) {
  if (limit <= 0) return const [];
  final q = query.trim();
  if (q.isEmpty) {
    final hits = <QuickOpenHit>[];
    final seen = <String>{};
    for (final path in recent) {
      if (!seen.add(path)) continue;
      hits.add(QuickOpenHit(path, 1000 - hits.length));
      if (hits.length >= limit) return hits;
    }
    for (final path in files) {
      if (!seen.add(path)) continue;
      hits.add(QuickOpenHit(path, 0));
      if (hits.length >= limit) break;
    }
    return hits;
  }
  final hits = <QuickOpenHit>[];
  for (final path in files) {
    final score = quickOpenScore(path, q);
    if (score >= 0) hits.add(QuickOpenHit(path, score));
  }
  hits.sort((a, b) {
    final byScore = b.score.compareTo(a.score);
    return byScore != 0 ? byScore : a.path.compareTo(b.path);
  });
  return hits.length > limit ? hits.sublist(0, limit) : hits;
}
