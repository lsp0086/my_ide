import 'package:path/path.dart' as p;

/// I3：repo map 文件依赖图排序（来源 aider repo map
/// https://aider.chat/docs/repomap.html ；采纳其"被引用多的文件更重要"
/// 排序思想，纯本地启发式，不引入 tree-sitter 依赖）。
///
/// 在既有 buildRepoMap 字符预算顺序截断（_truncateByBudget）之上叠加：
/// walk 顺带解析各文件 import 目标（[extractImportTargets]）→ 归一为仓内
/// 相对路径（[resolveImportTarget]，解析不出/仓外目标不计边）→ 文件引用边
/// 计数（[countInboundRefs]，A import B 则 B 被引 +1，同对文件去重）→
/// 被引度降序 + 相对路径字典序（[rankFilesByRefs]）后再做预算裁剪。
/// 同分按路径字典序、解析与计数均为纯函数——同输入恒同输出，大仓注入
/// token 稳定、可快照。
///
/// 边界口径：
/// - 仅统计仓内文件间的边：`dart:`/`package:`/裸包名（npm/pip/go 模块
///   路径）等仓外目标解析为 null，不参与计数；
/// - 单文件多次 import 同一目标按一条边计（防重复 import 刷分）；
/// - import 解析只复用 buildRepoMap 既有读取窗口（有符号规则的文件），
///   不二次读盘、不扩大读取面。

/// 按扩展名解析源码中的 import/依赖目标串。返回原始目标串列表（未归一）。
/// 无规则扩展名返回空。行级剥离注释后逐条正则捕获，字符串字面量中的
/// 示例代码可能误报，但经 [resolveImportTarget] 的仓内文件交集过滤后
/// 误报天然被抑制。
List<String> extractImportTargets(String extension, String source) {
  final patterns = _importPatterns[extension.toLowerCase()];
  if (patterns == null || patterns.isEmpty) return const [];
  final out = <String>[];
  for (final raw in source.split('\n')) {
    var line = raw;
    // 行级注释剥离（:// 与 URL/协议不误伤）。
    final slash = line.indexOf('//');
    if (slash >= 0 && !line.contains('://')) {
      line = line.substring(0, slash);
    }
    final hash = line.indexOf('#');
    if (hash >= 0) {
      final ext = extension.toLowerCase();
      final hashIsComment = ext == '.py' ||
          ext == '.rb' ||
          (ext != '.c' &&
              ext != '.h' &&
              ext != '.cpp' &&
              ext != '.hpp' &&
              ext != '.cc' &&
              ext != '.hh' &&
              ext != '.cxx');
      if (hashIsComment) line = line.substring(0, hash);
    }
    if (line.trim().isEmpty) continue;
    for (final pattern in patterns) {
      for (final m in pattern.allMatches(line)) {
        final g = m.group(1);
        if (g != null && g.isNotEmpty) out.add(g);
      }
    }
  }
  return out;
}

final _importPatterns = <String, List<RegExp>>{
  '.dart': [
    RegExp(r'''(?:^|\s)(?:import|export|part)\s+['"]([^'"]+)['"]'''),
  ],
  '.ts': _jsLikePatterns,
  '.tsx': _jsLikePatterns,
  '.js': _jsLikePatterns,
  '.jsx': _jsLikePatterns,
  '.mjs': _jsLikePatterns,
  '.cjs': _jsLikePatterns,
  '.vue': _jsLikePatterns,
  '.py': [
    RegExp(r'^\s*from\s+([.\w]+)\s+import\b'),
    RegExp(r'^\s*import\s+([.\w]+)'),
  ],
  '.java': [_dottedImport],
  '.kt': [_dottedImport],
  '.c': [RegExp(r'#\s*include\s+"([^"]+)"')],
  '.h': [RegExp(r'#\s*include\s+"([^"]+)"')],
  '.cpp': [RegExp(r'#\s*include\s+"([^"]+)"')],
  '.hpp': [RegExp(r'#\s*include\s+"([^"]+)"')],
  '.cc': [RegExp(r'#\s*include\s+"([^"]+)"')],
  '.hh': [RegExp(r'#\s*include\s+"([^"]+)"')],
  '.cxx': [RegExp(r'#\s*include\s+"([^"]+)"')],
  '.rs': [
    RegExp(r'^\s*mod\s+(\w+)\s*;'),
    RegExp(r'^\s*use\s+((?:crate|self|super)::[\w:]+)'),
  ],
  '.rb': [RegExp(r'''^\s*require_relative\s+['"]([^'"]+)['"]''')],
  '.php': [
    RegExp(r'''(?:require|include)(?:_once)?\s*\(?\s*['"]([^'"]+)['"]'''),
  ],
};

final _jsLikePatterns = [
  RegExp(r'''import\s+(?:[\w*{}\s,$]+\s+from\s+)?['"]([^'"]+)['"]'''),
  RegExp(r'''import\(\s*['"]([^'"]+)['"]'''),
  RegExp(r'''require\(\s*['"]([^'"]+)['"]\s*\)'''),
];

final _dottedImport = RegExp(r'^\s*import\s+(?:static\s+)?([\w.]+)\s*;');

/// 把 import 目标串归一为仓内相对路径（posix 分隔）。返回 null 表示
/// 仓外/不可解析目标（不参与依赖图）。[knownFiles] 为仓内已枚举文件的
/// posix 相对路径集合——仅当候选路径命中该集合才返回（宁缺毋滥）。
String? resolveImportTarget(
  String fromRel,
  String target,
  Set<String> knownFiles,
) {
  if (target.isEmpty) return null;
  final from = _posix(fromRel);
  final t = target.trim();
  final ext = p.posix.extension(from).toLowerCase();
  final fromDir = p.posix.dirname(from);

  /// 候选逐一比对 knownFiles；无扩展候选自动补常见后缀。
  String? hit(List<String> candidates) {
    for (final c in candidates) {
      final norm = p.posix.normalize(c);
      if (knownFiles.contains(norm)) return norm;
    }
    return null;
  }

  List<String> withExts(String base, List<String> exts) => [
        base,
        for (final e in exts) '$base$e',
      ];

  switch (ext) {
    case '.dart':
      // dart:/package: 是仓外包目标；相对 import 相对当前文件目录。
      if (t.startsWith('dart:') || t.startsWith('package:')) return null;
      return hit(withExts(p.posix.normalize(p.posix.join(fromDir, t)), const [
        '.dart',
      ]));
    case '.ts':
    case '.tsx':
    case '.js':
    case '.jsx':
    case '.mjs':
    case '.cjs':
    case '.vue':
      const jsExts = ['.ts', '.tsx', '.js', '.jsx', '.mjs', '.cjs', '.d.ts'];
      if (t.startsWith('./') || t.startsWith('../')) {
        final base = p.posix.normalize(p.posix.join(fromDir, t));
        return hit([
          ...withExts(base, jsExts),
          for (final e in jsExts) p.posix.join(base, 'index$e'),
        ]);
      }
      // @/ 与 ~/ 常见别名：去前缀从仓根尝试；其余裸名视为 npm 包（仓外）。
      if (t.startsWith('@/') || t.startsWith('~/')) {
        final base = p.posix.normalize(t.substring(2));
        return hit([
          ...withExts(base, jsExts),
          for (final e in jsExts) p.posix.join(base, 'index$e'),
        ]);
      }
      return null;
    case '.py':
      // 相对导入：前导点 n 个 → 从当前包目录回退 n-1 级；绝对模块
      // （无前导点）从仓根解析（sys.path 口径）。
      var dots = 0;
      while (dots < t.length && t.codeUnitAt(dots) == 0x2e) {
        dots++;
      }
      final modulePath = t.substring(dots).replaceAll('.', '/');
      var base = dots == 0 ? '' : fromDir;
      for (var i = 1; i < dots; i++) {
        base = p.posix.dirname(base);
      }
      if (modulePath.isNotEmpty) {
        base = base.isEmpty ? modulePath : p.posix.join(base, modulePath);
      }
      return hit([
        '$base.py',
        p.posix.join(base, '__init__.py'),
      ]);
    case '.java':
    case '.kt':
      // a.b.C → a/b/C.<ext>（com.x.y.Foo 最后段为类名）。
      final fileBase = t.replaceAll('.', '/');
      return hit(withExts(fileBase, [ext]));
    case '.rs':
      // mod x; → 同目录 x.rs；use crate::a::b → src/a/b.rs（含 mod.rs），
      // self:: 相对当前目录、super:: 相对上级目录。
      if (!t.contains('::')) {
        final base = p.posix.join(fromDir, t);
        return hit([
          '$base.rs',
          p.posix.join(base, 'mod.rs'),
        ]);
      }
      final parts = t.split('::');
      final head = parts.first;
      final path = parts.skip(1).join('/');
      List<String> rooted;
      if (head == 'crate') {
        rooted = [
          p.posix.join('src', '$path.rs'),
          p.posix.join('src', path, 'mod.rs'),
        ];
      } else if (head == 'self') {
        rooted = [
          p.posix.join(fromDir, '$path.rs'),
          p.posix.join(fromDir, path, 'mod.rs'),
        ];
      } else {
        rooted = [
          p.posix.join(p.posix.dirname(fromDir), '$path.rs'),
          p.posix.join(p.posix.dirname(fromDir), path, 'mod.rs'),
        ];
      }
      return hit(rooted);
    case '.rb':
      // require_relative 相对当前文件；普通 require 走 load path（仓外）。
      final base = p.posix.normalize(p.posix.join(fromDir, t));
      return hit(withExts(base, const ['.rb']));
    case '.php':
    case '.c':
    case '.h':
    case '.cpp':
    case '.hpp':
    case '.cc':
    case '.hh':
    case '.cxx':
      // #include "x.h" / include 'x.php' 相对当前文件目录（<> 系统头
      // 不在捕获正则内，天然不计）。
      final base = p.posix.normalize(p.posix.join(fromDir, t));
      return hit([base]);
    default:
      return null;
  }
}

/// 文件引用边计数：importsByFile[fromRel] = 原始目标串列表。
/// 返回 toRel -> 被引文件数（同 (from,to) 对去重，from 自引用不计）。
Map<String, int> countInboundRefs(
  Map<String, List<String>> importsByFile,
  Set<String> knownFiles,
) {
  final inbound = <String, int>{};
  importsByFile.forEach((from, targets) {
    final edges = <String>{};
    for (final t in targets) {
      final to = resolveImportTarget(from, t, knownFiles);
      if (to == null || to == _posix(from)) continue;
      if (edges.add(to)) {
        inbound[to] = (inbound[to] ?? 0) + 1;
      }
    }
  });
  return inbound;
}

/// 文件排序：被引度降序，同分按相对路径字典序（确定性兜底，也与既有
/// 目录遍历 entities.sort 路径序一致——无 import 仓库排序结果不变）。
List<String> rankFilesByRefs(
  Iterable<String> files,
  Map<String, int> inbound,
) {
  final list = files.toSet().toList()
    ..sort((a, b) {
      final ca = inbound[a] ?? 0;
      final cb = inbound[b] ?? 0;
      if (ca != cb) return cb.compareTo(ca);
      return _posix(a).compareTo(_posix(b));
    });
  return list;
}

String _posix(String rel) => rel.replaceAll('\\', '/');
