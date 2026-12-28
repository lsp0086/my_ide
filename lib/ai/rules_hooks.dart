import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../version/checkpoint_store.dart' show CheckpointStore;
import 'remote_channel.dart' show clipRunes;

/// 多级项目规则：全局 ~/.my_ide/AGENTS.md + 工作区根 AGENTS.md/AGENT.md
/// + .my_ide/rules/**/*.md（I2 递归多文件）+ 子目录 AGENTS.md（B7 分层合并）。
/// 规则文件按相对路径排序拼接（每段 `## <相对路径>` 小标题）；
/// 规则目录有内容时整体走 8K 总预算保序截断，无规则内容时单文件 8K 截断。
/// C5（最小可用）：支持 Cursor 式 frontmatter（description/globs/alwaysApply），
/// 按当前改动文件路径做自动挂载过滤——alwaysApply 或无 globs 的常驻，
/// 有 globs 的仅命中改动文件/用户消息路径时挂载；无改动文件时全量挂载保兼容。
/// B7（Cline/Continue 规则生态分层口径）：三级 AGENTS.md 合并——
/// ①全局级（~/.my_ide/AGENTS.md，常驻；显式 paths: 时按改动文件过滤）；
/// ②项目级（根 AGENTS.md，既有行为不变；显式 paths: 时过滤）；
/// ③子目录级（根下 AGENTS.md，目录作用域语义：位于任一改动文件的祖先
/// 目录链即挂载；显式 paths: 命中即挂载，可跨目录生效）。子目录级依赖
/// 改动文件上下文，无上下文不挂载（根/全局不受影响=与旧单文件共存）。
/// S4-3：fail-closed 拒读符号链接——规则文件随克隆仓库落地，
/// `.my_ide/rules/x.md -> /etc/passwd`、`AGENTS.md -> 区外` 等链接会把
/// 区外文件内容注入每轮 prompt。目录列举不跟随链接，读取前链接探测
/// 命中即拒读（debugPrint 一行可观测）。
bool _isSymlink(String path) {
  try {
    return FileSystemEntity.typeSync(path, followLinks: false) ==
        FileSystemEntityType.link;
  } catch (_) {
    // 探测异常按可疑处理（fail-closed），调用方拒读。
    return true;
  }
}

void _debugRefuseSymlink(String path) {
  // debugPrint 一行可观测；规则加载属低频路径，不引入日志依赖。
  debugPrint('[rules] 拒读符号链接规则文件：$path');
}

/// B7：测试注入——全局级规则的 home 目录覆盖（默认取环境变量 HOME/
/// USERPROFILE）。
@visibleForTesting
String? rulesHomeOverrideForTest;

/// B7：全局级 AGENTS.md 绝对路径（home 不可得返回 null=跳过全局级）。
String? _globalAgentsPath() {
  final home = rulesHomeOverrideForTest ??
      Platform.environment['HOME'] ??
      Platform.environment['USERPROFILE'];
  if (home == null || home.trim().isEmpty) return null;
  return p.join(home, '.my_ide', 'AGENTS.md');
}

/// 单个规则文件装载：链接拒读 + 1MB 门禁 + frontmatter 解析。
/// 返回 (parsed, text)；文件不可用返回 null。
Future<_ParsedRule?> _loadRuleFile(String path) async {
  try {
    final f = File(path);
    if (!await f.exists()) return null;
    // S4-3：链接拒读（fail-closed）。
    if (_isSymlink(path)) {
      _debugRefuseSymlink(path);
      return null;
    }
    final stat = await f.stat();
    if (stat.type == FileSystemEntityType.directory) return null;
    // 先判大小再读：GB 级规则文件此前全量进内存，与补丁 1MB 门禁同口径。
    // 有界读（单 openRead 句柄内判大+读）：预检后裸 readAsString 的 TOCTOU
    // 窗口内文件被涨大即全量进内存；null=超 1MB 跳过。
    final bytes = await CheckpointStore.readFileBounded(f, 1024 * 1024);
    if (bytes == null) return null;
    final text = utf8.decode(bytes).trim();
    if (text.isEmpty) return null;
    return _parseRuleFrontmatter(text);
  } catch (_) {
    return null;
  }
}

/// 读一个常驻规则文件（无 paths frontmatter 或 paths 命中时注入）。
/// [enforcePaths]：true 时显式 paths: 命中失败即不注入（B7 全局/项目级
/// 可选 paths 过滤；false 维持 C5 既有口径——规则片段层处理）。
/// 返回文件是否成功装载（供"命中主文件则不走回退"判定——显式 paths
/// 过滤不改装载事实，避免 AGENTS.md 过滤后回退误注入旧文件）。
Future<bool> _addStandingRule(
  List<String> parts,
  String path, {
  required List<String> changedFiles,
  required bool enforcePaths,
  String? labelPrefix,
}) async {
  final parsed = await _loadRuleFile(path);
  if (parsed == null) return false;
  // B7：显式 paths: 过滤——命中失败即不注入（无 paths 常驻不变）。
  // D4：alwaysApply 显式声明常驻的规则不被 paths 过滤挡下（Cursor 式
  // 语义；此前根/全局 AGENTS.md 的 alwaysApply 与 .my_ide/rules 片段
  // 层语义分裂）。
  if (enforcePaths &&
      !parsed.alwaysApply &&
      parsed.globs.isNotEmpty &&
      changedFiles.isNotEmpty &&
      !_ruleGlobsHit(parsed.globs, changedFiles)) {
    return true;
  }
  final name = labelPrefix ?? p.basename(path);
  final label = parsed.description.isNotEmpty
      ? '【$name：${parsed.description}】'
      : '【$name】';
  parts.add('$label\n${_truncate(parsed.body)}');
  return true;
}

/// 手写任务清单文档发现：候选按优先级首个存在者。
/// ① 既有轻量清单：`.my_ide/todo.md` / `TODO.md` / `todo.md` / `TASKS.md`；
/// ② 中文任务清单文档（用户项目常见写法）：根目录或一层文档目录下的
///    `任务清单.md` / `TASKS.md`（如 `my_ide_readme/任务清单.md`）——
///    这类文档同时承载「# 执行流程 / # 最终检查项 / # 任务清单」三段契约，
///    之前只在根目录找 TODO.md，文档放在子目录时整份契约都没进 prompt，
///    模型自然不知道要把清单写回文件、也没按执行流程走。
Future<String?> findTaskChecklistDoc(String rootPath) async {
  if (rootPath.isEmpty) return null;
  final direct = <String>[
    p.join(rootPath, '.my_ide', 'todo.md'),
    p.join(rootPath, 'TODO.md'),
    p.join(rootPath, 'todo.md'),
    p.join(rootPath, 'TASKS.md'),
    p.join(rootPath, '任务清单.md'),
  ];
  for (final path in direct) {
    if (await File(path).exists()) return path;
  }
  // 一层目录扫描：文档常放 docs/ my_ide_readme/ 等；跳过重目录/隐藏目录。
  const names = <String>['任务清单.md', 'TASKS.md', 'TODO.md'];
  try {
    await for (final e in Directory(rootPath).list(followLinks: false)) {
      if (e is! Directory) continue;
      final base = p.basename(e.path);
      if (base.startsWith('.') || _ruleSkipDirNames.contains(base)) continue;
      for (final name in names) {
        final candidate = p.join(e.path, name);
        if (await File(candidate).exists()) return candidate;
      }
    }
  } catch (_) {}
  return null;
}

/// 一级标题是否为指定段名（容忍行尾空白）。
bool isTopLevelSectionHeading(String line, String title) =>
    line.trimRight() == '# $title';

/// 返回所有同名一级标题的行号；同名段重复时调用方需要显式决定取哪一段。
List<int> topLevelSectionHeadingIndexes(String body, String title) {
  final lines = body.split('\n');
  return [
    for (var i = 0; i < lines.length; i++)
      if (isTopLevelSectionHeading(lines[i], title)) i,
  ];
}

/// 按一级标题切段：`{"执行流程": [...], ...}`（标题名去掉 `# ` 前缀）。
///
/// 同名标题（历史模板或模型误补丁可能产生两个 `# 任务清单`）不能再用
/// “后段覆盖前段”的 Map 赋值，否则系统提示只看到末尾空段，而 todo marker
/// 可能镜像在第一段。这里按文档顺序合并所有同名段，保留全部内容。
Map<String, List<String>> _splitTopSections(String body) {
  final out = <String, List<String>>{};
  final sectionHasBody = <String>{};
  String? current;
  for (final line in body.split('\n')) {
    if (line.startsWith('# ')) {
      current = line.substring(2).trim();
      final lines = out.putIfAbsent(current, () => <String>[]);
      if (sectionHasBody.contains(current) &&
          lines.isNotEmpty &&
          lines.last.trim().isNotEmpty) {
        lines.add('');
      }
      continue;
    }
    final key = current;
    if (key != null) {
      out[key]!.add(line);
      if (line.trim().isNotEmpty) sectionHasBody.add(key);
    }
  }
  return out;
}

String _joinSection(Map<String, List<String>> sections, String name, int cap) {
  final lines = sections[name];
  if (lines == null) return '';
  final text = lines.join('\n').trim();
  if (text.isEmpty) return '';
  return text.runes.length <= cap ? text : '${clipRunes(text, cap)}\n…（该段过长已截断，需要时用 read_file 读全文）';
}

/// 任务清单文档注入：轻量清单整份注入；带「# 执行流程」的契约文档按段
/// 注入（执行流程/最终检查项/h 任务清单/迭代规则），并把「结果必须写回
/// 该文件」写成硬约束——这是用户反复强调的口径：清单要落文件，不能只
/// 留在对话里，也不能拿跑测试代替。
Future<void> _addTodoChecklist(List<String> parts, String rootPath) async {
  final path = await findTaskChecklistDoc(rootPath);
  if (path == null) return;
  final parsed = await _loadRuleFile(path);
  if (parsed == null) return;
  final body = parsed.body;
  final sections = _splitTopSections(body);
  final rel = p.relative(path, from: rootPath);
  if (!sections.containsKey('执行流程') && !sections.containsKey('任务清单')) {
    parts.add('【任务清单文档 $rel】\n${_truncate(body)}');
    return;
  }
  final buffer = StringBuffer()
    ..writeln('【任务清单文档 $rel（本地可信，按此文件执行）】')
    ..writeln(
      '硬约束：本轮的问题/改进与结果必须写进本文件的 `# 任务清单` 段'
      '（edit_file/write_file 追加条目与勾选状态），写进文件才算落盘；'
      '对话里的清单、todo_write 的过程清单都不能替代文件写入。',
    )
    ..writeln('执行顺序固定：① 迭代规则（结果写回 `# 任务清单`）→ ② 逐项执行 `# 任务清单` → ③ `# 最终检查项`。');
  final flow = _joinSection(sections, '执行流程', 2000);
  if (flow.isNotEmpty) buffer.writeln('\n# 执行流程\n$flow');
  final finalCheck = _joinSection(sections, '最终检查项', 2000);
  if (finalCheck.isNotEmpty) buffer.writeln('\n# 最终检查项\n$finalCheck');
  // 任务清单段上限 8K：清单是每轮执行的主体，4000 会把靠后的分区
  //（如「五、…」）整段截掉，agent 只看到前半截清单。
  final list = _joinSection(sections, '任务清单', 8000);
  buffer.writeln(
    list.isEmpty ? '\n# 任务清单\n（空——本轮新条目直接追加到该段）' : '\n# 任务清单\n$list',
  );
  final rules = _joinSection(sections, '迭代规则', 3000);
  if (rules.isNotEmpty) buffer.writeln('\n# 迭代规则\n$rules');
  parts.add(buffer.toString().trim());
}

/// B7：子目录级 AGENTS.md 发现（有界）——只走改动文件的祖先目录链 +
/// 限深扫描（跳过重目录与隐藏目录）。返回待挂载的绝对路径清单
/// （浅→深，同深按路径字典序）。
const Set<String> _ruleSkipDirNames = {
  '.git',
  '.my_ide',
  '.dart_tool',
  'node_modules',
  'build',
  'dist',
  'target',
  '.venv',
  '__pycache__',
};

Future<List<String>> _discoverSubdirAgents({
  required String rootPath,
  required List<String> changedFiles,
}) async {
  final found = <String>{};
  // ①祖先目录链：改动文件相对路径逐级向上到根（不含根自身）。
  // 路径任一段命中重目录/隐藏目录即整链跳过（与限深扫描同口径，
  // 依赖内 AGENTS.md 不注入）。
  for (final raw in changedFiles) {
    try {
      final abs = p.normalize(p.join(rootPath, raw));
      // 区外路径不参与祖先链（目录作用域只在工作区内）。
      if (!p.isWithin(rootPath, abs)) continue;
      var dir = p.dirname(abs);
      final relDir = p.relative(dir, from: rootPath);
      final segs = relDir.split(p.separator);
      final blocked = segs.any(
        (s) => s.startsWith('.') || _ruleSkipDirNames.contains(s),
      );
      if (blocked) continue;
      var depth = 0;
      while (p.isWithin(rootPath, dir) && depth < 8) {
        final candidate = p.join(dir, 'AGENTS.md');
        if (File(candidate).existsSync()) found.add(candidate);
        dir = p.dirname(dir);
        depth++;
      }
    } catch (_) {}
  }
  // ②限深扫描：捕获带显式 paths: frontmatter 的子目录规则（跨目录生效）。
  const skipNames = _ruleSkipDirNames;
  Future<void> walk(String dir, int depth) async {
    if (depth > 4) return;
    List<FileSystemEntity> entries;
    try {
      entries = await Directory(dir).list(followLinks: false).toList();
    } catch (_) {
      return;
    }
    for (final e in entries) {
      if (_isSymlink(e.path)) continue;
      final name = p.basename(e.path);
      if (name.startsWith('.')) continue;
      if (e is Directory) {
        if (skipNames.contains(name)) continue;
        await walk(e.path, depth + 1);
      } else if (e is File && name == 'AGENTS.md') {
        found.add(e.path);
      }
    }
  }

  await walk(rootPath, 0);
  final ordered = found.toList()
    ..sort((a, b) {
      final da = p.relative(a, from: rootPath).split(p.separator).length;
      final db = p.relative(b, from: rootPath).split(p.separator).length;
      if (da != db) return da.compareTo(db);
      return a.compareTo(b);
    });
  return ordered;
}

Future<String> loadRules(String? rootPath, {List<String>? changedFiles}) async {
  if (rootPath == null || rootPath.isEmpty) return '';
  final parts = <String>[];
  final touched = changedFiles ?? const <String>[];
  // 任务清单优先：工作区手写待办 md 最先注入，作为本轮工作的首要指引
  // （先于全局/项目规则）。候选按优先级取首个存在者。
  await _addTodoChecklist(parts, rootPath);
  // B7 ①全局级：~/.my_ide/AGENTS.md（常驻；显式 paths: 时按改动文件过滤）。
  final globalPath = _globalAgentsPath();
  if (globalPath != null) {
    await _addStandingRule(
      parts,
      globalPath,
      changedFiles: touched,
      enforcePaths: true,
      labelPrefix: '全局规则',
    );
  }
  // B7 ②项目级：根 AGENTS.md/AGENT.md（既有行为不变；显式 paths: 时过滤）。
  var hitPrimary = false;
  for (final name in const ['AGENTS.md', 'AGENT.md']) {
    final loaded = await _addStandingRule(
      parts,
      p.join(rootPath, name),
      changedFiles: touched,
      enforcePaths: true,
    );
    if (loaded) {
      hitPrimary = true;
      break;
    }
  }
  // C1 开源回退：AGENTS 缺失时按序取首个存在者（CLAUDE/.cursorrules/.windsurfrules），
  // 8K 截断，只当参考不执行（与 AGENTS 同口径）。
  if (!hitPrimary) {
    for (final name in const ['CLAUDE.md', '.cursorrules', '.windsurfrules']) {
      final loaded = await _addStandingRule(
        parts,
        p.join(rootPath, name),
        changedFiles: touched,
        enforcePaths: false,
      );
      if (loaded) break;
    }
  }
  try {
    final dir = Directory(p.join(rootPath, '.my_ide', 'rules'));
    if (await dir.exists()) {
      // S4-3：规则目录本身是链接同样拒读——`rules -> 区外` 会把整棵
      // 区外目录树当规则注入。
      if (_isSymlink(dir.path)) {
        _debugRefuseSymlink(dir.path);
        return parts.join('\n\n').trim();
      }
      // I2：递归收集（子目录含 *.md），每段 `## <相对路径>` 小标题。
      final segments = await _collectRulesDirSegments(
        rulesDir: dir.path,
        changedFiles: touched,
      );
      if (segments.isNotEmpty) {
        parts.addAll(segments);
      }
    }
  } catch (_) {}
  // B7 ③子目录级：根下 AGENTS.md——祖先目录链命中即挂载（目录作用域），
  // 显式 paths: 命中即挂载（可跨目录）；无改动文件上下文不挂载。
  if (touched.isNotEmpty) {
    try {
      final candidates = await _discoverSubdirAgents(
        rootPath: rootPath,
        changedFiles: touched,
      );
      for (final path in candidates) {
        final rel = p.relative(path, from: rootPath);
        if (rel == 'AGENTS.md' || rel == 'AGENT.md') continue; // 根级已注入
        final parsed = await _loadRuleFile(path);
        if (parsed == null) continue;
        final onChain = _onAncestorChainOfAny(
          rulePath: path,
          rootPath: rootPath,
          changedFiles: touched,
        );
        final pathsHit = parsed.globs.isNotEmpty &&
            _ruleGlobsHit(parsed.globs, touched);
        // 挂载条件：祖先链（目录作用域）或显式 paths 命中；
        // 显式 paths 存在且未命中时不因祖先链误挂（显式声明优先）。
        // D4：alwaysApply 常驻优先于 paths 过滤（与 _addStandingRule 及
        // .my_ide/rules 片段层 alwaysApply 口径对齐）。
        final mount = parsed.alwaysApply
            ? true
            : (parsed.globs.isNotEmpty ? pathsHit : onChain);
        if (!mount) continue;
        final label = parsed.description.isNotEmpty
            ? '【子目录规则 $rel：${parsed.description}】'
            : '【子目录规则 $rel】';
        parts.add('$label\n${_truncate(parsed.body)}');
      }
    } catch (_) {}
  }
  // D2：8K 总预算对多段场景无条件生效——原实现仅在 .my_ide/rules 有内容
  // 时才走总预算，纯子目录 AGENTS.md 场景（无 rules 目录）下每段各自
  // 上限 8K、N 段可达数十万字符，越权上下文膨胀并放大规则注入面。
  // 单段（仅根 AGENTS.md）时该段已被 _truncate 单独钳到 8K，再走总
  // 预算会二次截断改口径，故保持原样（行为与历史一致）。
  if (parts.length <= 1) return parts.join('\n\n').trim();
  return _capPartsByTotalBudget(parts).join('\n\n').trim();
}

/// I2（Cline/Roo 规则目录化）：.my_ide/rules 递归收集 *.md——按相对路径
/// 排序，每段以 `## <相对路径>` 小标题开头。符号链接文件/子目录一律跳过
/// （复用 _isSymlink fail-closed，不跟随不递归）；单文件 1MB 门禁；
/// frontmatter globs 仍按改动文件过滤（无改动上下文时全量挂载）。
Future<List<String>> _collectRulesDirSegments({
  required String rulesDir,
  required List<String> changedFiles,
}) async {
  final found = <String>[];
  Future<void> walk(String dir) async {
    List<FileSystemEntity> entries;
    try {
      entries = await Directory(dir).list(followLinks: false).toList();
    } catch (_) {
      return;
    }
    for (final e in entries) {
      // S4-3：链接文件/链接子目录均不注入、不递归。
      if (_isSymlink(e.path)) continue;
      if (e is Directory) {
        await walk(e.path);
      } else if (e is File && p.extension(e.path).toLowerCase() == '.md') {
        found.add(e.path);
      }
    }
  }

  await walk(rulesDir);
  found.sort(
    (a, b) => p
        .relative(a, from: rulesDir)
        .compareTo(p.relative(b, from: rulesDir)),
  );
  final segments = <String>[];
  for (final f in found) {
    try {
      // 规则片段同样先判大小：目录内大 md 此前全量读入再截断。有界读
      // （单 openRead 句柄内判大+读）消除预检后裸 readAsString 的 TOCTOU
      // 窗口；null=超 1MB 跳过。
      final bytes = await CheckpointStore.readFileBounded(
          File(f), 1024 * 1024);
      if (bytes == null) continue;
      final text = utf8.decode(bytes).trim();
      if (text.isEmpty) continue;
      final parsed = _parseRuleFrontmatter(text);
      // globs 过滤口径与既有规则目录一致：无改动文件上下文时全量挂载；
      // 有上下文时仅命中（alwaysApply 常驻）。
      if (changedFiles.isNotEmpty &&
          parsed.globs.isNotEmpty &&
          !parsed.alwaysApply &&
          !_ruleGlobsHit(parsed.globs, changedFiles)) {
        continue;
      }
      final rel = p.relative(f, from: rulesDir).replaceAll('\\', '/');
      segments.add('## $rel\n${parsed.body}');
    } catch (_) {}
  }
  return segments;
}

/// I2：多文件规则总预算保序裁剪——按 parts 顺序填充，当前文件在剩余预算
/// 内截断收尾，后续文件不再注入；预算内原样通过。
///
/// 预算口径：历史 8K。任务清单文档（分段注入，最多 执行流程2K+检查项2K+
/// 清单8K+迭代规则3K）自己就能吃掉 9K 以上，8K 总预算会把后面的根
/// `AGENTS.md` 拦腰截断——用户最看重的「分文件测试」等硬约定正好落在
/// 尾部时根本进不了 prompt（实测 AGENTS.md 末节丢失）。放宽到 20K：
/// 规则总注入仍远小于上下文，换来「清单 + 根规则」完整可见。
const int _rulesTotalBudget = 20000;

List<String> _capPartsByTotalBudget(
  List<String> parts, {
  int budget = _rulesTotalBudget,
}) {
  final out = <String>[];
  var used = 0;
  for (final part in parts) {
    final sep = out.isEmpty ? 0 : 2; // 段间 '\n\n'
    final remain = budget - used - sep;
    if (remain <= 0) break;
    final len = part.runes.length;
    if (len <= remain) {
      out.add(part);
      used += sep + len;
    } else {
      out.add('${clipRunes(part, remain)}\n…（规则过长已截断）');
      break;
    }
  }
  return out;
}

/// B7：规则文件是否位于任一改动文件的祖先目录链上（目录作用域判定）。
bool _onAncestorChainOfAny({
  required String rulePath,
  required String rootPath,
  required List<String> changedFiles,
}) {
  final ruleDir = p.dirname(rulePath);
  for (final raw in changedFiles) {
    try {
      final abs = p.normalize(p.join(rootPath, raw));
      final dir = p.dirname(abs);
      if (dir == ruleDir || p.isWithin(ruleDir, dir)) return true;
    } catch (_) {}
  }
  return false;
}

String _truncate(String text) {
  const maxLen = 8000;
  // D17：按 rune 截断——substring 按 UTF-16 码元切，emoji/扩展区中文落
  // 8000 边界即被拦腰切成代理对乱码进每轮 prompt。
  if (text.runes.length <= maxLen) return text;
  return '${clipRunes(text, maxLen)}\n…（规则过长已截断）';
}

/// C5：Cursor 式规则 frontmatter 解析（description/globs/alwaysApply）。
class _ParsedRule {
  const _ParsedRule({
    this.description = '',
    this.globs = const [],
    this.alwaysApply = false,
    this.body = '',
  });

  final String description;
  final List<String> globs;
  final bool alwaysApply;
  final String body;
}

_ParsedRule _parseRuleFrontmatter(String text) {
  final trimmed = text.trimLeft();
  if (!trimmed.startsWith('---')) return _ParsedRule(body: text);
  // R-FM-DELIM：结束定界要求 `---` 独占一行——此前 indexOf('\n---', 3)
  // 会命中正文里的 `---something` 行（非分隔符），frontmatter 提前截断、
  // globs/body 解析错位。
  final endMatch = RegExp(r'^---\s*$', multiLine: true).firstMatch(
    trimmed.substring(3),
  );
  if (endMatch == null) return _ParsedRule(body: text);
  final end = 3 + endMatch.start;
  final front = trimmed.substring(3, end);
  final body = trimmed.substring(3 + endMatch.end).trimLeft();
  String description = '';
  final globs = <String>[];
  var alwaysApply = false;
  // A4-8：块式列表收集状态——value 为空的 globs/glob/paths 键开启收集，
  // 后续 ` - x` / `- x` 行归并进该键列表，遇非列表行即结束。
  String? listKey;
  for (final line in front.split('\n')) {
    final t = line.trim();
    if (t.isEmpty || t.startsWith('#')) continue;
    if (listKey != null) {
      final item = RegExp(r'^-\s*(.+)$').firstMatch(t);
      if (item != null) {
        if (listKey == 'globs' || listKey == 'glob' || listKey == 'paths') {
          globs.add(
            item
                    .group(1)!
                    .trim()
                    .replaceAll('"', '')
                    .replaceAll("'", '')
                    .replaceAll('[', '')
                    .replaceAll(']', ''),
          );
        }
        continue;
      }
      listKey = null; // A4-8：非列表行 → 块式列表结束。
    }
    final idx = t.indexOf(':');
    if (idx < 0) continue;
    final key = t.substring(0, idx).trim().toLowerCase().replaceAll('_', '');
    var value =
        t.substring(idx + 1).trim().replaceAll('"', '').replaceAll("'", '');
    if (key == 'description') {
      description = value;
    } else if (key == 'globs' || key == 'glob' || key == 'paths') {
      if (value.isEmpty) {
        // A4-8：YAML 块式 `globs:\n - src/**`——value 行为空，后续列表
        // 项行归并；不再丢失 globs 致规则退化为每轮全量常驻注入。
        listKey = key;
        continue;
      }
      value = value.replaceAll('[', '').replaceAll(']', '');
      globs.addAll(
        value.split(RegExp(r'[,\s;|]+')).map((e) => e.trim()).where((e) => e.isNotEmpty),
      );
    } else if (key == 'alwaysapply') {
      alwaysApply = value.toLowerCase() == 'true' || value == '1';
    }
  }
  return _ParsedRule(
    description: description,
    globs: globs,
    alwaysApply: alwaysApply,
    body: body.isEmpty ? text : body,
  );
}

bool _ruleGlobsHit(List<String> globs, List<String> files) {
  for (final g in globs) {
    final re = _globToRegExp(g);
    if (re == null) continue;
    for (final f in files) {
      if (re.hasMatch(f.replaceAll('\\', '/'))) return true;
    }
  }
  return false;
}

RegExp? _globToRegExp(String glob) {
  final g = glob.trim().replaceAll('\\', '/');
  if (g.isEmpty) return null;
  final buf = StringBuffer();
  for (var i = 0; i < g.length; i++) {
    final c = g[i];
    if (c == '*') {
      if (i + 1 < g.length && g[i + 1] == '*') {
        buf.write('.*');
        i++;
        if (i + 1 < g.length && g[i + 1] == '/') i++;
      } else {
        buf.write('[^/]*');
      }
    } else if (c == '?') {
      buf.write('[^/]');
    } else if (r'.+()[]{}^\$|\\'.contains(c)) {
      // A15：转义集合补反斜杠——glob 里的 `\` 已在入口统一替换为 `/`，
      // 但 Windows 侧历史数据/漏网路径仍可能带 `\` 直达此处，
      // 未转义时 `\X` 被当正则转义序列，匹配语义漂移甚至 RegExp 抛错。
      buf.write('\\$c');
    } else {
      buf.write(c);
    }
  }
  // 无通配符时按子串/后缀匹配，兼容 'src/'、'.dart' 写法。
  final pattern = g.contains('*') || g.contains('?')
      ? '^$buf\$'
      : buf.toString();
  try {
    return RegExp(pattern);
  } catch (_) {
    return null;
  }
}

/// Hooks 配置结构：仅记录本地 prompt/script 路径，不执行远端。
/// 安全语义：hooks.json 随仓库克隆即落地，未经用户明示同意不得自动执行，
/// 否则打开恶意仓库并发起一轮对话即 RCE。执行前必须经用户审批
/// （Runner 侧 _runHook 弹窗确认 + sha256 钉死复核 + 审计行 + 30s 超时）。
class TurnHooks {
  const TurnHooks({this.onTurnStart, this.onFileWrite});

  /// 回合开始时的本地提示片段或脚本路径。
  final String? onTurnStart;

  /// 文件写入后的本地提示片段或脚本路径。
  final String? onFileWrite;

  bool get isEmpty =>
      (onTurnStart == null || onTurnStart!.isEmpty) &&
      (onFileWrite == null || onFileWrite!.isEmpty);

  Map<String, dynamic> toJson() => {
        if (onTurnStart != null) 'onTurnStart': onTurnStart,
        if (onFileWrite != null) 'onFileWrite': onFileWrite,
      };

  static TurnHooks fromJson(Map<String, dynamic> j) => TurnHooks(
        onTurnStart: j['onTurnStart'] as String?,
        onFileWrite: j['onFileWrite'] as String?,
      );
}

/// 从 .my_ide/hooks.json 读取本地 hooks 配置（不存在返回空）。
Future<TurnHooks> loadHooks(String? rootPath) async {
  if (rootPath == null || rootPath.isEmpty) return const TurnHooks();
  try {
    final f = File(p.join(rootPath, '.my_ide', 'hooks.json'));
    // F7：拒符号链接 hooks.json——loadRules 对软链规则文件 fail-closed
    // （S4-3），hooks 元数据读取此前不设防：.my_ide/hooks.json -> 区外
    // 文件会被跟随读出（hook 真正执行仍过 _runHook 路径门禁，但读取
    // 来源与 loadRules 口径不一致）。命中软链即返回空配置。
    if (await Link(f.path).exists()) return const TurnHooks();
    if (!await f.exists()) return const TurnHooks();
    // R-HOOKS-SIZE：1MB 门禁与 loadRules 同口径——此前无门禁，超大
    // hooks.json 无上限全量进内存（配置为本地小文件，1MB 门禁足够）。
    // 有界读（单 openRead 句柄内判大+读）消除预检后裸 readAsString 的
    // TOCTOU 窗口；null=超 1MB 按空配置。
    final bytes = await CheckpointStore.readFileBounded(f, 1024 * 1024);
    if (bytes == null) return const TurnHooks();
    final text = utf8.decode(bytes);
    if (text.trim().isEmpty) return const TurnHooks();
    // 轻量解析：只取两个字符串字段，避免引入新依赖。
    final out = <String, String>{};
    for (final key in const ['onTurnStart', 'onFileWrite']) {
      final m = RegExp('"$key"\\s*:\\s*"((?:[^"\\\\]|\\\\.)*)"').firstMatch(text);
      if (m != null) out[key] = _jsonUnescape(m.group(1) ?? '');
    }
    return TurnHooks(
      onTurnStart: out['onTurnStart'],
      onFileWrite: out['onFileWrite'],
    );
  } catch (_) {
    return const TurnHooks();
  }
}

/// F7：JSON 字符串值标准反转义——正则捕得的是原始转义序列，此前
/// `\"`/`\uXXXX` 按字面留在 hook 路径里（与标准 JSON 解析语义有偏差），
/// 含反斜杠的 Windows 路径 hooks 会被解析成错误路径。
String _jsonUnescape(String s) {
  if (!s.contains('\\')) return s;
  final buf = StringBuffer();
  for (var i = 0; i < s.length; i++) {
    final c = s[i];
    if (c != '\\' || i + 1 >= s.length) {
      buf.write(c);
      continue;
    }
    final n = s[i + 1];
    switch (n) {
      case '"':
        buf.write('"');
        i++;
      case '\\':
        buf.write('\\');
        i++;
      case '/':
        buf.write('/');
        i++;
      case 'n':
        buf.write('\n');
        i++;
      case 'r':
        buf.write('\r');
        i++;
      case 't':
        buf.write('\t');
        i++;
      case 'b':
        buf.write('\b');
        i++;
      case 'f':
        buf.write('\f');
        i++;
      case 'u':
        if (i + 5 < s.length) {
          final hex = s.substring(i + 2, i + 6);
          final code = int.tryParse(hex, radix: 16);
          if (code != null) {
            // A4-9：合法代理对合并解码——\uD83D\uDE00 此前逐个解码成孤立
            // 代理出乱码。高代理 D800-DBFF 后紧跟 \uDC00-DFFF 低代理时
            // 合并为一个 rune；不成对保持原逐个解码行为。
            if (code >= 0xD800 &&
                code <= 0xDBFF &&
                i + 11 < s.length &&
                s[i + 6] == '\\' &&
                s[i + 7] == 'u') {
              final low = int.tryParse(s.substring(i + 8, i + 12), radix: 16);
              if (low != null && low >= 0xDC00 && low <= 0xDFFF) {
                buf.write(String.fromCharCode(
                  0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00),
                ));
                i += 11;
                continue;
              }
            }
            buf.write(String.fromCharCode(code));
            i += 5;
            continue;
          }
        }
        buf.write(c);
      default:
        buf.write(c);
    }
  }
  return buf.toString();
}
