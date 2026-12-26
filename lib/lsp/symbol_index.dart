import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../version/checkpoint_store.dart' show CheckpointStore;
import '../workspace/repo_map_dep_rank.dart'
    show extractImportTargets, resolveImportTarget;
import 'lsp_client.dart';
import 'symbol_rules.dart';

class IndexedSymbol {
  const IndexedSymbol({
    required this.name,
    required this.filePath,
    required this.line,
    required this.character,
    required this.kind,
    required this.priority,
  });

  final String name;
  final String filePath;
  final int line;
  final int character;
  final SymbolKind kind;
  final int priority;

  LspLocation toLocation() =>
      LspLocation(filePath: filePath, line: line, character: character);
}

/// 搜索命中（内部排序用）。
class _SymbolHit {
  const _SymbolHit(this.symbol, this.score);

  final IndexedSymbol symbol;
  final int score;
}

/// 工作区符号索引：打开项目时后台扫描，跳转优先查表。
class SymbolIndex {
  SymbolIndex._();
  static final SymbolIndex instance = SymbolIndex._();

  /// 索引文件数上限；复用 prefs `workspaceMaxFiles`（默认 8000）。
  int maxFilesOverride = 8000;

  String? _rootPath;

  /// name -> 候选定义（按 priority 降序）
  final Map<String, List<IndexedSymbol>> _byName = {};

  /// name -> 引用位置（不含定义行）
  final Map<String, List<LspLocation>> _refsByName = {};
  final Map<String, String> _fileHash = {};

  /// 文件 → 直接依赖文件（canon 绝对路径）。跳转用它做"亲疏权重"：
  /// 同名符号散落在多个文件时，本文件 import 的那份才是用户要的。
  final Map<String, Set<String>> _importsByFile = {};

  /// 索引内文件的相对路径集合（resolveImportTarget 的 knownFiles）与
  /// canon 绝对路径的互查表；rebuild 后重建，reindex 时增量维护。
  final Map<String, String> _relOfCanon = {};
  bool _indexing = false;
  int _generation = 0;
  // A5-1：项目绑定代际——bindProject 推进，reindexFile 读盘后复检。
  int _bindGen = 0;
  /// E23：单文件 reindex 并发代际——key=canon 路径，值为最近一次启动
  /// 的序号；写前复检防旧内容覆盖新内容（见 reindexFile）。
  final Map<String, int> _reindexSeq = {};
  int _symbolCount = 0;
  int _refCount = 0;
  String? _status;

  /// 超时文件提示：超 maxFiles 后不被静默丢，状态里看得见。
  int _skippedFiles = 0;
  bool get hasSkipped => _skippedFiles > 0;
  int get skippedFiles => _skippedFiles;

  bool get indexing => _indexing;
  int get symbolCount => _symbolCount;
  int get refCount => _refCount;
  String? get status => _status;
  String? get rootPath => _rootPath;

  static const _skipDirs = {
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

  Future<void> bindProject(String? rootPath) async {
    // A5-1：项目代际推进——reindexFile 读盘 await 间隙切项目时，旧项目
    // 符号此前会写入新项目索引（跨项目污染）。读盘后按代际复检丢弃。
    _bindGen++;
    if (rootPath == null || rootPath.isEmpty) {
      _rootPath = null;
      _byName.clear();
      _refsByName.clear();
      _fileHash.clear();
      _importsByFile.clear();
      _relOfCanon.clear();
      // E23：换项目/清库同步清 reindex 序号（旧项目路径的序号无意义）。
      _reindexSeq.clear();
      _symbolCount = 0;
      _refCount = 0;
      _status = null;
      _generation++;
      return;
    }
    if (_rootPath == rootPath && _byName.isNotEmpty && !_indexing) {
      return;
    }
    _rootPath = rootPath;
    await rebuild();
  }

  Future<void> rebuild() async {
    final root = _rootPath;
    if (root == null) return;
    // A5-2：rebuild 互斥——在途时再次 bindProject 同根此前会并发起第二个
    // 扫盘 isolate（CPU/IO 双倍开销 + 后完成者覆盖）。在途即复用（等待
    // 语义：调用方拿到的仍是刷新后索引，因在途 rebuild 完成时 notify）。
    if (_indexing) return;
    final gen = ++_generation;
    _indexing = true;
    _status = '索引中…';
    try {
      // R4-06：rebuild超时30s——compute无超时，大仓慢扫卡死常驻indexing。
      // 超时抛错走catch记状态，代际仍丢弃旧扫。
      // R-SYM-KILL：手动 spawn+kill 对齐 workspace_search 口径——
      // compute+timeout 超时后孤儿 isolate 继续扫盘（CPU/IO 空转），
      // 且用户"重建索引"会再起并发 isolate；现超时即 kill。
      final result = await _runIndexIsolate(<String, Object?>{
        'rootPath': root,
        'maxFiles': maxFilesOverride,
      }, timeout: const Duration(seconds: 30));
      if (gen != _generation) return;
      _byName
        ..clear()
        ..addAll(_deserialize(result['symbols'] as Map));
      _refsByName
        ..clear()
        ..addAll(_deserializeRefs(result['refs'] as Map? ?? const {}));
      _fileHash
        ..clear()
        ..addAll((result['hashes'] as Map).map((k, v) => MapEntry('$k', '$v')));
      _importsByFile.clear();
      final rawImports = result['imports'];
      if (rawImports is Map) {
        rawImports.forEach((k, v) {
          if (v is! List) return;
          _importsByFile['$k'] = {for (final e in v) '$e'};
        });
      }
      _relOfCanon
        ..clear()
        ..addEntries(
          _fileHash.keys.map((canon) => MapEntry(canon, _relPosix(root, canon))),
        );
      _symbolCount = (result['count'] as num?)?.toInt() ?? 0;
      _refCount = (result['refCount'] as num?)?.toInt() ?? 0;
      _skippedFiles = (result['skipped'] as num?)?.toInt() ?? 0;
      _status =
          '已索引 $_symbolCount 个符号 / $_refCount 处引用'
          '${_skippedFiles > 0 ? '（省略 $_skippedFiles 个超大/超量/超深文件）' : ''}';
    } catch (e) {
      if (gen != _generation) return;
      // R5-06：超时可观测——TimeoutException记超时状态，下次bind/rebuild可重试。
      if (e is TimeoutException) {
        _status = '索引超时（30s），已中断，下次打开重试';
      } else {
        _status = '索引失败：$e';
      }
    } finally {
      // 无条件复位 _indexing：bindProject(null) 在 rebuild 进行中也会
      // ++_generation，按世代条件复位会让在途 rebuild 永久卡在
      // indexing=true（builtin_definition 的 !indexing 恒假）。
      // 竞态窗口（复位时恰有更新的 rebuild 已在途）代价仅为一次冗余重建，
      // 比永久卡死安全。
      _indexing = false;
    }
  }

  /// 单文件更新（保存后增量刷新）。
  Future<void> reindexFile(String absolutePath, {String? content}) async {
    final root = _rootPath;
    if (root == null) return;
    // A5-1：入口捕获项目代际——读盘 await 后复检，切项目瞬间旧项目文件
    // 不再写入新项目索引。
    final bindGen = _bindGen;
    // R3-10：realpath 收敛——absolutePath 经区外 symlink 传入时此前词法
    // 在区内即索引，区外路径污染索引。现先 realpath，区外直接拒。
    String canon = absolutePath;
    try {
      canon = File(absolutePath).resolveSymbolicLinksSync();
    } catch (_) {
      try {
        canon = p.normalize(absolutePath);
      } catch (_) {}
    }
    String rootReal = root;
    try {
      rootReal = Directory(root).resolveSymbolicLinksSync();
    } catch (_) {
      rootReal = p.normalize(root);
    }
    if (canon != rootReal && !p.isWithin(rootReal, canon)) return;
    // E15：删除第二道词法 isWithin 门禁——第一道 realpath（canon）已保证
    // 真实文件落在区内，两道门禁此前互相矛盾：canon 判区放行的区外 symlink
    // （指向区内文件）会被词法路径再拒。symlink 语义统一按 canon（真实路径）
    // 判定：指向区内的链接放行是预期行为，指向区外仍被第一道拒。
    final ext = p.extension(absolutePath).toLowerCase();
    final rules = rulesForExtension(ext);
    if (rules == null) return;
    // E23：本路 reindex 序号（canon 解析后分配）——连续两次保存不同内容时
    // 读盘+符号抽取慢，先完成者可能是旧内容，直接写会把新内容覆盖成旧
    // 符号。写入前复检序号仍是本路（无更新启动过）才落盘。
    final seq = (_reindexSeq[canon] ?? 0) + 1;
    _reindexSeq[canon] = seq;

    String text;
    try {
      // 先判大小再读：主 isolate 单文件 utf8.encode+sha1 全文，大文件直接爆内存。
      if (content == null) {
        final size = await File(absolutePath).length();
        if (size > 1024 * 1024) return;
      } else if (content.length > 1024 * 1024) {
        // R8-内存传入同样门禁：编辑器未保存大文本此前直进 encode+正则，
        // 与落盘同口径按 1MB 拒收，避免击键卡顿。
        return;
      }
      if (content != null) {
        text = content;
      } else {
        // 有界读（单 openRead 句柄内判大+读）：预检后裸 readAsString 的
        // TOCTOU 窗口内文件被涨大即全量进内存；null 按超限跳过。
        final bytes =
            await CheckpointStore.readFileBounded(File(absolutePath), 1024 * 1024);
        if (bytes == null) return;
        text = utf8.decode(bytes);
      }
    } catch (_) {
      return;
    }
    final hash = sha1.convert(utf8.encode(text)).toString();
    // A5-1：读盘 await 后复检项目代际——切项目瞬间旧项目符号不写入新索引。
    if (bindGen != _bindGen) return;
    // E23：并发代际复检——计算期间有更新的 reindexFile 启动过（序号已被
    // 推进）即放弃本路写入：后启动者内容更新，先完成者不得覆盖。
    if (_reindexSeq[canon] != seq) return;
    // R6-A3 统一canon键：此前判区用canon、存取用absolutePath，
    // 同文件经symlink双路径即双条目。现hash/符号/引用全用canon。
    if (_fileHash[canon] == hash) return;

    // 先删掉该文件旧符号 / 引用
    _byName.removeWhere((_, list) {
      list.removeWhere((s) => p.equals(s.filePath, canon));
      return list.isEmpty;
    });
    _refsByName.removeWhere((_, list) {
      list.removeWhere((s) => p.equals(s.filePath, canon));
      return list.isEmpty;
    });

    final extracted = extractSymbols(
      filePath: canon,
      source: text,
      rules: rules,
    );
    for (final sym in extracted) {
      (_byName[sym.name] ??= <IndexedSymbol>[]).add(sym);
    }
    // S5-8：仅对本次 extracted 涉及名称的桶排序——此前全量 _byName 重排，
    // 大仓每次保存 O(全符号) 排序卡顿。无关桶内容/顺序保持不动。
    final touchedNames = {for (final sym in extracted) sym.name};
    for (final name in touchedNames) {
      _byName[name]?.sort((a, b) => b.priority.compareTo(a.priority));
    }

    // 用当前全量定义名重建本文件引用
    final definedNames = _byName.keys.toSet();
    final defKeys = <String>{
      for (final sym in extracted) '$canon#${sym.name}#${sym.line}',
    };
    final refs = extractReferences(
      filePath: canon,
      source: text,
      definedNames: definedNames,
      definitionKeys: defKeys,
    );
    for (final entry in refs.entries) {
      (_refsByName[entry.key] ??= <LspLocation>[]).addAll(entry.value);
    }

    _fileHash[canon] = hash;
    _relOfCanon[canon] = _relPosix(root, canon);
    _updateImportEdges(canon, text);
    _symbolCount = _byName.values.fold<int>(0, (n, e) => n + e.length);
    _refCount = _refsByName.values.fold<int>(0, (n, e) => n + e.length);
    _status = '已索引 $_symbolCount 个符号 / $_refCount 处引用';
  }

  /// 当前位置是否是某符号的定义行。
  IndexedSymbol? definitionAt({
    required String filePath,
    required String name,
    required int line,
  }) {
    final list = _byName[name];
    if (list == null) return null;
    for (final s in list) {
      if (p.equals(s.filePath, filePath) && s.line == line) return s;
    }
    return null;
  }

  /// 反向引用：排除定义本体；同文件优先。
  List<LspLocation> findReferences({
    required String name,
    String? currentPath,
    int? currentLine,
  }) {
    final raw = _refsByName[name] ?? const <LspLocation>[];
    final defs = _byName[name] ?? const <IndexedSymbol>[];
    final defKeys = {for (final d in defs) '${d.filePath}#${d.line}'};
    final out = <LspLocation>[];
    for (final r in raw) {
      final key = '${r.filePath}#${r.line}';
      if (defKeys.contains(key)) continue;
      if (currentPath != null &&
          currentLine != null &&
          p.equals(r.filePath, currentPath) &&
          r.line == currentLine) {
        continue;
      }
      out.add(r);
    }
    // 去重
    final seen = <String>{};
    final unique = <LspLocation>[];
    for (final r in out) {
      final k = '${r.filePath}#${r.line}#${r.character}';
      if (!seen.add(k)) continue;
      unique.add(r);
    }
    unique.sort((a, b) {
      if (currentPath != null) {
        final aSame = p.equals(a.filePath, currentPath);
        final bSame = p.equals(b.filePath, currentPath);
        if (aSame != bSame) return aSame ? -1 : 1;
      }
      final byPath = a.filePath.compareTo(b.filePath);
      if (byPath != 0) return byPath;
      return a.line.compareTo(b.line);
    });
    return unique;
  }

  /// 查定义：按「与当前文件的亲疏」打分，取代此前"同文件 → 同扩展 → 任意"
  /// 的三段式——旧口径在无 LSP 时会把 `build`/`index`/`init` 这类高频同名
  /// 符号跳到毫无关系的另一个文件（同扩展名列里第一个，纯按 priority）。
  ///
  /// 权重（越小越优先）：
  /// 0 本文件；1 本文件直接 import 的文件；2 同目录；3 同扩展名；4 其他。
  /// 同权重再比符号本身的 priority（class/type > function > variable）。
  LspLocation? lookup({
    required String name,
    required String currentPath,
    int? currentLine,
  }) {
    final list = _byName[name];
    if (list == null || list.isEmpty) return null;

    final ext = p.extension(currentPath).toLowerCase();
    final dir = p.dirname(currentPath);
    final deps = _importsByFile[currentPath] ?? const <String>{};
    // 依赖里的 `export`/re-export 也常被直接 import，二级依赖给 1，
    // 三级别不追（图会迅速铺满，权重失去区分度）。
    final indirect = <String>{};
    for (final d in deps) {
      final second = _importsByFile[d];
      if (second != null) indirect.addAll(second);
    }

    int proximity(IndexedSymbol s) {
      if (p.equals(s.filePath, currentPath)) return 0;
      if (deps.contains(s.filePath)) return 1;
      if (indirect.contains(s.filePath)) return 1;
      if (p.equals(p.dirname(s.filePath), dir)) return 2;
      if (p.extension(s.filePath).toLowerCase() == ext) return 3;
      return 4;
    }

    IndexedSymbol? best;
    var bestScore = double.infinity;
    for (final s in list) {
      if (currentLine != null &&
          p.equals(s.filePath, currentPath) &&
          s.line == currentLine) {
        continue; // 跳过自己
      }
      // 亲疏是主序，priority 是次序（priority 越大越好，取负号）。
      final score = proximity(s) * 1000.0 - s.priority;
      if (score < bestScore) {
        bestScore = score;
        best = s;
        if (score <= 0) break; // 本文件同层最高分，无需再看
      }
    }
    return best?.toLocation();
  }

  /// 全局符号搜索（命令面板「转到符号」用）。
  ///
  /// 打分口径对齐 VS Code 的快速打开直觉：前缀命中 > 词首命中（camelCase
  /// 边界）> 子串命中；同等命中下类/函数优先，再短名优先。
  List<IndexedSymbol> searchSymbols(String query, {int limit = 200}) {
    final q = query.trim();
    if (q.isEmpty) {
      final all = <IndexedSymbol>[];
      for (final list in _byName.values) {
        all.addAll(list);
      }
      all.sort((a, b) {
        final byP = b.priority.compareTo(a.priority);
        if (byP != 0) return byP;
        return a.name.compareTo(b.name);
      });
      return all.length > limit ? all.sublist(0, limit) : all;
    }
    final lower = q.toLowerCase();
    final scored = <_SymbolHit>[];
    for (final entry in _byName.entries) {
      final name = entry.key;
      final score = _symbolMatchScore(name, lower);
      if (score == null) continue;
      for (final s in entry.value) {
        scored.add(_SymbolHit(s, score));
      }
    }
    scored.sort((a, b) {
      final byS = b.score.compareTo(a.score);
      if (byS != 0) return byS;
      final byP = b.symbol.priority.compareTo(a.symbol.priority);
      if (byP != 0) return byP;
      return a.symbol.name.compareTo(b.symbol.name);
    });
    final out = [for (final h in scored) h.symbol];
    return out.length > limit ? out.sublist(0, limit) : out;
  }

  /// 名称匹配打分：null = 不匹配。
  static int? _symbolMatchScore(String name, String lowerQuery) {
    final lower = name.toLowerCase();
    if (lower == lowerQuery) return 1000;
    if (lower.startsWith(lowerQuery)) return 900 - (lower.length - lowerQuery.length);
    // 词首命中：camelCase / snake_case / 路径分段边界
    final initials = StringBuffer();
    for (var i = 0; i < name.length; i++) {
      final c = name[i];
      if (i == 0 || c.toUpperCase() == c && c.toLowerCase() != c) {
        initials.write(c.toLowerCase());
      }
    }
    if (initials.toString().startsWith(lowerQuery)) return 800;
    if (lower.endsWith(lowerQuery)) return 700;
    final idx = lower.indexOf(lowerQuery);
    if (idx >= 0) return 600 - idx;
    // 子序列匹配（`sbx` 命中 `showBottomPanel`）
    var qi = 0;
    for (var i = 0; i < lower.length && qi < lowerQuery.length; i++) {
      if (lower[i] == lowerQuery[qi]) qi++;
    }
    if (qi == lowerQuery.length) return 300;
    return null;
  }

  /// 重新计算某文件的依赖边（保存后增量更新）。
  void _updateImportEdges(String canon, String text) {
    if (_relOfCanon.isEmpty) return; // 索引尚未就绪，等下次 rebuild 补齐
    final ext = p.extension(canon).toLowerCase();
    final targets = extractImportTargets(ext, text);
    if (targets.isEmpty) {
      _importsByFile.remove(canon);
      return;
    }
    final knownRel = _relOfCanon.values.toSet();
    final fromRel = _relOfCanon[canon] ?? _relPosix(_rootPath ?? '', canon);
    final deps = <String>{};
    for (final target in targets) {
      final rel = resolveImportTarget(fromRel, target, knownRel);
      if (rel == null) continue;
      final abs = p.normalize(p.join(_rootPath ?? '', rel));
      if (p.equals(abs, canon)) continue;
      deps.add(abs);
    }
    if (deps.isEmpty) {
      _importsByFile.remove(canon);
    } else {
      _importsByFile[canon] = deps;
    }
  }

  static String _relPosix(String rootPath, String absPath) {
    if (rootPath.isEmpty) return p.posix.normalize(absPath);
    final rel = p.relative(absPath, from: rootPath);
    return p.posix.joinAll(rel.split(p.separator));
  }

  /// 测试可见：某文件的直接依赖集合（canon 绝对路径）。
  Set<String>? importsOfForTest(String filePath) {
    final deps = _importsByFile[filePath];
    return deps == null ? null : Set<String>.from(deps);
  }

  List<IndexedSymbol> allForName(String name) =>
      List.unmodifiable(_byName[name] ?? const []);

  // —— isolate ——

  /// R-SYM-KILL：手动 spawn+kill（对齐 workspace_search）——超时即
  /// kill(priority: immediate)，不再留下继续扫盘的孤儿 isolate。
  static Future<Map<String, Object?>> _runIndexIsolate(
    Map<String, Object?> job, {
    required Duration timeout,
  }) async {
    final port = ReceivePort();
    final done = Completer<Object?>();
    Isolate? isolate;
    StreamSubscription<Object?>? sub;
    try {
      try {
        isolate = await Isolate.spawn(
          _indexIsolateEntry,
          <Object?>[port.sendPort, job],
        );
      } catch (_) {
        port.close();
        rethrow;
      }
      sub = port.listen(
        (msg) {
          // R-SYM-KILL：isolate 内错误经标记列表回传，转错误完成。
          if (msg is List &&
              msg.length == 2 &&
              msg[0] == '\x00index-error\x00') {
            if (!done.isCompleted) done.completeError(StateError('$msg'));
            return;
          }
          if (!done.isCompleted) done.complete(msg);
        },
        onError: (Object e) {
          if (!done.isCompleted) done.completeError(e);
        },
        onDone: () {
          if (!done.isCompleted) {
            done.completeError(StateError('索引 isolate 提前退出'));
          }
        },
      );
      final result = await done.future.timeout(timeout);
      return result as Map<String, Object?>;
    } finally {
      isolate?.kill(priority: Isolate.immediate);
      await sub?.cancel();
      port.close();
      if (!done.isCompleted) done.complete(const {});
    }
  }

  /// isolate 入口：包一层顶层函数（Isolate.spawn 需顶层/静态入口），
  /// 错误经错误端口回传主 isolate 而非 uncaught 退出。
  static void _indexIsolateEntry(List<Object?> args) {
    final port = args[0] as SendPort;
    final errorPort = ReceivePort();
    late final StreamSubscription<Object?> errSub;
    errSub = errorPort.listen((msg) {
      port.send(['\x00index-error\x00', '$msg']);
      errorPort.close();
      errSub.cancel();
    });
    try {
      final result = _indexIsolate(args[1] as Map<String, Object?>);
      port.send(result);
    } catch (e) {
      port.send(['\x00index-error\x00', '$e']);
    } finally {
      errorPort.close();
      errSub.cancel();
    }
  }

  static Map<String, Object?> _indexIsolate(Map<String, Object?> job) {
    final rootPath = job['rootPath'] as String;
    final byName = <String, List<Map<String, Object?>>>{};
    final refs = <String, List<Map<String, Object?>>>{};
    final hashes = <String, String>{};
    var count = 0;
    var refCount = 0;
    var skipped = 0;
    const maxFileBytes = 1024 * 1024;
    final maxFiles = (job['maxFiles'] as num?)?.toInt() ?? 8000;

    final root = Directory(rootPath);
    final rootP = root.path;
    if (!root.existsSync()) {
      return {
        'symbols': {},
        'refs': {},
        'hashes': {},
        'count': 0,
        'refCount': 0,
      };
    }

    // 两遍扫描：第一遍只收集候选路径（扩展名/大小/二进制采样等基本过滤），
    // 不读全文；第二遍逐文件读取、提取符号+hash 后立即丢弃文本。
    // 引用提取依赖全量 definedNames，故对已处理文件再逐个重读提取，
    // 任意时刻内存中至多一个文件全文，峰值不再随文件数线性膨胀。
    final candidates = <String>[];

    void walk(Directory dir, [int depth = 0]) {
      // R6-A1 深度上限32：此前无depth参数，深树/链环可致栈溢出（与R5-A5同类）。
      // R16R5：深度/数量截断同样计入skipped——此前只计大小/二进制，
      // hasSkipped假阴性致UI显示“已索引N”实为partial。
      // E7：数量截断同样 skipped++（此前仅 depth 计数），两条路径口径对齐。
      if (candidates.length >= maxFiles || depth > 32) {
        skipped++;
        return;
      }
      late final List<FileSystemEntity> entities;
      try {
        entities = dir.listSync(followLinks: false);
      } catch (_) {
        return;
      }
      for (final entity in entities) {
        // E7：数量截断提前退出同样计 skipped，不静默。
        if (candidates.length >= maxFiles) {
          skipped++;
          return;
        }
        final name = p.basename(entity.path);
        if (entity is Directory) {
          if (_skipDirs.contains(name) ||
              (name.startsWith('.') && name != '.github')) {
            continue;
          }
          walk(entity, depth + 1);
          continue;
        }
        if (entity is! File) continue;
        final ext = p.extension(name).toLowerCase();
        final rules = rulesForExtension(ext);
        if (rules == null) continue;
        try {
          final length = entity.lengthSync();
          if (length <= 0 || length > maxFileBytes) {
            skipped++;
            continue;
          }
          final raf = entity.openSync();
          try {
            final sample = raf.readSync(min(512, length));
            if (sample.contains(0)) {
              skipped++;
              continue;
            }
          } finally {
            // R6-A2 fd泄漏收敛：readSync抛错此前跳过closeSync。
            try {
              raf.closeSync();
            } catch (_) {}
          }
          candidates.add(entity.path);
        } catch (_) {}
      }
    }

    walk(root);

    final processed = <String>[];
    for (final path in candidates) {
      if (processed.length >= maxFiles) break;
      try {
        final rules = rulesForExtension(p.extension(path).toLowerCase());
        if (rules == null) continue;
        // R7-A2 读前复检：候选与读之间文件可膨胀（TOCTOU），此前直读全文进内存。
        // 现读前再length一次，超1MB跳过（与第一遍maxFileBytes同口径）。
        try {
          if (File(path).lengthSync() > maxFileBytes) {
            skipped++;
            continue;
          }
        } catch (_) {}
        // 有界读（单 FD 判大+读）消除预检后裸 readAsStringSync 的 TOCTOU
        // 窗口；null=超限跳过。
        final text = CheckpointStore.readTextBoundedSync(
                File(path), maxFileBytes);
        if (text == null) {
          skipped++;
          continue;
        }
        hashes[path] = sha1.convert(utf8.encode(text)).toString();
        final symbols = extractSymbols(
          filePath: path,
          source: text,
          rules: rules,
        );
        for (final s in symbols) {
          (byName[s.name] ??= <Map<String, Object?>>[]).add({
            'name': s.name,
            'filePath': s.filePath,
            'line': s.line,
            'character': s.character,
            'kind': s.kind.index,
            'priority': s.priority,
          });
          count++;
        }
        processed.add(path);
      } catch (_) {}
    }

    final definedNames = byName.keys.toSet();
    final definitionKeys = <String>{};
    for (final list in byName.values) {
      for (final item in list) {
        definitionKeys.add(
          '${item['filePath']}#${item['name']}#${item['line']}',
        );
      }
    }
    // 依赖边：knownFiles 需相对路径（resolveImportTarget 的入参口径）。
    final knownRel = <String>{
      for (final path in processed) _relPosix(rootP, path),
    };
    final imports = <String, List<String>>{};
    // 引用提取同样即读即弃，不保留全文。
    for (final path in processed) {
      try {
        // R7-A2同口径：第三遍重读同样复检，防processed后膨胀。
        try {
          if (File(path).lengthSync() > maxFileBytes) continue;
        } catch (_) {}
        final text = CheckpointStore.readTextBoundedSync(
            File(path), maxFileBytes);
        if (text == null) continue;
        // 依赖边顺带收集（同一遍读盘，不额外 IO）。
        final targets = extractImportTargets(p.extension(path).toLowerCase(), text);
        if (targets.isNotEmpty) {
          final fromRel = _relPosix(rootP, path);
          final deps = <String>{};
          for (final target in targets) {
            final rel = resolveImportTarget(fromRel, target, knownRel);
            if (rel == null) continue;
            final abs = p.normalize(p.join(rootP, rel));
            if (p.equals(abs, path)) continue;
            deps.add(abs);
          }
          if (deps.isNotEmpty) imports[path] = deps.toList();
        }
        final found = extractReferences(
          filePath: path,
          source: text,
          definedNames: definedNames,
          definitionKeys: definitionKeys,
        );
        found.forEach((name, locs) {
          final bucket = refs[name] ??= <Map<String, Object?>>[];
          for (final loc in locs) {
            bucket.add({
              'filePath': loc.filePath,
              'line': loc.line,
              'character': loc.character,
            });
            refCount++;
          }
        });
      } catch (_) {}
    }

    for (final list in byName.values) {
      list.sort(
        (a, b) => ((b['priority'] as int?) ?? 0).compareTo(
          (a['priority'] as int?) ?? 0,
        ),
      );
    }
    return {
      'symbols': byName,
      'refs': refs,
      'imports': imports,
      'hashes': hashes,
      'count': count,
      'refCount': refCount,
      'skipped': skipped,
    };
  }

  static Map<String, List<IndexedSymbol>> _deserialize(Map raw) {
    final out = <String, List<IndexedSymbol>>{};
    raw.forEach((key, value) {
      final name = '$key';
      final list = <IndexedSymbol>[];
      if (value is! List) return;
      for (final item in value) {
        if (item is! Map) continue;
        final kindIndex = (item['kind'] as num?)?.toInt() ?? 0;
        final kind = (kindIndex >= 0 && kindIndex < SymbolKind.values.length)
            ? SymbolKind.values[kindIndex]
            : SymbolKind.other;
        list.add(
          IndexedSymbol(
            name: item['name'] as String? ?? name,
            filePath: item['filePath'] as String? ?? '',
            line: (item['line'] as num?)?.toInt() ?? 0,
            character: (item['character'] as num?)?.toInt() ?? 0,
            kind: kind,
            priority: (item['priority'] as num?)?.toInt() ?? 0,
          ),
        );
      }
      if (list.isNotEmpty) out[name] = list;
    });
    return out;
  }

  static Map<String, List<LspLocation>> _deserializeRefs(Map raw) {
    final out = <String, List<LspLocation>>{};
    raw.forEach((key, value) {
      final name = '$key';
      if (value is! List) return;
      final list = <LspLocation>[];
      for (final item in value) {
        if (item is! Map) continue;
        list.add(
          LspLocation(
            filePath: item['filePath'] as String? ?? '',
            line: (item['line'] as num?)?.toInt() ?? 0,
            character: (item['character'] as num?)?.toInt() ?? 0,
          ),
        );
      }
      if (list.isNotEmpty) out[name] = list;
    });
    return out;
  }
}

List<IndexedSymbol> extractSymbols({
  required String filePath,
  required String source,
  required LanguageSymbolRules rules,
}) {
  final out = <IndexedSymbol>[];
  final seen = <String>{}; // name@line
  final lines = source.split('\n');
  for (var i = 0; i < lines.length; i++) {
    var line = lines[i];
    // 去掉行注释干扰（粗略）
    final slash = line.indexOf('//');
    if (slash >= 0 && !line.contains('://')) {
      line = line.substring(0, slash);
    }
    final hash = line.indexOf('#');
    if (hash >= 0 &&
        (filePath.endsWith('.py') ||
            filePath.endsWith('.rb') ||
            filePath.endsWith('.sh'))) {
      line = line.substring(0, hash);
    }
    if (line.trim().isEmpty) continue;

    for (final rule in rules.rules) {
      final m = rule.pattern.firstMatch(line);
      if (m == null) continue;
      if (m.groupCount < rule.nameGroup) continue;
      final name = m.group(rule.nameGroup);
      if (name == null || name.isEmpty) continue;
      // 过滤关键字误伤
      if (_keywords.contains(name)) continue;
      final key = '$name@$i';
      if (seen.contains(key)) continue;
      seen.add(key);
      final col = line.indexOf(name, m.start);
      out.add(
        IndexedSymbol(
          name: name,
          filePath: filePath,
          line: i,
          character: col >= 0 ? col : m.start,
          kind: rule.kind,
          priority: rule.priority,
        ),
      );
      break; // 一行只取最高优先级匹配（rules 已大致按优先级排）
    }
  }
  return out;
}

final _identRef = RegExp(r'[A-Za-z_\$][A-Za-z0-9_\$]*');

/// 在源码中找已定义符号的引用（排除定义行）。
Map<String, List<LspLocation>> extractReferences({
  required String filePath,
  required String source,
  required Set<String> definedNames,
  required Set<String> definitionKeys,
}) {
  if (definedNames.isEmpty) return const {};
  final out = <String, List<LspLocation>>{};
  final lines = source.split('\n');
  for (var i = 0; i < lines.length; i++) {
    var line = lines[i];
    final slash = line.indexOf('//');
    if (slash >= 0 && !line.contains('://')) {
      line = line.substring(0, slash);
    }
    if (line.trim().isEmpty) continue;
    for (final m in _identRef.allMatches(line)) {
      final name = m.group(0)!;
      if (!definedNames.contains(name)) continue;
      if (_keywords.contains(name)) continue;
      if (definitionKeys.contains('$filePath#$name#$i')) continue;
      (out[name] ??= <LspLocation>[]).add(
        LspLocation(filePath: filePath, line: i, character: m.start),
      );
    }
  }
  return out;
}

const _keywords = {
  'if',
  'else',
  'for',
  'while',
  'switch',
  'case',
  'return',
  'break',
  'continue',
  'try',
  'catch',
  'finally',
  'throw',
  'new',
  'this',
  'super',
  'null',
  'true',
  'false',
  'void',
  'var',
  'let',
  'const',
  'function',
  'class',
  'struct',
  'enum',
  'interface',
  'type',
  'import',
  'export',
  'from',
  'as',
  'in',
  'of',
  'await',
  'async',
  'yield',
  'public',
  'private',
  'protected',
  'static',
  'final',
  'abstract',
  'override',
  'extends',
  'implements',
  'package',
  'library',
  'part',
  'do',
  'when',
  'where',
  'with',
  'get',
  'set',
};
