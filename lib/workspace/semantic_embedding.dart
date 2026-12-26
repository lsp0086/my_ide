import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../settings/settings_store.dart';
import '../version/checkpoint_store.dart' show CheckpointStore;
import 'semantic_index.dart' show RankedDoc, SemanticDoc;

/// I1：语义检索本地 embedding（来源 Continue embeddings
/// https://docs.continue.dev/customize/model-roles/embeddings ；端点协议
/// Ollama /api/embed https://github.com/ollama/ollama/blob/main/docs/api.md
/// —— POST {model, input:[...]} 返回 {embeddings:[[float]]}）。
///
/// 定位：semantic_search 的可选增强通道——启用且端点健康时对 chunk 向量化
/// 后按余弦相似度检索；未配置/失败/超时（单请求 [OllamaEmbedder.timeout]，
/// 总预算 [embeddingRank] budget）一律由调用方回退既有 TF-IDF 路径，
/// 行为与未引入本模块前完全一致。
///
/// 网络边界：进程内 http.Client 直连用户配置端点（默认本地回环
/// 127.0.0.1:11434），与 FIM 补全（ai.autocomplete.*）同信任级——命令级
/// egress 策略（workspace_fs_egress.dart）只约束 Agent 沙箱内命令外联，
/// 其中 localhost 本就属放行口径；本模块不经也不该经该策略。
/// http.Client 可注入（[AgentTools.debugEmbedHttpClientForTest] 与本文件
/// [embeddingRank] 的 client 参数），测试不依赖真实 Ollama。
class SemanticEmbeddingConfig {
  const SemanticEmbeddingConfig({required this.baseUrl, required this.model});

  final String baseUrl;
  final String model;

  static const defaultBaseUrl = 'http://127.0.0.1:11434';
  static const defaultModel = 'nomic-embed-text';

  /// 读设置：未启用 / 端点模型为空 / 端点非 http(s) → null（回退 TF-IDF，
  /// 不告警——未配置是常态而非错误）。
  static SemanticEmbeddingConfig? fromStore(SettingsStore? store) {
    if (store == null || !store.semanticEmbeddingEnabled) return null;
    final base = store.semanticEmbeddingBaseUrl.trim();
    final model = store.semanticEmbeddingModel.trim();
    if (base.isEmpty || model.isEmpty) return null;
    final uri = Uri.tryParse(base);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      return null;
    }
    return SemanticEmbeddingConfig(baseUrl: base, model: model);
  }
}

/// 嵌入通道失败（网络/非 2xx/响应格式/超时）。调用方 catch 后回退 TF-IDF。
class EmbeddingException implements Exception {
  const EmbeddingException(this.message);
  final String message;
  @override
  String toString() => 'EmbeddingException: $message';
}

/// Ollama /api/embed 批量嵌入客户端。单请求超时 [timeout]（默认 3s，
/// 任务书口径：超时即整体回退）；请求按 [chunkSize] 分块，单块失败即失败。
class OllamaEmbedder {
  OllamaEmbedder({
    required String baseUrl,
    required this.model,
    http.Client? client,
    this.timeout = const Duration(seconds: 3),
    this.chunkSize = 32,
  })  : _client = client ?? http.Client(),
        baseUrl = _normalizeBase(baseUrl);

  final http.Client _client;
  final String model;

  /// 单请求超时（超时不取消底层连接，持 future 排干迟到响应防 keep-alive
  /// 占用，口径同 FimCompletionService）。
  final Duration timeout;

  /// 单请求最大输入条数——防 500 文档一把梭出超大 payload。
  final int chunkSize;

  final String baseUrl;

  static String _normalizeBase(String raw) {
    var base = raw.trim();
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    return base;
  }

  /// 端点 URL：base + /api/embed（容忍整段粘贴含尾斜杠）。
  @visibleForTesting
  static String resolveEmbedUrlForTest(String baseUrl) =>
      '${_normalizeBase(baseUrl)}/api/embed';

  /// 批量嵌入：返回与 inputs 等长的向量列表。任一块失败/超时/响应
  /// 条数不符/维度不齐 → [EmbeddingException]（整体失败，调用方回退）。
  Future<List<List<double>>> embedBatch(List<String> inputs) async {
    if (inputs.isEmpty) return const [];
    final out = <List<double>>[];
    for (var i = 0; i < inputs.length; i += chunkSize) {
      final chunk = inputs.sublist(i, math.min(i + chunkSize, inputs.length));
      out.addAll(await _embedOnce(chunk));
    }
    return out;
  }

  Future<List<List<double>>> _embedOnce(List<String> inputs) async {
    final uri = Uri.tryParse(resolveEmbedUrlForTest(baseUrl));
    if (uri == null) {
      throw EmbeddingException('端点 URL 无法解析：$baseUrl');
    }
    final req = http.Request('POST', uri)
      ..headers['content-type'] = 'application/json; charset=utf-8'
      ..bodyBytes = utf8.encode(jsonEncode(<String, dynamic>{
        'model': model,
        'input': inputs,
      }));
    final sendFuture = _client.send(req);
    final deadline = DateTime.now().add(timeout);
    try {
      final streamed = await sendFuture.timeout(timeout);
      final rest = deadline.difference(DateTime.now());
      final resp = await http.Response.fromStream(streamed).timeout(
            rest <= Duration.zero ? const Duration(milliseconds: 1) : rest,
          );
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw EmbeddingException('嵌入端点 HTTP ${resp.statusCode}');
      }
      return parseEmbeddingsForTest(resp.body, inputs.length);
    } on EmbeddingException {
      rethrow;
    } catch (_) {
      // 超时/连接失败：持 future 尽力排干迟到响应（完成即排空 stream，
      // 失败忽略），防 keep-alive 被半途占用；失败按嵌入通道不可用上报。
      unawaited(() async {
        try {
          final lateResp = await sendFuture.timeout(const Duration(seconds: 5));
          await lateResp.stream.drain<void>();
        } catch (_) {}
      }());
      throw const EmbeddingException('嵌入请求失败或超时');
    }
  }

  /// 解析 {embeddings:[[float]]}：条数必须与 inputs 等长、每条为非空
  /// 数值数组，否则判格式失败（缺条/串位会让余弦检索错配，宁回退不错排）。
  @visibleForTesting
  static List<List<double>> parseEmbeddingsForTest(
    String body,
    int expectedCount,
  ) {
    final List<dynamic> decoded;
    try {
      final obj = jsonDecode(body);
      if (obj is! Map) throw const FormatException('响应非对象');
      final raw = obj['embeddings'];
      if (raw is! List) throw const FormatException('缺 embeddings 数组');
      decoded = raw;
    } catch (e) {
      throw EmbeddingException('嵌入响应格式无法解析（$e）');
    }
    if (decoded.length != expectedCount) {
      throw EmbeddingException(
        '嵌入条数不符：期望 $expectedCount，实际 ${decoded.length}',
      );
    }
    final out = <List<double>>[];
    for (final e in decoded) {
      if (e is! List || e.isEmpty) {
        throw const EmbeddingException('嵌入向量条目为空或非数组');
      }
      final vec = <double>[];
      for (final v in e) {
        final d = v is num ? v.toDouble() : null;
        if (d == null || d.isNaN) {
          throw const EmbeddingException('嵌入向量含非数值');
        }
        vec.add(d);
      }
      out.add(vec);
    }
    return out;
  }

  /// 释放底层 http client（幂等）。
  void close() {
    try {
      _client.close();
    } catch (_) {}
  }
}

double embeddingCosineSimilarity(List<double> a, List<double> b) {
  if (a.isEmpty || b.isEmpty || a.length != b.length) return 0;
  var dot = 0.0;
  var na = 0.0;
  var nb = 0.0;
  for (var i = 0; i < a.length; i++) {
    dot += a[i] * b[i];
    na += a[i] * a[i];
    nb += b[i] * b[i];
  }
  if (na <= 0 || nb <= 0) return 0;
  return dot / (math.sqrt(na) * math.sqrt(nb));
}

/// 嵌入缓存：按文件内容 hash（含模型名，切模型自动失效）落 workspace
/// 私有目录 `.my_ide/cache/embeddings/<sha256>.json`——该树在语义采集/
/// 快照/repo map 各处均被排除，缓存不会回流进检索语料。单条损坏仅当
/// 未命中重算，不影响检索。
class EmbeddingCache {
  EmbeddingCache(this.dir);

  final String dir;

  /// 缓存键：sha256(model \0 content)。模型名参与——同内容换模型不复用
  /// 旧向量；文件内容不变即命中（增量更新：只对变化文件重新嵌入）。
  static String cacheKey(String model, String content) =>
      sha256.convert(utf8.encode('$model\u0000$content')).toString();

  String _path(String key) => p.join(dir, '$key.json');

  Future<List<double>?> load(String key) async {
    try {
      final f = File(_path(key));
      if (!await f.exists()) return null;
      // D5（2026-12-22）：缓存读盘门禁——向量 JSON 实际 KB 级，工作区内
      // 缓存可被植入超大文件；4MB 上限，超限按未命中（可再生数据重算）。
      // 有界读（单 openRead 句柄内判大+读）消除预检后裸 readAsString 的
      // TOCTOU 窗口；null=超限按未命中。
      final bytes =
          await CheckpointStore.readFileBounded(f, 4 * 1024 * 1024);
      if (bytes == null) return null;
      final obj = jsonDecode(utf8.decode(bytes));
      if (obj is! Map) return null;
      if (obj['v'] != 1) return null;
      final e = obj['e'];
      if (e is! List || e.isEmpty) return null;
      final vec = <double>[];
      for (final v in e) {
        if (v is! num) return null;
        vec.add(v.toDouble());
      }
      return vec;
    } catch (_) {
      return null;
    }
  }

  Future<void> save(String key, List<double> vec) async {
    try {
      final d = Directory(dir);
      if (!await d.exists()) {
        await d.create(recursive: true);
      }
      // 缓存属可再生数据，直写即可（写失败静默，下次重算）。
      await File(_path(key)).writeAsString(
        jsonEncode(<String, dynamic>{'v': 1, 'e': vec}),
        flush: false,
      );
    } catch (_) {}
  }
}

/// 嵌入检索主入口。返回 null = 嵌入通道不可用（调用方回退 TF-IDF，
/// 行为完全不变）；返回空列表 = 通道健康但无正分匹配。
///
/// 流程：按内容 hash 查缓存 → 缺失向量按块嵌入（任一块失败即整体失败，
/// 但失败前已算出的向量照常入缓存——下次检索增量生效）→ 嵌入 query →
/// 余弦降序截 [maxResults]。
///
/// [budget] 为总预算（默认 10s）：冷启动大仓逐块嵌入超预算时同样回退
/// TF-IDF，保证"断网/慢端点不挂起"（单请求另有 3s 超时兜底）。
Future<List<RankedDoc>?> embeddingRank(
  String query,
  List<SemanticDoc> docs, {
  required SemanticEmbeddingConfig cfg,
  String? workspaceRoot,
  http.Client? client,
  Duration timeout = const Duration(seconds: 3),
  Duration budget = const Duration(seconds: 10),
  int maxResults = 20,
}) async {
  final q = query.trim();
  if (q.isEmpty || docs.isEmpty) return const [];
  final cache = workspaceRoot == null || workspaceRoot.isEmpty
      ? null
      : EmbeddingCache(
          p.join(workspaceRoot, '.my_ide', 'cache', 'embeddings'),
        );
  final keys = <String>[
    for (final d in docs) EmbeddingCache.cacheKey(cfg.model, d.text),
  ];
  final byIdx = <int, List<double>>{};
  final pending = <int>[];
  for (var i = 0; i < docs.length; i++) {
    final cached = cache == null ? null : await cache.load(keys[i]);
    if (cached == null) {
      pending.add(i);
    } else {
      byIdx[i] = cached;
    }
  }
  final embedder = OllamaEmbedder(
    baseUrl: cfg.baseUrl,
    model: cfg.model,
    client: client,
    timeout: timeout,
  );
  try {
    final deadline = DateTime.now().add(budget);
    for (var i = 0; i < pending.length; i += embedder.chunkSize) {
      if (DateTime.now().isAfter(deadline)) {
        throw const EmbeddingException('嵌入总预算超时');
      }
      final chunk =
          pending.sublist(i, math.min(i + embedder.chunkSize, pending.length));
      final vecs = await embedder
          .embedBatch([for (final idx in chunk) docs[idx].text]);
      for (var j = 0; j < chunk.length; j++) {
        byIdx[chunk[j]] = vecs[j];
        // 已算出的向量照常入缓存：本轮即便后续失败回退，下次检索增量命中。
        unawaited(cache?.save(keys[chunk[j]], vecs[j]));
      }
    }
    final qVec = (await embedder.embedBatch([q])).first;
    final scored = <RankedDoc>[];
    for (var i = 0; i < docs.length; i++) {
      final v = byIdx[i];
      if (v == null) continue;
      final s = embeddingCosineSimilarity(qVec, v);
      if (s > 0) scored.add(RankedDoc(path: docs[i].path, score: s));
    }
    scored.sort((a, b) => b.score.compareTo(a.score));
    if (scored.length > maxResults) return scored.sublist(0, maxResults);
    return scored;
  } on EmbeddingException {
    return null;
  } catch (_) {
    return null;
  } finally {
    embedder.close();
  }
}
