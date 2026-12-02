// I1：语义检索本地 embedding（Ollama /api/embed）+ 回退回归。
// 校验标准：
// a) 配置 embed 模型 + mock /api/embed 成功 → "支付回调"召回 payment_cb.dart
//    （纯向量排序：无关文档余弦 0 不出现）；
// b) 未配置（开关默认关）→ 自动回退 TF-IDF，嵌入通道零请求；
// c) 敏感路径不入索引：.env/secrets.json 不出现在输出，内容不进嵌入请求；
// d) 断网（client 抛错）不挂起快速回退 TF-IDF；端点挂起超时同样回退；
// e) 增量更新：文档向量按内容 hash 缓存于 .my_ide/cache/embeddings/，
//    未变更文件复用缓存（二次检索仅补嵌 query）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/workspace/semantic_embedding.dart';
import 'package:my_ide/workspace/semantic_index.dart' show SemanticDoc;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// 按关键词维度构造 3 维正交向量的记录型 mock：解析 Ollama /api/embed
/// 请求体 {model, input:[...]}，逐条按内容返回向量。
class _FakeEmbedHttpClient extends http.BaseClient {
  final List<List<String>> requests = [];

  List<double> _vecOf(String input) {
    final t = input.toLowerCase();
    double dim(List<String> keys) => keys.any(t.contains) ? 1.0 : 0.0;
    return [
      dim(['支付', '回调', 'payment', 'callback']),
      dim(['用户', '资料', 'user', 'profile']),
      dim(['库存', 'inventory', 'stock']),
    ];
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final body =
        jsonDecode(utf8.decode((request as http.Request).bodyBytes)) as Map;
    final input = (body['input'] as List).cast<String>();
    requests.add(input);
    final vecs = input.map(_vecOf).toList();
    return http.StreamedResponse(
      Stream.value(utf8.encode(jsonEncode(<String, dynamic>{
        'embeddings': vecs,
      }))),
      200,
    );
  }
}

/// 模拟断网：send 直接抛 SocketException。
class _OfflineEmbedHttpClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    throw const SocketException('连接被拒绝（模拟断网）');
  }
}

/// 模拟端点挂起：send 永不完成（由 embeddingRank 超时兜底回退）。
class _HangingEmbedHttpClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      Completer<http.StreamedResponse>().future;
}

Future<Directory> _makeWorkspace() async {
  final root = await Directory.systemTemp.createTemp('embed-fallback-');
  addTearDown(() async {
    try {
      if (await root.exists()) await root.delete(recursive: true);
    } catch (_) {}
  });
  await File(
    p.join(root.path, 'payment_cb.dart'),
  ).writeAsString('支付回调处理 payment callback：class PaymentCallback {}\n');
  await File(
    p.join(root.path, 'user_profile.dart'),
  ).writeAsString('用户资料 user profile：class UserProfile {}\n');
  await File(
    p.join(root.path, 'inventory.dart'),
  ).writeAsString('库存 inventory stock：class Inventory {}\n');
  return root;
}

Future<void> _initSettings({required bool embeddingEnabled}) async {
  SharedPreferences.setMockInitialValues(<String, Object>{
    if (embeddingEnabled) ...<String, Object>{
      'semantic.embedding.enabled': true,
      'semantic.embedding.baseUrl': 'http://127.0.0.1:11434',
      'semantic.embedding.model': 'nomic-embed-text',
    },
  });
  await SettingsStore.init();
}

/// 有界轮询等待缓存写盘完成（fire-and-forget save 的测试同步点），
/// 超时即返回，由后续断言暴露真实状态。
Future<void> _waitCacheFiles(Directory dir, int count) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (DateTime.now().isBefore(deadline)) {
    if (dir.existsSync() && dir.listSync().whereType<File>().length >= count) {
      return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

void main() {
  tearDown(() {
    AgentTools.debugEmbedHttpClientForTest = null;
  });

  test('配置嵌入模型后"支付回调"召回 payment_cb.dart（纯向量排序）', () async {
    await _initSettings(embeddingEnabled: true);
    final root = await _makeWorkspace();
    final client = _FakeEmbedHttpClient();
    AgentTools.debugEmbedHttpClientForTest = () => client;
    final tools = AgentTools(rootPath: root.path);
    final r = await tools.execute('semantic_search', {'query': '支付回调'});
    expect(r.ok, isTrue, reason: r.output);
    expect(client.requests, isNotEmpty, reason: '嵌入通道必须被使用');
    expect(r.output, contains('payment_cb.dart'));
    expect(r.output, isNot(contains('user_profile')),
        reason: '嵌入可用时走纯向量排序：无关文档余弦 0 不出现');
  });

  test('未配置（开关默认关）自动回退 TF-IDF 且嵌入通道零请求', () async {
    await _initSettings(embeddingEnabled: false);
    final root = await Directory.systemTemp.createTemp('embed-tfidf-');
    addTearDown(() async {
      try {
        if (await root.exists()) await root.delete(recursive: true);
      } catch (_) {}
    });
    await File(
      p.join(root.path, 'small-doc.txt'),
    ).writeAsString('quantum flux capacitor tuning manual\n');
    final client = _FakeEmbedHttpClient();
    AgentTools.debugEmbedHttpClientForTest = () => client;
    final tools = AgentTools(rootPath: root.path);
    final r = await tools.execute(
      'semantic_search',
      {'query': 'quantum flux capacitor'},
    );
    expect(r.ok, isTrue, reason: r.output);
    expect(r.output, contains('small-doc.txt'), reason: 'TF-IDF 路径正常召回');
    expect(client.requests, isEmpty, reason: '未配置嵌入不发任何请求');
  });

  test('敏感路径不入索引：不出现在输出，内容不进嵌入请求', () async {
    await _initSettings(embeddingEnabled: true);
    final root = await _makeWorkspace();
    await File(p.join(root.path, '.env'))
        .writeAsString('API_KEY=super-secret-value\n');
    await File(
      p.join(root.path, 'config', 'secrets.json'),
    ).create(recursive: true);
    await File(
      p.join(root.path, 'config', 'secrets.json'),
    ).writeAsString('{"token": "another-secret"}\n');
    final client = _FakeEmbedHttpClient();
    AgentTools.debugEmbedHttpClientForTest = () => client;
    final tools = AgentTools(rootPath: root.path);
    final r = await tools.execute('semantic_search', {'query': '支付回调'});
    expect(r.ok, isTrue, reason: r.output);
    expect(r.output, isNot(contains('.env')));
    expect(r.output, isNot(contains('secrets.json')));
    // 敏感文件内容同样不进嵌入请求（索引阶段已过滤，而非仅输出隐藏）。
    for (final input in client.requests) {
      for (final text in input) {
        expect(text, isNot(contains('super-secret-value')));
        expect(text, isNot(contains('another-secret')));
      }
    }
  });

  test('断网（client 抛错）不挂起：快速回退 TF-IDF 召回', () async {
    await _initSettings(embeddingEnabled: true);
    final root = await Directory.systemTemp.createTemp('embed-offline-');
    addTearDown(() async {
      try {
        if (await root.exists()) await root.delete(recursive: true);
      } catch (_) {}
    });
    await File(
      p.join(root.path, 'small-doc.txt'),
    ).writeAsString('quantum flux capacitor tuning manual\n');
    AgentTools.debugEmbedHttpClientForTest = () => _OfflineEmbedHttpClient();
    final tools = AgentTools(rootPath: root.path);
    final sw = Stopwatch()..start();
    final r = await tools.execute(
      'semantic_search',
      {'query': 'quantum flux capacitor'},
    );
    sw.stop();
    expect(r.ok, isTrue, reason: r.output);
    expect(r.output, contains('small-doc.txt'),
        reason: '断网必须回退 TF-IDF 召回而非失败/挂起');
    expect(sw.elapsed, lessThan(const Duration(seconds: 5)),
        reason: '断网快速回退，不挂起');
  });

  test('端点挂起超时回退：embeddingRank 返回 null 且有界耗时', () async {
    final cfg = SemanticEmbeddingConfig(
      baseUrl: 'http://127.0.0.1:11434',
      model: 'nomic-embed-text',
    );
    final docs = [
      const SemanticDoc(path: 'a.txt', text: 'quantum flux capacitor'),
    ];
    final sw = Stopwatch()..start();
    final ranked = await embeddingRank(
      'quantum',
      docs,
      cfg: cfg,
      client: _HangingEmbedHttpClient(),
      timeout: const Duration(milliseconds: 100),
      budget: const Duration(milliseconds: 500),
    );
    sw.stop();
    expect(ranked, isNull, reason: '超时必须整体回退（返回 null）');
    expect(sw.elapsed, lessThan(const Duration(seconds: 3)),
        reason: '超时兜底有界，绝不挂起');
  });

  test('增量更新：未变更文件复用缓存，二次检索仅补嵌 query', () async {
    await _initSettings(embeddingEnabled: true);
    final root = await _makeWorkspace();
    final client = _FakeEmbedHttpClient();
    AgentTools.debugEmbedHttpClientForTest = () => client;
    final tools = AgentTools(rootPath: root.path);
    final first = await tools.execute('semantic_search', {'query': '支付回调'});
    expect(first.ok, isTrue);
    expect(client.requests.length, 2,
        reason: '首次：文档批量 1 次 + query 1 次');
    // 嵌入向量落 workspace 私有目录（缓存写盘为 fire-and-forget，
    // 有界轮询等其完成后再断言/做第二次检索，防测试竞态）。
    final cacheDir = Directory(
      p.join(root.path, '.my_ide', 'cache', 'embeddings'),
    );
    await _waitCacheFiles(cacheDir, 3);
    expect(cacheDir.listSync().whereType<File>().length, greaterThanOrEqualTo(3),
        reason: '三个文档的向量均已落盘');
    // 二次检索：文档全命中缓存，仅补嵌 query。
    final second = await tools.execute('semantic_search', {'query': '支付回调'});
    expect(second.ok, isTrue);
    expect(client.requests.length, 3,
        reason: '二次只新增 query 一次嵌入（未变更文件复用缓存）');
    // 变更文件后仅重嵌该文件（缓存键含内容 hash）。
    await File(p.join(root.path, 'inventory.dart')).writeAsString(
      '库存变更后的 inventory stock 内容：class InventoryV2 {}\n',
    );
    final third = await tools.execute('semantic_search', {'query': '库存'});
    expect(third.ok, isTrue);
    expect(third.output, contains('inventory.dart'));
    expect(client.requests.length, 5,
        reason: '三次只新增 query 1 次 + 变更文件重嵌 1 次');
    // 第三次执行的第 1 个请求是重嵌（文档先于 query 嵌入）：只含变更文件。
    final reembed = client.requests[3];
    expect(reembed.where((t) => t.contains('InventoryV2')), hasLength(1),
        reason: '仅变更文件被重新嵌入');
    expect(reembed, hasLength(1), reason: '未变更文件不进重嵌请求');
  });
}
