import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../diagnostics/app_logger.dart';
import '../fs/workspace_fs.dart' show EgressPolicy, EgressHostRef;
import 'agent_tools.dart' show AgentToolResult;
import 'external_content.dart';
import 'url_fetch_policy.dart';

/// I6：可选本地 web_search（SearXNG，https://docs.searxng.org/dev/search_api
/// ）。不内置远程搜索密钥：用户本地跑 SearXNG（开源 docker）并在设置配置
/// `searxngUrl`（空 = 未配置，不注册 web_search 工具）才生效。
///
/// 请求形态：`GET {url}/search?q=<query>&format=json`，解析 `results`
/// （title/url/content）。结果条目属外部不可信数据，整段包
/// [wrapUntrustedToolOutput] 的 UNTRUSTED_DATA 围栏（与 fetch_url 同口径）。
///
/// egress 白名单校验（同款允许逻辑，与命令级出口策略一致）：
/// - egress 已配置（allow/deny 任一非空）：deny 命中即拒（优先）；
///   allow 配置且未命中即拒；allow 空 deny 非空时仅拦 deny 命中项。
/// - egress 未配置：host 白名单校验 searxngUrl 的 host——回环端点
///   （127.0.0.1/localhost/::1，SearXNG docker 默认形态）直通；非回环
///   端点必须命中 [UrlFetchPolicy] 的允许主机白名单（与 browser 外部
///   CDP 端点 attach 同口径：仅回环或白名单放行）。
///
/// 超时 10s；任何失败返回错误文本不抛出（web_search 失败不得打断 Agent 轮）。
class SearxngSearch {
  SearxngSearch({
    required String baseUrl,
    http.Client? client,
    EgressPolicy? egress,
    UrlFetchPolicy? fetchPolicy,
    this.timeout = const Duration(seconds: 10),
    this.maxResults = 8,
  }) : baseUrl = baseUrl.trim(),
       _client = client,
       _egress = egress,
       _fetchPolicy = fetchPolicy;

  /// 测试注入（DI 接缝，注册表执行层与测试共用，刻意不加
  /// visibleForTesting——lib 侧执行层同样读取）：HTTP client，null =
  /// 生产默认直连；测试注入 mock 避免真实出网。
  static http.Client? debugClientForTest;

  /// 测试注入：注册表执行层的 egress 策略覆盖（null = 按
  /// CommandPolicy.egressPolicyCached() 读 prefs，读取失败按未配置处理）。
  static EgressPolicy? debugEgressForTest;

  /// 设置原文归一：空白 = 未配置（返回 null）。runner 注册开关与执行层共用。
  static String? configuredBaseUrlFrom(String? raw) {
    final t = raw?.trim() ?? '';
    return t.isEmpty ? null : t;
  }

  final String baseUrl;
  final http.Client? _client;
  final EgressPolicy? _egress;
  final UrlFetchPolicy? _fetchPolicy;
  final Duration timeout;
  final int maxResults;

  /// 目标 host 归一（小写、剥尾点 FQDN，与 url_fetch_policy 同口径）。
  static String _hostOf(Uri uri) {
    var host = uri.host.toLowerCase().trim();
    if (host.endsWith('.')) host = host.substring(0, host.length - 1);
    return host;
  }

  /// 回环 host 判定：localhost（含子域）、127.0.0.0/8 IPv4 字面量、::1
  /// 与 IPv4-mapped 回环。SearXNG docker 默认即 127.0.0.1 形态。
  static bool _isLoopbackHost(String host) {
    if (host == 'localhost' || host.endsWith('.localhost')) return true;
    if (host == '::1' || host == '::ffff:127.0.0.1') return true;
    final v4 = RegExp(r'^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$')
        .firstMatch(host);
    if (v4 == null) return false;
    final first = int.tryParse(v4.group(1)!);
    if (first == null) return false;
    for (var i = 1; i <= 4; i++) {
      final p = int.tryParse(v4.group(i)!);
      if (p == null || p < 0 || p > 255) return false;
    }
    return first == 127;
  }

  /// egress/host 白名单校验。返回 null = 放行；非 null = 拒绝文案。
  String? checkTarget() {
    final uri = Uri.tryParse(baseUrl);
    if (uri == null) return 'SearXNG 地址无效：$baseUrl';
    if (uri.scheme != 'http' && uri.scheme != 'https') {
      return 'SearXNG 地址仅支持 http(s)：$baseUrl';
    }
    if (uri.host.isEmpty) return 'SearXNG 地址缺少主机：$baseUrl';
    if (uri.userInfo.isNotEmpty) return '拒绝带用户信息的地址：$baseUrl';
    final host = _hostOf(uri);
    final egress = _egress;
    if (egress != null && egress.configured) {
      // 同款允许逻辑（CommandPolicy.checkEgress）：deny 优先；
      // allow 配置且未命中即拒。
      final port = uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80);
      final target = EgressHostRef(host, port);
      if (egress.denyMatches(target)) {
        return 'SearXNG 地址命中出口策略 deny 列表：$host';
      }
      if (egress.allow.isNotEmpty && !egress.allowMatches(target)) {
        return 'SearXNG 地址不在出口策略 allow 白名单：$host';
      }
      return null;
    }
    // 未配置 egress：host 白名单校验——回环直通，非回环须命中允许主机。
    if (_isLoopbackHost(host)) return null;
    final policy = _fetchPolicy ?? UrlFetchPolicy();
    if (!policy.hostAllowed(host)) {
      return 'SearXNG 非回环端点未加入允许主机白名单（agentEgressAllow）：$host';
    }
    return null;
  }

  /// 执行搜索。失败一律返回 ok=false 的错误文本（不抛出）。
  Future<AgentToolResult> search(String query) async {
    final q = query.trim();
    if (q.isEmpty) {
      return AgentToolResult(ok: false, output: 'query 不能为空');
    }
    try {
      final base = Uri.parse(baseUrl);
      var path = base.path;
      if (path.endsWith('/')) path = path.substring(0, path.length - 1);
      final target = base.replace(
        path: '$path/search',
        queryParameters: {'q': q, 'format': 'json'},
      );
      // 注入 client（测试/mock）不归本类关闭；仅自建 http.Client 请求后关闭。
      final injected = _client ?? debugClientForTest;
      final client = injected ?? http.Client();
      final http.Response resp;
      try {
        resp = await client.get(target).timeout(timeout);
      } finally {
        if (injected == null) client.close();
      }
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        return AgentToolResult(
          ok: false,
          output: 'SearXNG HTTP ${resp.statusCode}：$q',
        );
      }
      final decoded =
          jsonDecode(utf8.decode(resp.bodyBytes, allowMalformed: true));
      if (decoded is! Map) {
        return AgentToolResult(
          ok: false,
          output: 'SearXNG 返回格式异常（非 JSON 对象）：$q',
        );
      }
      final results = decoded['results'];
      if (results is! List) {
        return AgentToolResult(
          ok: false,
          output: 'SearXNG 返回缺少 results：$q',
        );
      }
      final lines = <String>[];
      var n = 0;
      for (final item in results) {
        if (n >= maxResults) break;
        if (item is! Map) continue;
        final title = '${item['title'] ?? ''}'.trim();
        final url = '${item['url'] ?? ''}'.trim();
        final content = '${item['content'] ?? ''}'.trim();
        if (title.isEmpty && url.isEmpty && content.isEmpty) continue;
        n++;
        lines.add('$n. ${title.isEmpty ? '（无标题）' : title}\n'
            '   $url\n'
            '   ${content.isEmpty ? '（无摘要）' : content}');
      }
      final host = _hostOf(base);
      final body = lines.isEmpty
          ? 'SearXNG 搜索「$q」：无结果'
          : 'SearXNG 搜索「$q」结果（$n 条）：\n${lines.join('\n')}';
      final output = wrapUntrustedToolOutput(
        source: 'web_search:$host',
        body: body,
      );
      return AgentToolResult(
        ok: true,
        untrusted: true,
        source: 'web_search:$host',
        output: output,
      );
    } on TimeoutException {
      return AgentToolResult(ok: false, output: 'SearXNG 搜索超时：$q');
    } catch (e) {
      try {
        AppLogger.instance.warn('agent', 'SearXNG 搜索失败：$e');
      } catch (_) {}
      return AgentToolResult(ok: false, output: 'SearXNG 搜索失败：$e');
    }
  }
}
