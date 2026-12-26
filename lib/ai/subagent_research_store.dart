import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../diagnostics/app_logger.dart';

/// F5：子 Agent 调研留痕——轻量形态：仅持久化 spawnId/任务/摘要/耗时 token
/// 为会话内可检索记录（不做交互式子会话恢复，避免与"子 Agent 不落盘"设计
/// 及隐私冲突）。落盘 `<root>/.my_ide/subagents/<sha1(sessionId)>.json`：
/// - spawn 瞬间即落一条 running 记录（异步派生崩溃后记录仍在可查）；
/// - 结算时按 spawnId 更新为 ok/failed/cancelled/timeout + 摘要 + token；
/// - 父 Agent 二次 spawn 同任务（同 mode/同 files）可引用既有 ok 记录，
///   不再重烧 token。原侧栏待办面板内的展开查看入口已按"不做项"移除
///   （见 任务清单.md「不做项」），记录仍照常落盘、父 Agent 侧可引用。
class SubagentResearchRecord {
  SubagentResearchRecord({
    required this.spawnId,
    required this.sessionId,
    required this.task,
    this.mode = 'research',
    this.files = const [],
    this.status = 'running',
    this.summary = '',
    this.promptTokens = 0,
    this.completionTokens = 0,
    required this.startedAtMs,
    this.finishedAtMs,
  });

  final String spawnId;
  final String sessionId;
  final String task;
  final String mode;
  final List<String> files;

  /// running | ok | failed | cancelled | timeout
  final String status;
  final String summary;
  final int promptTokens;
  final int completionTokens;
  final int startedAtMs;
  final int? finishedAtMs;

  bool get isFinished => status != 'running';

  SubagentResearchRecord copyWith({
    String? status,
    String? summary,
    int? promptTokens,
    int? completionTokens,
    int? finishedAtMs,
  }) => SubagentResearchRecord(
    spawnId: spawnId,
    sessionId: sessionId,
    task: task,
    mode: mode,
    files: files,
    status: status ?? this.status,
    summary: summary ?? this.summary,
    promptTokens: promptTokens ?? this.promptTokens,
    completionTokens: completionTokens ?? this.completionTokens,
    startedAtMs: startedAtMs,
    finishedAtMs: finishedAtMs ?? this.finishedAtMs,
  );

  Map<String, dynamic> toJson() => {
    'spawnId': spawnId,
    'sessionId': sessionId,
    'task': task,
    'mode': mode,
    'files': files,
    'status': status,
    'summary': summary,
    'promptTokens': promptTokens,
    'completionTokens': completionTokens,
    'startedAtMs': startedAtMs,
    if (finishedAtMs != null) 'finishedAtMs': finishedAtMs,
  };

  static SubagentResearchRecord? fromJson(Map<String, dynamic> j) {
    final spawnId = '${j['spawnId'] ?? ''}'.trim();
    final sessionId = '${j['sessionId'] ?? ''}'.trim();
    final task = '${j['task'] ?? ''}';
    if (spawnId.isEmpty || sessionId.isEmpty) return null;
    return SubagentResearchRecord(
      spawnId: spawnId,
      sessionId: sessionId,
      task: task,
      mode: '${j['mode'] ?? 'research'}',
      files: ((j['files'] as List?) ?? []).map((e) => '$e').toList(),
      status: '${j['status'] ?? 'running'}',
      summary: '${j['summary'] ?? ''}',
      promptTokens: (j['promptTokens'] as num?)?.toInt() ?? 0,
      completionTokens: (j['completionTokens'] as num?)?.toInt() ?? 0,
      startedAtMs: (j['startedAtMs'] as num?)?.toInt() ?? 0,
      finishedAtMs: (j['finishedAtMs'] as num?)?.toInt(),
    );
  }
}

/// 会话调研记录存储：按 rootPath 单例（进程内共享 Runner 与 Registry 两个
/// 写入/查询入口），按 sessionId 分文件落盘；坏文件逐条跳过不抛错。
class SubagentResearchStore {
  SubagentResearchStore._(this.rootPath);

  /// 每会话保留的记录上限（丢最旧 finished，保 running 与最近记录）。
  static const int maxRecordsPerSession = 100;

  /// 任务/摘要有界：防一条巨型摘要把会话文件撑爆。
  static const int maxTaskChars = 500;
  static const int maxSummaryChars = 4000;

  /// 规则1 #6：UI 全量读取有界口径——单文件大小上限 8MB（与
  /// CheckpointStore.readMetadataBounded 同口径：openRead(0, cap+1)
  /// 边读边判，超限即弃，不再 readAsString 无上限全量进内存）。
  static const int maxUiFileBytes = 8 * 1024 * 1024;

  /// 规则1 #6：目录内文件数上限——超限跳过剩余文件并记日志
  /// （万级会话文件时不再全量解压卡 UI isolate）。
  static const int maxUiFiles = 512;

  static final Map<String, SubagentResearchStore> _byRoot = {};

  /// 规则1 #9：按会话的加载单飞表——并发 loadSession 共享同一次读盘，
  /// 不再各自读盘并互相覆写 `_bySession`（settlement 丢先写的记录）。
  final Map<String, Future<void>> _loadingSessions = {};

  /// 规则1 #9：按会话的写串行链——recordSpawn/recordSettled 尾首相接，
  /// load+put+persist 整段不交叉，落盘顺序与内存一致。
  final Map<String, Future<void>> _writeChains = {};

  /// 进程内按 rootPath 取同一实例（测试可经 [debugDropCacheForTest] 清理）。
  static SubagentResearchStore forRoot(String rootPath) {
    final key = rootPath.trim();
    final existing = _byRoot[key];
    if (existing != null) return existing;
    final store = SubagentResearchStore._(key);
    _byRoot[key] = store;
    return store;
  }

  /// 测试可见：清理 root 级缓存（切项目/进程重启等价）。
  static void debugDropCacheForTest(String rootPath) =>
      _byRoot.remove(rootPath.trim());

  final String rootPath;
  final Map<String, List<SubagentResearchRecord>> _bySession = {};
  final Set<String> _loadedSessions = {};

  File? _fileFor(String sessionId) {
    if (rootPath.isEmpty || sessionId.isEmpty) return null;
    final hex = sha1.convert(utf8.encode(sessionId)).toString();
    return File(p.join(rootPath, '.my_ide', 'subagents', '$hex.json'));
  }

  /// 载入某会话记录（幂等；坏数据逐条跳过，文件缺失=空列表）。
  /// 规则1 #9：单飞——并发调用共享同一加载 future，读盘只做一次，
  /// 完成后才置位 `_loadedSessions`；先完成的写操作已把新 list 放进
  /// `_bySession`，后到的加载不得再覆写它（内存为准）。
  Future<void> loadSession(String sessionId) {
    if (sessionId.isEmpty || _loadedSessions.contains(sessionId)) {
      return Future.value();
    }
    final inFlight = _loadingSessions[sessionId];
    if (inFlight != null) return inFlight;
    final future = _loadSessionOnce(sessionId);
    _loadingSessions[sessionId] = future;
    return future.whenComplete(() => _loadingSessions.remove(sessionId));
  }

  Future<void> _loadSessionOnce(String sessionId) async {
    final f = _fileFor(sessionId);
    if (f != null) {
      try {
        if (await f.exists()) {
          // A5（2026-12-22）：recordSpawn/recordSettled/poll_task 共用的
          // 读盘路径此前无体积门禁，与 UI 读取路径的有界口径分裂——
          // 改走同款 _readBoundedForUi（8MB，超限/坏文件按空处理）。
          final text = await _readBoundedForUi(f);
          final decoded = text == null ? null : jsonDecode(text);
          if (decoded is List && !_bySession.containsKey(sessionId)) {
            _bySession[sessionId] = decoded
                .whereType<Map>()
                .map((e) => SubagentResearchRecord.fromJson(
                      Map<String, dynamic>.from(e),
                    ))
                .whereType<SubagentResearchRecord>()
                .toList();
          }
        }
      } catch (_) {
        // 坏文件按空处理：记录查询不因单文件损坏整体失效。
      }
    }
    _loadedSessions.add(sessionId);
  }

  List<SubagentResearchRecord> recordsOf(String sessionId) {
    final list = _bySession[sessionId] ?? const [];
    // 新→旧返回（UI/查询都先看最近）。
    final out = List<SubagentResearchRecord>.from(list);
    out.sort((a, b) => b.startedAtMs.compareTo(a.startedAtMs));
    return out;
  }

  /// spawn 瞬间即落一条 running 记录（异步崩溃后记录仍可查）。
  /// 规则1 #9：同会话写路径串行（尾相接的写链）——并发 spawn/settled
  /// 不再各自 load+put+persist 交叉覆写，settlement 不丢记录。
  Future<void> recordSpawn(SubagentResearchRecord record) =>
      _enqueueWrite(record.sessionId, () async {
        await loadSession(record.sessionId);
        final bounded = SubagentResearchRecord(
          spawnId: record.spawnId,
          sessionId: record.sessionId,
          task: _clip(record.task, maxTaskChars),
          mode: record.mode,
          files: record.files,
          status: 'running',
          summary: '',
          startedAtMs: record.startedAtMs,
        );
        _put(bounded);
        await _persist(record.sessionId);
      });

  /// 结算更新（按 spawnId upsert）：异步路径的失败/异常/超限同样走到这里，
  /// 记录不因崩溃丢失。spawn 时已落的 running 记录的 startedAtMs 沿用。
  Future<void> recordSettled(SubagentResearchRecord record) =>
      _enqueueWrite(record.sessionId, () async {
        await loadSession(record.sessionId);
        SubagentResearchRecord? existing;
        for (final e in _bySession[record.sessionId] ??
            const <SubagentResearchRecord>[]) {
          if (e.spawnId == record.spawnId) {
            existing = e;
            break;
          }
        }
        final startedAtMs = existing?.startedAtMs ?? record.startedAtMs;
        final bounded = record.copyWith(
          summary: _clip(record.summary, maxSummaryChars),
          status: record.status,
          finishedAtMs: record.finishedAtMs ??
              DateTime.now().millisecondsSinceEpoch,
        );
        _put(SubagentResearchRecord(
          spawnId: bounded.spawnId,
          sessionId: bounded.sessionId,
          task: _clip(bounded.task, maxTaskChars),
          mode: bounded.mode,
          files: bounded.files,
          status: bounded.status,
          summary: bounded.summary,
          promptTokens: bounded.promptTokens,
          completionTokens: bounded.completionTokens,
          startedAtMs: startedAtMs,
          finishedAtMs: bounded.finishedAtMs,
        ));
        await _persist(record.sessionId);
      });

  /// 规则1 #9：按会话串行化写链——前一个未完成时排队接续；单条写失败
  /// 不毒化整链（写路径内部本具 fail-open，此处再兜一层）。
  Future<void> _enqueueWrite(
    String sessionId,
    Future<void> Function() op,
  ) {
    final prev = _writeChains[sessionId] ?? Future<void>.value();
    final next = prev.then((_) => op()).catchError((_) {});
    _writeChains[sessionId] = next;
    return next;
  }

  void _put(SubagentResearchRecord record) {
    final list = _bySession.putIfAbsent(record.sessionId, () => []);
    final idx = list.indexWhere((e) => e.spawnId == record.spawnId);
    if (idx >= 0) {
      list[idx] = record;
    } else {
      list.add(record);
    }
    // 有界收敛：优先丢最旧的已结束记录，保 running 与最近记录。
    while (list.length > maxRecordsPerSession) {
      final oldestFinished = list.indexWhere((e) => e.isFinished);
      list.removeAt(oldestFinished >= 0 ? oldestFinished : 0);
    }
  }

  Future<void> _persist(String sessionId) async {
    final f = _fileFor(sessionId);
    if (f == null) return;
    try {
      await f.parent.create(recursive: true);
      final payload = jsonEncode([
        for (final r in _bySession[sessionId] ?? const []) r.toJson(),
      ]);
      final tmp = File('${f.path}.tmp-${DateTime.now().microsecondsSinceEpoch}');
      await tmp.writeAsString(payload, flush: true);
      await tmp.rename(f.path);
    } catch (_) {
      // 落盘失败不阻断 spawn 链：内存记录仍可查（下次载入以盘为准）。
    }
  }

  /// 可引用判定：同会话 + 同任务（空白归一）+ 同 files + 同 mode + 已成功
  /// 完成。二次 spawn 命中即返回既有记录供引用，不重跑。
  SubagentResearchRecord? findReusable({
    required String sessionId,
    required String task,
    required List<String> files,
    required String mode,
  }) {
    final wantTask = normalizeTaskForTest(task);
    final wantFiles = files.map((e) => e.trim()).toList()..sort();
    for (final r in recordsOf(sessionId)) {
      if (r.status != 'ok') continue;
      if (r.mode != mode) continue;
      if (normalizeTaskForTest(r.task) != wantTask) continue;
      final got = List<String>.from(r.files)..sort();
      if (got.join('\u0000') != wantFiles.join('\u0000')) continue;
      return r;
    }
    return null;
  }

  /// 任务归一（测试可见）：去首尾空白 + 折叠连续空白。
  static String normalizeTaskForTest(String task) =>
      task.trim().replaceAll(RegExp(r'\s+'), ' ');

  /// UI 面板读取：整个 `.my_ide/subagents/` 目录的所有会话记录合并，
  /// 按开始时间新→旧返回（不需要知道当前活动会话 id）。
  /// 规则1 #6：异步 + 有界——`dir.list()`/`openRead()` 全异步不再占主
  /// isolate（子 Agent 面板每次渲染不再卡 UI）；单文件超
  /// [maxUiFileBytes]、文件数超 [maxUiFiles] 即跳过并记 warn，
  /// 宁可少显示也不 OOM/卡UI。坏文件逐条跳过不抛错（既有口径）。
  static Future<List<SubagentResearchRecord>> readAllForUi(
    String rootPath,
  ) async {
    final key = rootPath.trim();
    if (key.isEmpty) return const [];
    final dir = Directory(p.join(key, '.my_ide', 'subagents'));
    try {
      if (!await dir.exists()) return const [];
    } catch (_) {
      return const [];
    }
    final out = <SubagentResearchRecord>[];
    var scanned = 0;
    var skipped = 0;
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        if (!entity.path.endsWith('.json')) continue;
        if (scanned >= maxUiFiles) {
          skipped++;
          continue;
        }
        scanned++;
        final raw = await _readBoundedForUi(entity);
        if (raw == null) {
          skipped++;
          continue;
        }
        try {
          final decoded = jsonDecode(raw);
          if (decoded is! List) continue;
          for (final e in decoded) {
            if (e is! Map) continue;
            final r = SubagentResearchRecord.fromJson(
              Map<String, dynamic>.from(e),
            );
            if (r != null) out.add(r);
          }
        } catch (_) {}
      }
    } catch (_) {
      // 列目录失败：返回已收集部分，不抛错阻断 UI。
    }
    if (skipped > 0) {
      try {
        AppLogger.instance.warn(
          'subagent-research',
          'UI 读取有界跳过 $skipped 个文件（单文件上限 $maxUiFileBytes 字节，'
          '文件数上限 $maxUiFiles）',
        );
      } catch (_) {}
    }
    out.sort((a, b) => b.startedAtMs.compareTo(a.startedAtMs));
    return out;
  }

  /// 规则1 #6：单文件有界读——`openRead(0, cap+1)` 边读边判，超限返回
  /// null（与 CheckpointStore.readFileBounded / agent_tools_paths
  /// _readBoundedText 同口径：先 length 判定再全量读之间存在 TOCTOU）。
  static Future<String?> _readBoundedForUi(File file) async {
    try {
      final chunks = BytesBuilder();
      var total = 0;
      await for (final part in file.openRead(0, maxUiFileBytes + 1)) {
        chunks.add(part);
        total += part.length;
        if (total > maxUiFileBytes) return null;
      }
      return utf8.decode(chunks.takeBytes());
    } catch (_) {
      return null;
    }
  }

  static String _clip(String s, int max) {
    final t = s.trim();
    if (t.length <= max) return t;
    return '${t.substring(0, max)}…（截断，原 ${t.length} 字符）';
  }
}