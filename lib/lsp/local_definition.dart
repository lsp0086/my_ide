import 'lsp_client.dart';

/// 局部符号声明定位（纯函数，不依赖 LSP）。
///
/// 为什么需要它：工作区符号索引是 ctags 风格——只收顶层/类级声明，
/// 函数体里的 `final x = ...`、参数、for-in 变量、catch 参数、解构绑定
/// 一律不在表内。于是「变量跳转」在无 LSP 时永远落到「未找到定义」，
/// 这也是 ctags 类索引的固有短板。
///
/// 这里做的是**单文件、受窗口限制**的作用域扫描：以光标行为中心取一段
/// 窗口（默认前后各若干行），逐行识别声明并记录 brace 深度，然后按
/// 「同深度、离光标最近、优先向前找」挑选。不做完整 AST 解析——目标是
/// 在 95% 的日常代码里跳对，而把精确性交给 LSP（本类是 LSP 之后的第二道）。
class LocalDeclaration {
  const LocalDeclaration({
    required this.name,
    required this.line,
    required this.character,
    required this.depth,
    required this.weight,
  });

  final String name;

  /// 0-based 行号。
  final int line;

  /// 0-based 列号（名称起始）。
  final int character;

  /// 声明处的花括号深度。
  final int depth;

  /// 声明形式的可信度：显式声明/参数 > 赋值 > 弱兜底。
  final int weight;

  LspLocation toLocation(String filePath) =>
      LspLocation(filePath: filePath, line: line, character: character);
}

/// 单次扫描的窗口半径（行）。超大文件不整篇扫——光标附近 3000 行足够覆盖
/// 任何人类可读的函数体，且把复杂度钉死在常量上。
const int kLocalScanWindowBefore = 2000;
const int kLocalScanWindowAfter = 400;

/// 在 [source] 里找 [name] 的局部声明。
///
/// 返回 null 表示窗口内没有可用声明（调用方继续走索引/全局搜索）。
LspLocation? findLocalDeclaration({
  required String source,
  required String filePath,
  required String name,
  required int atLine,
  required int atCharacter,
}) {
  if (name.isEmpty) return null;
  final lines = source.split('\n');
  if (lines.isEmpty) return null;
  final startLine = (atLine - kLocalScanWindowBefore).clamp(0, lines.length - 1);
  final endLine = (atLine + kLocalScanWindowAfter).clamp(0, lines.length - 1);

  // 光标所在深度：从窗口起点累计（窗口起点之前的深度未知，用 0 起算即可——
  // 后面比较的是相对深度，同窗口内一致）。
  var depth = 0;
  final depthAtLine = <int, int>{};
  final candidates = <LocalDeclaration>[];
  var inBlockComment = false;

  for (var i = startLine; i <= endLine; i++) {
    final text = lines[i];
    depthAtLine[i] = depth;
    if (!inBlockComment) {
      final decl = _matchDeclaration(text, name, i);
      if (decl != null) {
        candidates.add(
          LocalDeclaration(
            name: name,
            line: i,
            character: decl.charIndex,
            depth: depth,
            weight: decl.weight,
          ),
        );
      }
    }
    final scan = _scanBraces(text, inBlockComment);
    inBlockComment = scan.inBlockComment;
    depth += scan.delta;
    if (depth < 0) depth = 0;
  }

  if (candidates.isEmpty) return null;
  final cursorDepth = depthAtLine[atLine] ?? 0;

  // 选择口径：
  // 1) 深度不超过光标的候选才算"可见"（内层块的变量在块外不可见）；
  // 2) 深度越深越优先（更贴近光标的局部作用域）；
  // 3) 同深度下优先向前（声明必须先于使用），没有再向后（hoisting/字段）；
  // 4) 同向取最近。
  int? rank(LocalDeclaration d) {
    if (d.depth > cursorDepth) return null;
    final backward = d.line < atLine;
    // 同一行且就在光标位置的同名标识符不算声明（避免跳自己）。
    if (d.line == atLine && (d.character - atCharacter).abs() <= name.length) {
      return null;
    }
    return d.depth * 1000 + (backward ? 500 : 0) + d.weight * 10;
  }

  LocalDeclaration? best;
  var bestRank = -1;
  for (final d in candidates) {
    final r = rank(d);
    if (r == null) continue;
    if (r > bestRank) {
      // 向前候选天然压过向后候选（backward 项 +500），同档再比距离。
      best = d;
      bestRank = r;
      continue;
    }
    if (r == bestRank && best != null) {
      final dDist = (d.line - atLine).abs();
      final bDist = (best.line - atLine).abs();
      if (dDist < bDist) best = d;
    }
  }
  return best?.toLocation(filePath);
}

/// 单行声明识别结果。
class _DeclHit {
  const _DeclHit(this.charIndex, this.weight);

  final int charIndex;
  final int weight;
}

/// 声明形式与可信度：
/// - 3：显式声明（`final x`、`int x`、`val x`、`const x` 等）或参数/绑定；
/// - 2：`this.x`/`self.x` 赋值、`name =` 首次赋值；
/// - 1：弱兜底（解构、for-in）。
_DeclHit? _matchDeclaration(String line, String name, int lineNo) {
  final n = RegExp.escape(name);
  final trimmed = line.trimLeft();
  if (trimmed.startsWith('//') || trimmed.startsWith('*')) return null;

  _DeclHit? hit(RegExp pattern, int weight) {
    final m = pattern.firstMatch(line);
    if (m == null) return null;
    // 用名称分组定位列（分组 1 必须是名称）。
    final start = m.start + (m.group(1) == null ? 0 : m.start - m.start);
    final nameAt = m.group(1) != null
        ? line.indexOf(m.group(1)!, m.start)
        : m.start;
    if (start < 0 || nameAt < 0) return null;
    // 排除名称出现在字符串字面量里（粗略：名称前有未闭合引号）。
    final before = line.substring(0, nameAt);
    if (_oddQuoteCount(before)) return null;
    return _DeclHit(nameAt, weight);
  }

  // —— 参数列表：`(..., name, ...)` / `(Type name)` / `(name = default)` ——
  final param = hit(
    RegExp(r'[(,]\s*(?:[A-Za-z_][\w<>\[\]?,\.\s]*\s+)?(' + n + r')\s*(?:[,)=:{])'),
    3,
  );
  if (param != null) return param;

  // —— 显式声明 ——
  final explicit = hit(
    RegExp(
      r'(?:^|[;{}(,]\s*|\b)(?:final|const|var|let|late|static|readonly|val|auto|my|our|local|mutable|unsigned|signed|long|short)\b[^=;]*?\b(' +
          n +
          r')\b\s*(?:=|;|,|:|\{)',
    ),
    3,
  );
  if (explicit != null) return explicit;

  // —— 带类型声明：`Foo name =` / `Map<String, int> name =` ——
  final typed = hit(
    RegExp(
      r'(?:^|[;{}(,]\s*)(?:[A-Z][\w\.]*|[a-z][\w]*)(?:<[^>]*>)?(?:\[\])?\??\s+(' +
          n +
          r')\s*(?:=|;|,|\))',
    ),
    3,
  );
  if (typed != null) return typed;

  // —— 函数/方法定义 ——
  final fn = hit(
    RegExp(
      r'\b(?:function|def|fn|fun|func|sub|proc|procedure)\s+(' + n + r')\b',
    ),
    3,
  );
  if (fn != null) return fn;
  final method = hit(
    RegExp(
      r'(?:^|\s)(?:[\w<>\[\]\?,\s]+\s+)?(' +
          n +
          r')\s*\([^;)]*\)\s*(?:async\s*)?(?:\{|=>|:)',
    ),
    2,
  );
  if (method != null) return method;

  // —— this.x / self.x 赋值 ——
  final selfAssign = hit(
    RegExp(r'\b(?:this|self)\.(' + n + r')\s*='),
    2,
  );
  if (selfAssign != null) return selfAssign;

  // —— for-in / catch / 解构 ——
  final forIn = hit(
    RegExp(r'\b(?:var|final|let|const)?\s*[\w<>\[\]\?]*\s*(' + n + r')\s+in\b'),
    1,
  );
  if (forIn != null) return forIn;
  final catchParam = hit(
    RegExp(r'\bcatch\s*(?:\(|\s+)\s*(?:[\w\.]+\s+)?(' + n + r')'),
    3,
  );
  if (catchParam != null) return catchParam;
  final destructure = hit(
    RegExp(r'(?:const|let|var|final)\s*[\[{(][^\]})]*\b(' + n + r')\b'),
    1,
  );
  if (destructure != null) return destructure;

  // —— 首次赋值（弱）：`name = ` ——
  if (lineNo >= 0) {
    final assign = hit(RegExp(r'^\s*(' + n + r')\s*=(?!=)'), 2);
    if (assign != null) return assign;
  }
  return null;
}

/// 粗粒度引号奇偶判断（不处理转义细节，只用于排除字符串里的名称）。
bool _oddQuoteCount(String s) {
  var single = 0;
  var double_ = 0;
  for (var i = 0; i < s.length; i++) {
    final c = s[i];
    if (c == r'\') {
      i++;
      continue;
    }
    if (c == "'") single++;
    if (c == '"') double_++;
  }
  return single.isOdd || double_.isOdd;
}

class _BraceScan {
  const _BraceScan(this.delta, this.inBlockComment);

  final int delta;
  final bool inBlockComment;
}

/// 扫描一行的花括号增减，跳过行注释/块注释/字符串内的括号。
_BraceScan _scanBraces(String line, bool inBlockComment) {
  var delta = 0;
  var i = 0;
  var block = inBlockComment;
  String? quote;
  while (i < line.length) {
    final c = line[i];
    if (block) {
      if (c == '*' && i + 1 < line.length && line[i + 1] == '/') {
        block = false;
        i += 2;
        continue;
      }
      i++;
      continue;
    }
    if (quote != null) {
      if (c == r'\') {
        i += 2;
        continue;
      }
      if (c == quote) quote = null;
      i++;
      continue;
    }
    if (c == '/' && i + 1 < line.length) {
      final n = line[i + 1];
      if (n == '/') break; // 行注释到行尾
      if (n == '*') {
        block = true;
        i += 2;
        continue;
      }
    }
    if (c == '#') {
      // Python/Ruby/Shell 行注释；C 预处理指令不计。
      break;
    }
    if (c == "'" || c == '"' || c == '`') {
      quote = c;
      i++;
      continue;
    }
    if (c == '{') delta++;
    if (c == '}') delta--;
    i++;
  }
  return _BraceScan(delta, block);
}
