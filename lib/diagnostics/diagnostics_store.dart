import 'package:flutter/material.dart';

import 'ide_diagnostic.dart';

/// 诊断仓库：按文件整表替换，对齐 LSP publishDiagnostics 语义。
class DiagnosticsStore extends ChangeNotifier {
  final Map<String, List<IdeDiagnostic>> _byFile = {};
  final Map<String, int> _contentVersion = {};

  // D8：聚合 getter 缓存——allDiagnostics/totalCount/errorCount/
  // warningCount 此前各自全量 _dedupKeepFirst（+sort），问题面板每次
  // rebuild 即重复 O(n log n)。_byFile 任一变更点统一置空失效，下次
  // 读取重建一次（identical 复用同一不可变列表）。
  List<IdeDiagnostic>? _aggCache;

  /// D8：去重+排序聚合缓存（失效后首次读取重建）。
  /// 跨文件去重 key 含 filePath，与旧「逐文件去重再求和」口径等价。
  List<IdeDiagnostic> _dedupedAll() {
    final cached = _aggCache;
    if (cached != null) return cached;
    final out = <IdeDiagnostic>[];
    for (final list in _byFile.values) {
      out.addAll(list);
    }
    final deduped = _dedupKeepFirst(out)..sort(_compare);
    return _aggCache = List.unmodifiable(deduped);
  }

  /// D6-L22：逐文件淘汰上限——两张 map 此前只增不减，长会话开过大量
  /// 文件后常驻内存（诊断条目 + 版本键无声堆积）。写入驱动 FIFO 逐出
  /// 最旧文件；版本键更宽（含只有版本、暂无诊断的文件），且不逐出仍
  /// 持诊断文件的版本键（防迟到包防护误丢）。
  static const _maxFiles = 256;
  static const _maxTrackedFiles = 1024;

  int contentVersionOf(String path) => _contentVersion[path] ?? 0;

  /// 文档内容变更时递增版本；过期诊断不立即清空，保留展示直到新诊断回包覆盖。
  /// 避免每次击键清空全文件诊断再闪回：LSP 慢回包期间仍显示上一版结果。
  int bumpContentVersion(String path) {
    final next = (_contentVersion[path] ?? 0) + 1;
    _contentVersion[path] = next;
    _boundContentVersions();
    return next;
  }

  /// D6-L22：版本键有界淘汰——超上限逐出最旧的「无诊断文件」版本键
  /// （持诊断文件的版本键保留，clearFile/clearAll 正常清理）。
  void _boundContentVersions() {
    while (_contentVersion.length > _maxTrackedFiles) {
      final stale = _contentVersion.keys
          .where((k) => !_byFile.containsKey(k))
          .toList(growable: false);
      if (stale.isEmpty) return;
      _contentVersion.remove(stale.first);
    }
  }

  /// E4：编辑器打开文件钉住集——被钉住文件的诊断不参与淘汰：编辑器
  /// 仍打开、只是暂无新诊断的文件此前达 256 上限后被静默逐出，LSP
  /// 只在文档变更时才重推，该文件诊断从问题面板消失且不恢复。
  final Set<String> _pinnedFiles = <String>{};
  static const _maxPinnedFiles = 128;

  /// 钉住/解除钉住某个文件的诊断（编辑器 pane 装载/关闭时调用）。
  /// 超上限时最旧钉住者被挤掉（编辑器数量本就远小于诊断文件上限）。
  void pinFile(String path) {
    if (_pinnedFiles.add(path) && _pinnedFiles.length > _maxPinnedFiles) {
      _pinnedFiles.remove(_pinnedFiles.first);
    }
    _aggCache = null;
    notifyListeners();
  }

  void unpinFile(String path) {
    _pinnedFiles.remove(path);
  }

  /// D6-L22：诊断文件数有界淘汰——超上限逐出最旧文件；E4 改 LRU：
  /// 每次写入该文件移到队尾（重写视作最新），钉住文件不逐出。
  void _boundFiles() {
    if (_byFile.length <= _maxFiles) return;
    for (final k in List<String>.from(_byFile.keys)) {
      if (_byFile.length <= _maxFiles) break;
      if (_pinnedFiles.contains(k)) continue;
      _byFile.remove(k);
    }
  }

  /// E4：写入即刷新 LRU 序（_KEY 移到队尾）。
  void _touchFile(String path) {
    if (_byFile.containsKey(path)) {
      final list = _byFile.remove(path)!;
      _byFile[path] = list;
    }
  }

  List<IdeDiagnostic> diagnosticsOf(String path) {
    return List.unmodifiable(
        _dedupKeepFirst(_byFile[path] ?? const <IdeDiagnostic>[]));
  }

  List<IdeDiagnostic> get allDiagnostics => _dedupedAll();

  int get errorCount => _countSeverity(DiagnosticSeverity.error);
  int get warningCount => _countSeverity(DiagnosticSeverity.warning);
  // E12：infoCount 零引用已删（errorCount/warningCount 保留）。
  // D8：totalCount/errorCount/warningCount 读聚合缓存，不再各自全量去重。
  int get totalCount => _dedupedAll().length;

  Map<int, DiagnosticSeverity> severitiesByLine(String path) {
    final map = <int, DiagnosticSeverity>{};
    for (final d
        in _dedupKeepFirst(_byFile[path] ?? const <IdeDiagnostic>[])) {
      final existing = map[d.startLine];
      if (existing == null || _rank(d.severity) < _rank(existing)) {
        map[d.startLine] = d.severity;
      }
    }
    return map;
  }

  /// 整文件替换某一来源；其它来源保留。
  /// 迟到包防护：incoming 版本低于已存同源版本时直接丢弃，
  /// 否则慢回包会覆盖用户新编辑后的诊断（此前按到达时版本写入必覆盖）。
  void setForFileSource({
    required String path,
    required String source,
    required List<IdeDiagnostic> diagnostics,
    int? contentVersion,
  }) {
    final version = contentVersion ?? (_contentVersion[path] ?? 0);
    final existing = _byFile[path] ?? const <IdeDiagnostic>[];
    var newestSameSource = -1;
    for (final d in existing) {
      if (d.source == source && d.contentVersion > newestSameSource) {
        newestSameSource = d.contentVersion;
      }
    }
    if (newestSameSource > version) return;
    final others =
        existing.where((d) => d.source != source).toList();
    // R4-A5 单源上限2000：恶意 LSP 十万条此前常驻内存。
    // 轮次1：先按 _compare 排序再截断——此前截断在排序前，"保留最新"
    // 依赖调用方传入顺序，不保证最新。排序用副本（调用方可能传 unmodifiable）。
    // E1：截断取排序头部——_compare 主键 severity 升序（error 在前），
    // 此前取尾部把 error/warning 截掉只留 hint，高危问题反而丢失。
    var capped = List.of(diagnostics)..sort(_compare);
    if (capped.length > 2000) {
      capped = capped.sublist(0, 2000);
    }
    final incoming = capped
        .map((d) => IdeDiagnostic(
              filePath: d.filePath,
              startLine: d.startLine,
              startChar: d.startChar,
              endLine: d.endLine,
              endChar: d.endChar,
              severity: d.severity,
              message: d.message,
              source: source,
              code: d.code,
              contentVersion: version,
            ))
        .toList();
    final merged = [...others, ...incoming]..sort(_compare);
    if (merged.isEmpty) {
      _byFile.remove(path);
    } else {
      _byFile[path] = merged;
      // E4：LRU 序刷新（重写视作最新）。
      _touchFile(path);
    }
    // D6-L22：写入后逐文件淘汰（保持 _byFile 有界）。
    _boundFiles();
    // D8：聚合缓存失效。
    _aggCache = null;
    notifyListeners();
  }

  /// R-DEADCODE-SETFORFILE：旧「整文件替换全部来源」入口已删——生产与
  /// 测试调用方全部走 setForFileSource，本 API 零调用且内容版本对齐
  /// 逻辑与 setForFileSource 重复，两份并存有漂移风险。

  void clearFile(String path) {
    if (_byFile.remove(path) == null) return;
    // R15R9：清文件即删版本键——此前版本残留，重建同路径后旧诊断
    // 按 bump 后的新版本误收（迟到包防护 newestSameSource>version 失效）。
    _contentVersion.remove(path);
    // D8：聚合缓存失效。
    _aggCache = null;
    notifyListeners();
  }

  void clearSource(String source) {
    var changed = false;
    final keys = _byFile.keys.toList();
    for (final path in keys) {
      final list = _byFile[path]!;
      final kept =
          list.where((d) => d.source != source).toList(growable: false);
      if (kept.length != list.length) {
        changed = true;
        if (kept.isEmpty) {
          _byFile.remove(path);
        } else {
          _byFile[path] = kept;
        }
      }
    }
    if (changed) {
      // D8：聚合缓存失效。
      _aggCache = null;
      notifyListeners();
    }
  }

  void clearAll() {
    if (_byFile.isEmpty) return;
    _byFile.clear();
    // R15R9：同 clearFile，版本键同步清空。
    _contentVersion.clear();
    // D8：聚合缓存失效。
    _aggCache = null;
    notifyListeners();
  }

  /// 展示层去重：各 source（lsp:xxx / local:tsc / …）对同一位置同一问题
  /// （line/col/code/message）各存一份，读取时保留首个 source 的条目，
  /// 问题面板不再重复展示。存储不动：条目仍归属各自 source，clearSource
  /// 清空某来源时仅移除属于它的条目，另一来源的条目照常显示。
  static List<IdeDiagnostic> _dedupKeepFirst(Iterable<IdeDiagnostic> input) {
    final seen = <String>{};
    final out = <IdeDiagnostic>[];
    for (final d in input) {
      final key = '${d.filePath}\u0000${d.startLine}\u0000${d.startChar}'
          '\u0000${d.code ?? ''}\u0000${d.message}';
      if (seen.add(key)) out.add(d);
    }
    return out;
  }

  // D8：按聚合缓存计数（与旧「逐文件去重再计数」口径等价：去重 key
  // 含 filePath，跨文件不合并）。
  int _countSeverity(DiagnosticSeverity severity) {
    var n = 0;
    for (final d in _dedupedAll()) {
      if (d.severity == severity) n++;
    }
    return n;
  }

  static int _rank(DiagnosticSeverity s) {
    switch (s) {
      case DiagnosticSeverity.error:
        return 0;
      case DiagnosticSeverity.warning:
        return 1;
      case DiagnosticSeverity.info:
        return 2;
      case DiagnosticSeverity.hint:
        return 3;
    }
  }

  static int _compare(IdeDiagnostic a, IdeDiagnostic b) {
    final bySeverity = _rank(a.severity).compareTo(_rank(b.severity));
    if (bySeverity != 0) return bySeverity;
    final byPath = a.filePath.compareTo(b.filePath);
    if (byPath != 0) return byPath;
    final byLine = a.startLine.compareTo(b.startLine);
    if (byLine != 0) return byLine;
    return a.startChar.compareTo(b.startChar);
  }
}

class DiagnosticsScope extends InheritedNotifier<DiagnosticsStore> {
  const DiagnosticsScope({
    super.key,
    required DiagnosticsStore store,
    required super.child,
  }) : super(notifier: store);

  static DiagnosticsStore of(BuildContext context) {
    final scope =
        context.dependOnInheritedWidgetOfExactType<DiagnosticsScope>();
    assert(scope != null, 'DiagnosticsScope not found');
    return scope!.notifier!;
  }

  static DiagnosticsStore? maybeOf(BuildContext context) {
    return context
        .dependOnInheritedWidgetOfExactType<DiagnosticsScope>()
        ?.notifier;
  }
}
