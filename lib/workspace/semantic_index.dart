import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:path/path.dart' as p;

import '../fs/workspace_fs.dart';
import '../lsp/symbol_index.dart';
import '../lsp/symbol_rules.dart';
import 'repo_map_dep_rank.dart';

/// 本地语义检索（无第三方依赖）：TF-IDF 词袋 + 余弦相似。
class SemanticDoc {
  const SemanticDoc({required this.path, required this.text});

  final String path;
  final String text;
}

class RankedDoc {
  const RankedDoc({required this.path, required this.score});

  final String path;
  final double score;
}

/// 分词：中英文混合切分，小写归一。
List<String> tokenize(String text) {
  final out = <String>[];
  final lower = text.toLowerCase();
  // 英文/数字词
  for (final m in RegExp(r'[a-z0-9_]+').allMatches(lower)) {
    final t = m.group(0)!;
    if (t.length >= 2) out.add(t);
  }
  // 中文按单字切（2 字以上才有意义，单字也保留用于短查询）
  for (final rune in lower.runes) {
    if (rune >= 0x4e00 && rune <= 0x9fff) {
      out.add(String.fromCharCode(rune));
    }
  }
  return out;
}

Map<String, double> _tfIdfVector(
  List<String> tokens,
  Map<String, double> idf,
) {
  final tf = <String, int>{};
  for (final t in tokens) {
    tf[t] = (tf[t] ?? 0) + 1;
  }
  final vec = <String, double>{};
  tf.forEach((term, count) {
    final w = idf[term];
    if (w == null) return;
    vec[term] = (1 + math.log(count)) * w;
  });
  return vec;
}

double _cosine(Map<String, double> a, Map<String, double> b) {
  if (a.isEmpty || b.isEmpty) return 0;
  var dot = 0.0;
  var na = 0.0;
  var nb = 0.0;
  for (final e in a.entries) {
    na += e.value * e.value;
    final bv = b[e.key];
    if (bv != null) dot += e.value * bv;
  }
  for (final v in b.values) {
    nb += v * v;
  }
  if (na <= 0 || nb <= 0) return 0;
  return dot / (math.sqrt(na) * math.sqrt(nb));
}

/// 对 files 做 TF-IDF 余弦排序，返回按分数降序的路径列表。
List<RankedDoc> semanticRank(
  String query,
  List<SemanticDoc> files, {
  int maxResults = 20,
}) {
  final q = query.trim();
  if (q.isEmpty || files.isEmpty) return const [];
  // 文档数同样有界：千文件全量 TF-IDF 即 O(N·V) 卡顿，此前无界。
  // 现最多取前 500 文档排序，与 buildRepoMap maxFiles 同量级。
  // R5-A6 截断可见：调用方凭 truncatedForTest 知尾部未参排，
  // 不再静默以为全库已排（对标 repo_map 截断提示口径）。
  final capped = files.length > 500 ? files.sublist(0, 500) : files;
  // R8-分词有界：大文件全文分词+toSet 即内存抖动，此前无界。
  // 现单文档最多取前 20000 字符分词，与 AgentTools 8k token 预载同量级。
  final docTokens = <List<String>>[];
  final df = <String, int>{};
  for (final f in capped) {
    final clipped = f.text.length > 20000 ? f.text.substring(0, 20000) : f.text;
    final full = tokenize(clipped);
    docTokens.add(full);
    for (final t in full.toSet()) {
      df[t] = (df[t] ?? 0) + 1;
    }
  }
  final n = capped.length;
  final idf = <String, double>{};
  df.forEach((term, count) {
    idf[term] = math.log(1 + n / (count + 1));
  });
  final qVec = _tfIdfVector(tokenize(q), idf);
  final scored = <RankedDoc>[];
  for (var i = 0; i < capped.length; i++) {
    final dVec = _tfIdfVector(docTokens[i], idf);
    final score = _cosine(qVec, dVec);
    if (score > 0) scored.add(RankedDoc(path: capped[i].path, score: score));
  }
  scored.sort((a, b) => b.score.compareTo(a.score));
  if (scored.length > maxResults) return scored.sublist(0, maxResults);
  return scored;
}

/// 目录树 + 符号表摘要：复用 symbol_index 的规则做本地提取，不新增依赖。
class RepoMap {
  const RepoMap({required this.tree, required this.symbols});

  final String tree;
  final String symbols;

  @override
  String toString() => '$tree\n$symbols';
}

/// F9：repo map 默认字符预算——树/符号各半。对齐 aider map-tokens
/// （https://aider.chat/docs/config/options ）的可配预算思路：注入量有界，
/// 超预算按现有顺序（目录自上而下、符号按文件序）截断并注明，不半行切
/// （每行 "path (kind) — file:line" 保持完整语法）。
const _defaultRepoMapBudgetChars = 16000;

/// F9：按字符预算截断行列表——保留前缀（越靠前越重要），末行注明截断量。
String _truncateByBudget(List<String> lines, int budget) {
  if (budget <= 0) return '';
  final buf = StringBuffer();
  var used = 0;
  var dropped = 0;
  for (final l in lines) {
    final cost = l.length + 1;
    if (buf.isNotEmpty && used + cost > budget) {
      dropped++;
      continue;
    }
    buf.writeln(l);
    used += cost;
  }
  if (dropped > 0) {
    buf.writeln('（已按 $budget 字符预算截断，略去 $dropped 行）');
  }
  return buf.toString().trimRight();
}

const _repoMapSkipDirs = {
  '.git',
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

Future<RepoMap> buildRepoMap(
  String rootPath, {
  int maxFiles = 300,
  int maxChars = _defaultRepoMapBudgetChars,
}) async {
  final treeLines = <String>['【目录树】'];
  // I3：符号行按文件分组收集，walk 结束后按依赖图被引度重排拼接
  // （被引度降序 + 路径字典序，确定性），再交给预算截断——预算紧张时
  // 高被引文件优先保留，不再"目录靠前就保留"。
  final fileSymbolLines = <String, List<String>>{};
  final importsByFile = <String, List<String>>{};
  final seenFileRels = <String>{};
  var symbolLineCount = 0;
  final root = Directory(rootPath);
  if (!await root.exists()) return const RepoMap(tree: '', symbols: '');
  var filesSeen = 0;
  // R5-01 异步遍历：listSync/readAsStringSync在大仓/网络盘卡UI线程，
  // 改await for异步+上限bail，同目录500实体即停。
  Future<void> walk(Directory dir, String prefix, int depth) async {
    if (depth > 4 || filesSeen >= maxFiles) return;
    List<FileSystemEntity> entities;
    try {
      entities = await dir.list(followLinks: false).take(500).toList();
    } catch (_) {
      return;
    }
    entities.sort((a, b) => a.path.compareTo(b.path));
    for (final e in entities) {
      if (filesSeen >= maxFiles) return;
      final name = p.basename(e.path);
      if (e is Directory) {
        if (_repoMapSkipDirs.contains(name)) continue;
        if (name.startsWith('.') && name != '.github') continue;
        // R5-A2 目录同样过敏感门禁：此前仅文件分支判敏感，敏感目录名
        // 先入树泄漏（如 secrets/ 私钥目录名）。目录敏感即整棵跳过。
        final dirRel = p.relative(e.path, from: rootPath);
        if (WorkspaceFs.isSensitiveRelative(dirRel)) continue;
        treeLines.add('$prefix$name/');
        await walk(e, '$prefix  ', depth + 1);
      } else if (e is File) {
        final rel = p.relative(e.path, from: rootPath);
        // 敏感文件不进目录树：与 read_file/semantic_search 敏感门禁对齐，
        // 否则 repo_map 可先枚举敏感文件名再定向取内容。
        if (WorkspaceFs.isSensitiveRelative(rel)) continue;
        final relPosix = rel.replaceAll('\\', '/');
        seenFileRels.add(relPosix);
        treeLines.add('$prefix$name');
        filesSeen++;
        // 符号表满额只停符号提取，目录树继续遍历：此前在文件分支尾部
        // return 会中止整棵目录树收集，repo_map 后半棵树缺失。
        if (symbolLineCount >= 300) continue;
        try {
          final rules = rulesForExtension(p.extension(name).toLowerCase());
          if (rules == null) continue;
          final stat = await e.stat();
          if (stat.size <= 0 || stat.size > 256 * 1024) continue;
          // R1-B8：有界读——stat→read 间隙文件被外部替换/膨胀（日志增长/
          // Agent 写盘）时，此前 readAsString 全量进主 isolate（OOM/UI 卡顿）。
          // RandomAccessFile.read 上限 256KB，读满即说明已超限（stat 预检后
          // 又膨胀），跳过该文件，与 stat 预检同口径。
          final raf = await e.open();
          List<int> bytes;
          try {
            bytes = await raf.read(256 * 1024);
          } finally {
            try {
              await raf.close();
            } catch (_) {}
          }
          if (bytes.length > 256 * 1024) continue;
          final text = utf8.decode(bytes, allowMalformed: true);
          final syms = extractSymbols(
            filePath: e.path,
            source: text,
            rules: rules,
          );
          if (syms.isNotEmpty) {
            // 全局 300 行钳制保持既有大仓口径：room 不足只取前缀行。
            final room = 300 - symbolLineCount;
            if (room > 0) {
              final lines = <String>[
                for (final s in syms.take(8).take(room))
                  '${s.name} (${s.kind.name}) — $relPosix:${s.line + 1}',
              ];
              fileSymbolLines[relPosix] = lines;
              symbolLineCount += lines.length;
            }
          }
          // I3：import 目标解析与符号提取共用同一读取窗口，不二次读盘。
          final targets = extractImportTargets(
            p.extension(name).toLowerCase(),
            text,
          );
          if (targets.isNotEmpty) importsByFile[relPosix] = targets;
        } catch (_) {}
      }
    }
  }

  await walk(root, '', 0);
  // I3：文件依赖图（A import B 则 B 被引 +1，同对去重）→ 被引度降序 +
  // 路径字典序重排符号表，预算截断即保高被引文件。knownFiles 用仓内
  // 全部已枚举文件（含未读内容的）——import 目标命中才算仓内边。
  final inbound = countInboundRefs(importsByFile, seenFileRels);
  final symbolLines = <String>['【符号表】'];
  for (final f in rankFilesByRefs(fileSymbolLines.keys, inbound)) {
    symbolLines.addAll(fileSymbolLines[f]!);
  }
  // F9：字符预算截断（树/符号各半）——此前 take(320)/take(300) 是行数
  // 硬顶，长路径/长符号名一行即可几百字符，注入体积不可预期。按预算截断
  // 后每行仍完整（不破坏语法），末行注明截断量。
  final half = (maxChars <= 0 ? _defaultRepoMapBudgetChars : maxChars) ~/ 2;
  return RepoMap(
    tree: _truncateByBudget(treeLines, half),
    symbols: _truncateByBudget(symbolLines, half),
  );
}
