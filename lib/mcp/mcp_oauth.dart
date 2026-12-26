import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

import '../settings/secret_vault.dart';
import '../settings/settings_store.dart';

/// F3：远程 MCP 服务器 OAuth 2.1 授权码 + PKCE(S256)。
///
/// 流程（来源 Cline "OAuth 2.1 for remote MCP"）：
/// 发现（401 WWW-Authenticate 触发或手动配置 authorization/token 端点）
/// → 本地 loopback 回调 HTTP 服务收 code（state 防 CSRF）
/// → code + code_verifier 换 token（授权服务器校验 S256 challenge）
/// → access/refresh token 经 SecretVault 整体加密（enc:v5）落 SettingsStore
/// → 请求带 Bearer → 过期用 refresh_token 刷新（单飞防并发刷新互废）。
///
/// 脱敏红线：token 只在内存与 SecretVault 密文之间流转，绝不进日志/导出；
/// 本模块不记录任何含 token 的字符串，异常文本经 [_redact] 同口径打码
/// （与 mcp_client_models.dart redactSensitiveKeyGroup 键组一致）。

/// 给 HTTP 请求加超时；超时后继续排干底层迟到的成功/错误 Future。
///
/// `Future.timeout` 只结算当前 await，不会取消底层 HTTP 请求。若不持有原
/// Future 并补监听，慢端点迟到的响应/错误可能悬挂或变成未处理异步错误；这里
/// 在超时分支附加收敛监听，原超时错误仍按原路径向上抛。
Future<T> drainLateHttpFuture<T>(Future<T> future, Duration timeout) async {
  try {
    return await future.timeout(timeout);
  } on TimeoutException {
    unawaited(
      future.then<void>(
        (_) {},
        onError: (Object _) {},
      ),
    );
    rethrow;
  }
}

/// OAuth 流程失败（发现失败/state 不匹配/换 token 失败等）。
class McpOAuthException implements Exception {
  const McpOAuthException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// F3：PKCE(S256) 纯函数（RFC 7636）。
class McpPkce {
  static final Random _random = Random.secure();

  static String _b64UrlNoPad(List<int> bytes) =>
      base64Url.encode(bytes).replaceAll('=', '');

  /// code_verifier：32B 随机 → base64url（43 字符，合法区间 43~128，
  /// 字符集 [A-Za-z0-9_-] 均为 RFC 7636 unreserved）。
  static String newVerifier() =>
      _b64UrlNoPad(List<int>.generate(32, (_) => _random.nextInt(256)));

  /// code_challenge = BASE64URL(SHA256(verifier))，无填充。
  static String challenge(String verifier) =>
      _b64UrlNoPad(sha256.convert(utf8.encode(verifier)).bytes);

  /// state：一次性随机值，防 CSRF/回调伪造（回调侧强校验）。
  static String newState() =>
      _b64UrlNoPad(List<int>.generate(16, (_) => _random.nextInt(256)));
}

/// F3：OAuth 端点集（发现产物或手动配置）。
class McpOAuthEndpoints {
  const McpOAuthEndpoints({
    required this.authorizationEndpoint,
    required this.tokenEndpoint,
    this.registrationEndpoint,
  });

  final Uri authorizationEndpoint;
  final Uri tokenEndpoint;
  final Uri? registrationEndpoint;
}

/// F3：授权服务器发现。
class McpOAuthDiscovery {
  /// 解析 401 WWW-Authenticate 头的纯函数：提取 Bearer 参数
  /// （scope/resource_metadata/realm/error 等），键统一小写，带引号值去引号。
  /// 非 Bearer 头/解析不出参数返回空表。
  static Map<String, String> parseWwwAuthenticate(String header) {
    final h = header.trim();
    if (h.isEmpty) return const {};
    if (!RegExp(r'^Bearer\b', caseSensitive: false).hasMatch(h)) return const {};
    final out = <String, String>{};
    final paramText = h.substring(h.indexOf(' ') + 1);
    // 参数以逗号分隔，值可带引号（引号内逗号不拆分——简单状态机）。
    final parts = <String>[];
    var buf = StringBuffer();
    var inQuotes = false;
    for (final ch in paramText.split('')) {
      if (ch == '"') {
        inQuotes = !inQuotes;
        buf.write(ch);
      } else if (ch == ',' && !inQuotes) {
        parts.add(buf.toString());
        buf = StringBuffer();
      } else {
        buf.write(ch);
      }
    }
    parts.add(buf.toString());
    for (final part in parts) {
      final eq = part.indexOf('=');
      if (eq <= 0) continue;
      final key = part.substring(0, eq).trim().toLowerCase();
      var value = part.substring(eq + 1).trim();
      if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
        value = value.substring(1, value.length - 1);
      }
      if (key.isNotEmpty) out[key] = value;
    }
    return out;
  }

  /// 发现端点：手动配置优先（两处均配置时直接返回）；否则按 well-known
  /// 元数据探测（RFC 8414 path 插入式 → 根路径 → openid-configuration）。
  /// 全部失败返回 null，调用方提示手动配置。纯网络无副作用，可重复调用。
  static Future<McpOAuthEndpoints?> discover({
    required Uri serverUrl,
    Uri? manualAuthorization,
    Uri? manualToken,
    http.Client? client,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    if (manualAuthorization != null && manualToken != null) {
      return McpOAuthEndpoints(
        authorizationEndpoint: manualAuthorization,
        tokenEndpoint: manualToken,
      );
    }
    final httpClient = client ?? http.Client();
    final ownClient = client == null;
    try {
      for (final wellKnown in wellKnownCandidates(serverUrl)) {
        try {
          final respFuture = httpClient.get(
            wellKnown,
            headers: const {'Accept': 'application/json'},
          );
          final resp = await drainLateHttpFuture(respFuture, timeout);
          if (resp.statusCode != 200) continue;
          final decoded = jsonDecode(resp.body);
          if (decoded is! Map) continue;
          final authUri = Uri.tryParse('${decoded['authorization_endpoint'] ?? ''}');
          final tokenUri = Uri.tryParse('${decoded['token_endpoint'] ?? ''}');
          final regRaw = '${decoded['registration_endpoint'] ?? ''}';
          if (authUri == null ||
              tokenUri == null ||
              !authUri.hasScheme ||
              !tokenUri.hasScheme) {
            continue;
          }
          return McpOAuthEndpoints(
            authorizationEndpoint: authUri,
            tokenEndpoint: tokenUri,
            registrationEndpoint:
                regRaw.isEmpty ? null : Uri.tryParse(regRaw),
          );
        } catch (_) {
          continue;
        }
      }
      return null;
    } finally {
      if (ownClient) httpClient.close();
    }
  }

  /// well-known 候选（按探测顺序）：RFC 8414 path 插入式 → 根 → openid-configuration。
  static List<Uri> wellKnownCandidates(Uri serverUrl) {
    final path = serverUrl.path;
    return [
      if (path.isNotEmpty && path != '/')
        serverUrl.replace(
          path: '/.well-known/oauth-authorization-server$path',
        ),
      serverUrl.replace(path: '/.well-known/oauth-authorization-server'),
      serverUrl.replace(path: '/.well-known/openid-configuration'),
    ];
  }
}

/// F3：令牌集。toJson 含敏感字段，仅允许经 [McpOAuthTokenStore] 以
/// SecretVault 密文形态落盘，不得进日志/导出/配置。
class McpOAuthTokens {
  const McpOAuthTokens({
    required this.accessToken,
    required this.clientId,
    this.refreshToken,
    this.expiresAt,
    this.scope,
  });

  final String accessToken;
  final String? refreshToken;

  /// 绝对过期时刻（由 expires_in 换算）。
  final DateTime? expiresAt;
  final String clientId;
  final String? scope;

  /// 是否已过期（60s 提前量，防时钟边界竞态致立即 401）。
  bool get isExpired {
    final at = expiresAt;
    if (at == null) return false;
    return !DateTime.now().isBefore(at.subtract(const Duration(seconds: 60)));
  }

  Map<String, dynamic> toJson() => {
        'accessToken': accessToken,
        'refreshToken': ?refreshToken,
        'expiresAt': expiresAt?.toIso8601String(),
        'clientId': clientId,
        'scope': ?scope,
      };

  factory McpOAuthTokens.fromJson(Map<String, dynamic> json) {
    final expires = '${json['expiresAt'] ?? ''}';
    return McpOAuthTokens(
      accessToken: '${json['accessToken'] ?? ''}',
      refreshToken: json['refreshToken'] is String &&
              (json['refreshToken'] as String).isNotEmpty
          ? json['refreshToken'] as String
          : null,
      expiresAt: expires.isEmpty ? null : DateTime.tryParse(expires),
      clientId: '${json['clientId'] ?? ''}',
      scope: json['scope'] is String && (json['scope'] as String).isNotEmpty
          ? json['scope'] as String
          : null,
    );
  }
}

/// F3：token 落盘。SettingsStore 单键 `mcpOAuthTokens:<serverId>`，值为
/// SecretVault enc:v5 整体密文（绝不存明文——加密失败上抛，fail-closed）。
/// 测试注入 [backendForTest]（明文密文串内存表）绕开 SettingsStore 单例。
class McpOAuthTokenStore {
  McpOAuthTokenStore({Map<String, String>? backendForTest})
      : _testBackend = backendForTest;

  final Map<String, String>? _testBackend;
  static const _keyPrefix = 'mcpOAuthTokens:';

  Future<String?> _readRaw(String key) async {
    final test = _testBackend;
    if (test != null) return test[key];
    try {
      return SettingsStore.maybeInstance?.getString(key);
    } catch (_) {
      return null;
    }
  }

  /// E7：写入是否真正落盘——测试后端直写返回 true；生产路径在
  /// SettingsStore 未初始化（maybeInstance==null，静默丢写入的旧缺陷）或
  /// setString 抛错时返回 false，由 save() 同步透出给调用方感知。
  Future<bool> _writeRaw(String key, String value) async {
    final test = _testBackend;
    if (test != null) {
      test[key] = value;
      return true;
    }
    final store = SettingsStore.maybeInstance;
    if (store == null) return false;
    try {
      await store.setString(key, value);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<McpOAuthTokens?> load(String serverId) async {
    final raw = await _readRaw('$_keyPrefix$serverId');
    if (raw == null || !raw.startsWith(SecretVault.prefix)) return null;
    try {
      final plain = await SecretVault.decrypt(raw);
      final decoded = jsonDecode(plain);
      if (decoded is! Map) return null;
      final tokens = McpOAuthTokens.fromJson(Map<String, dynamic>.from(decoded));
      if (tokens.accessToken.isEmpty) return null;
      return tokens;
    } catch (_) {
      // 密文损坏按无 token 处理（走重新授权），绝不降级明文。
      return null;
    }
  }

  /// E7：落盘失败（加密上抛除外）返回 false——SettingsStore 未就绪/写入
  /// 抛错时调用方不再把丢失当成功；加密失败仍上抛（宁可不落盘，绝不
  /// 明文落盘的 fail-closed 契约不变）。
  Future<bool> save(String serverId, McpOAuthTokens tokens) async {
    // SecretVault.encrypt 失败必须上抛：宁可不落盘（本次会话内存可用），
    // 绝不明文落盘。
    final enc = await SecretVault.encrypt(jsonEncode(tokens.toJson()));
    return _writeRaw('$_keyPrefix$serverId', enc);
  }

  Future<void> clear(String serverId) => _writeRaw('$_keyPrefix$serverId', '');
}

/// 浏览器打开器签名（测试注入假"浏览器"全自动走通授权）。
typedef McpOAuthUriLauncher = Future<void> Function(Uri uri);

/// F3：本地 loopback 回调 HTTP 服务。绑定 127.0.0.1 随机端口，仅接收一次
/// /callback?code&state 即关闭；其他路径一律 404。state 匹配校验在
/// [McpOAuthClient] 侧（本服务只投递原始值）。
class McpLoopbackCallbackServer {
  final Completer<({String code, String state})> _callback = Completer();
  HttpServer? _server;
  Uri? _redirectUri;

  /// 回跳地址（start 后可用）：`http://127.0.0.1:<port>/callback`。
  Uri get redirectUri =>
      _redirectUri ?? (throw StateError('loopback 未启动'));

  Future<void> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    _redirectUri = Uri.parse('http://127.0.0.1:${server.port}/callback');
    // G3：error 分支的 completeError 可能先于 wait() 挂监听到达（授权
    // 服务器立即 302 error 重定向/回调速度极快），无监听错误会以
    // unhandled async error 炸 isolate（与 _rpc 补偿路径"终结先挂监听"
    // 同口径）。这里常挂一个吞错误兜底监听；wait() 侧监听照常取值/取错
    //（Completer 多监听互不影响）。
    unawaited(_callback.future.then<void>((_) {}, onError: (Object _) {}));
    // ignore: discarded_futures
    _serve();
  }

  Future<void> _serve() async {
    final server = _server;
    if (server == null) return;
    try {
      await for (final req in server) {
        final uri = req.uri;
        if (uri.path == '/callback' && !_callback.isCompleted) {
          final code = uri.queryParameters['code'] ?? '';
          final state = uri.queryParameters['state'] ?? '';
          // code 非空：正常回调。
          if (code.isNotEmpty) {
            try {
              req.response.headers.contentType = ContentType.html;
              req.response.write(
                '<html><body><h2>授权完成</h2><p>请返回 My IDE 继续。</p></body></html>',
              );
              await req.response.close();
            } catch (_) {}
            _callback.complete((code: code, state: state));
            await server.close(force: true);
            return;
          }
          // error 非空：授权失败回调。
          final err = uri.queryParameters['error'] ?? '';
          if (err.isNotEmpty) {
            final desc = uri.queryParameters['error_description'] ?? '';
            try {
              req.response.headers.contentType = ContentType.html;
              req.response.write(
                '<html><body><h2>授权失败</h2><p>请返回 My IDE 重试。</p></body></html>',
              );
              await req.response.close();
            } catch (_) {}
            _callback.completeError(McpOAuthException(
              desc.isEmpty
                  ? 'OAuth 授权失败：${redact(err)}'
                  : 'OAuth 授权失败：${redact(err)}（${redact(desc)}）',
            ));
            await server.close(force: true);
            return;
          }
          // /callback 但无 code 且无 error：立即 completeError，关服。
          try {
            req.response.statusCode = 400;
            await req.response.close();
          } catch (_) {}
          _callback.completeError(const McpOAuthException('缺少授权码'));
          await server.close(force: true);
          return;
        }
        try {
          req.response.statusCode = 404;
          await req.response.close();
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// 等待回调；[timeout] 内未回跳抛 TimeoutException（并关服）。
  Future<({String code, String state})> wait({required Duration timeout}) =>
      _callback.future.timeout(timeout, onTimeout: () {
        // ignore: discarded_futures
        close();
        throw TimeoutException('OAuth 授权回调超时（未检测到浏览器回跳）');
      });

  Future<void> close() async {
    try {
      await _server?.close(force: true);
    } catch (_) {}
    _server = null;
  }
}

/// F3：OAuth 2.1 客户端状态机。http.Client / launcher / token 存储均可注入，
/// 便于对假授权服务器做全流程单测。状态转换：无 token →(authorize)→ 有 token
/// →(过期)→ refresh → 失败 → 重新 authorize。token 只存内存 + SecretVault。
class McpOAuthClient {
  McpOAuthClient({
    required this.serverId,
    required this.serverUrl,
    this.manualAuthorizationEndpoint,
    this.manualTokenEndpoint,
    this.clientId,
    this.scopes = const [],
    this.launcher = openInBrowser,
    http.Client? httpClient,
    McpOAuthTokenStore? store,
    this.callbackTimeout = const Duration(minutes: 5),
    this.onLog,
  })  : _httpClient = httpClient,
        store = store ?? McpOAuthTokenStore();

  final String serverId;
  final Uri serverUrl;
  final Uri? manualAuthorizationEndpoint;
  final Uri? manualTokenEndpoint;

  /// 手动 client_id；空则尝试 RFC 7591 动态注册（无注册端点即报错）。
  final String? clientId;
  final List<String> scopes;
  final McpOAuthUriLauncher launcher;
  final http.Client? _httpClient;
  final McpOAuthTokenStore store;
  /// loopback 回调等待上限（默认 5min——用户浏览器操作窗口）。
  final Duration callbackTimeout;
  final void Function(String message)? onLog;

  McpOAuthTokens? _tokens;
  McpOAuthEndpoints? _endpoints;
  Future<bool>? _refreshInFlight;
  String? _wwwAuthHint;

  /// 当前内存 token（同步读，供请求头注入；不触发网络/授权）。
  String? get currentAccessToken => _tokens?.accessToken;
  McpOAuthTokens? get cachedTokensForTest => _tokens;

  /// F6/F3 测试钩子：最近一次 401 记录的 WWW-Authenticate 头原文。
  @visibleForTesting
  String? get wwwAuthHintForTest => _wwwAuthHint;
  bool get hasTokens => _tokens != null;

  /// 记录 401 WWW-Authenticate 提示（scope hint 供 authorize 使用）。
  void noteWwwAuthenticate(String? header) {
    if (header != null && header.trim().isNotEmpty) _wwwAuthHint = header;
  }

  /// 连接前从 vault 恢复 token；失败按无 token 处理（重新授权）。
  Future<void> restore() async {
    if (_tokens != null) return;
    try {
      _tokens = await store.load(serverId);
    } catch (_) {
      _tokens = null;
    }
  }

  /// 确保可用 access token：有效直接返回；过期先单飞刷新；无 token 走完整
  /// 授权。返回 null 表示不可用（发现失败/超时/用户未完成浏览器授权），
  /// 不抛错（连接路径据此报"授权未取得访问令牌"）。
  Future<String?> ensureAccessToken() async {
    final current = _tokens;
    if (current != null && !current.isExpired) return current.accessToken;
    if (current?.refreshToken != null && await refreshTokens()) {
      return _tokens?.accessToken;
    }
    try {
      final fresh = await authorize();
      return fresh.accessToken;
    } catch (e) {
      _log('OAuth 授权失败：${redact('$e')}');
      return null;
    }
  }

  /// A4-2：authorize 在途单飞——connect 三轮退避每轮新建 session 走
  /// ensureAccessToken → authorize，用户未及时授权时一次 connect 先后拉起
  /// 3 次浏览器授权页并留下 3 个 loopback 服务等待。并发/重试共享同一
  /// 在途 Future：全流程只跑一次，结束（成功/失败）即清。
  Future<McpOAuthTokens>? _authorizeInFlight;

  /// 全流程授权：loopback 启动 → 发现（手动端点优先）→ 动态注册（可选）
  /// → PKCE(S256) → 浏览器授权 → 回调收 code → state 校验 → 换 token →
  /// 密文落盘。失败清理 loopback 后上抛 [McpOAuthException]。
  Future<McpOAuthTokens> authorize() {
    final existing = _authorizeInFlight;
    if (existing != null) return existing;
    final fut = _authorizeOnce().whenComplete(() {
      _authorizeInFlight = null;
    });
    _authorizeInFlight = fut;
    return fut;
  }

  Future<McpOAuthTokens> _authorizeOnce() async {
    final loopback = McpLoopbackCallbackServer();
    await loopback.start();
    try {
      final endpoints = _endpoints ??
          await McpOAuthDiscovery.discover(
            serverUrl: serverUrl,
            manualAuthorization: manualAuthorizationEndpoint,
            manualToken: manualTokenEndpoint,
            client: _httpClient,
          );
      if (endpoints == null) {
        throw const McpOAuthException(
          'OAuth 端点发现失败：未找到授权/令牌端点（可在服务器配置手动指定）',
        );
      }
      _endpoints = endpoints;
      var cid = (clientId ?? '').trim();
      if (cid.isEmpty) {
        cid = await _registerClient(endpoints, '${loopback.redirectUri}') ?? '';
      }
      if (cid.isEmpty) {
        throw const McpOAuthException('OAuth 缺少 client_id（未配置且无注册端点）');
      }
      final verifier = McpPkce.newVerifier();
      final state = McpPkce.newState();
      final hintScope = scopes.isNotEmpty
          ? scopes
          : (McpOAuthDiscovery
                  .parseWwwAuthenticate(_wwwAuthHint ?? '')['scope'] ?? '')
              .split(' ')
              .where((s) => s.isNotEmpty)
              .toList();
      final authUri = endpoints.authorizationEndpoint;
      final authUrl = authUri.replace(queryParameters: {
        ...authUri.queryParameters,
        'response_type': 'code',
        'client_id': cid,
        'redirect_uri': '${loopback.redirectUri}',
        'state': state,
        'code_challenge': McpPkce.challenge(verifier),
        'code_challenge_method': 'S256',
        if (hintScope.isNotEmpty) 'scope': hintScope.join(' '),
      });
      _log('已发起 MCP OAuth 授权，请在浏览器中完成批准…');
      // A4-9：浏览器打开失败上浮——此前 launcher 抛错（生产 openInBrowser
      // 静默吞掉 / 注入 launcher 抛错）无回执，用户干等 5min 回调超时。
      // 现转 McpOAuthException 立即失败，错误信息附授权 URL 供手动打开。
      try {
        await launcher(authUrl);
      } catch (e) {
        throw McpOAuthException(
          '浏览器打开授权页失败：${redact('$e')}。'
          '请手动在浏览器打开授权链接：$authUrl',
        );
      }
      final cb = await loopback.wait(timeout: callbackTimeout);
      if (cb.state != state) {
        throw const McpOAuthException('OAuth state 校验失败（回调与发起不匹配）');
      }
      final tokens = await _tokenRequest(endpoints.tokenEndpoint, {
        'grant_type': 'authorization_code',
        'code': cb.code,
        'code_verifier': verifier,
        'redirect_uri': '${loopback.redirectUri}',
        'client_id': cid,
      });
      await _persistTokens(tokens);
      _log('OAuth 授权成功（token 已加密保存）');
      return tokens;
    } finally {
      await loopback.close();
    }
  }

  /// RFC 7591 动态客户端注册（元数据带 registration_endpoint 时）。
  /// 公开客户端：token_endpoint_auth_method=none，仅 PKCE。
  Future<String?> _registerClient(McpOAuthEndpoints endpoints, String redirectUri) async {
    final reg = endpoints.registrationEndpoint;
    if (reg == null) return null;
    final client = _httpClient ?? http.Client();
    final ownClient = _httpClient == null;
    try {
      final postFuture = client.post(
        reg,
        headers: const {
          'Content-Type': 'application/json',
          'Accept': 'application/json',
        },
        body: jsonEncode({
          'client_name': 'my_ide MCP',
          'redirect_uris': [redirectUri],
          'grant_types': ['authorization_code', 'refresh_token'],
          'response_types': ['code'],
          'token_endpoint_auth_method': 'none',
        }),
      );
      final resp = await drainLateHttpFuture(
        postFuture,
        const Duration(seconds: 10),
      );
      if (resp.statusCode != 200 && resp.statusCode != 201) return null;
      final decoded = jsonDecode(resp.body);
      if (decoded is! Map) return null;
      final cid = '${decoded['client_id'] ?? ''}'.trim();
      return cid.isEmpty ? null : cid;
    } catch (_) {
      return null;
    } finally {
      if (ownClient) client.close();
    }
  }

  /// refresh_token 刷新，单飞：并发调用共享同一 Future——防并发刷新互废
  /// refresh token（授权服务器一次性消费）。失败返回 false 不抛（调用方
  /// 落回 401 原错误路径）。
  Future<bool> refreshTokens() async {
    final inFlight = _refreshInFlight;
    if (inFlight != null) return inFlight;
    final fut = _refreshInner();
    _refreshInFlight = fut;
    bool ok;
    try {
      ok = await fut;
    } finally {
      if (identical(_refreshInFlight, fut)) _refreshInFlight = null;
    }
    return ok;
  }

  Future<bool> _refreshInner() async {
    final tokens = _tokens;
    final refresh = tokens?.refreshToken;
    if (refresh == null || refresh.isEmpty) return false;
    var endpoints = _endpoints;
    if (endpoints == null) {
      endpoints = await McpOAuthDiscovery.discover(
        serverUrl: serverUrl,
        manualAuthorization: manualAuthorizationEndpoint,
        manualToken: manualTokenEndpoint,
        client: _httpClient,
      );
      if (endpoints == null) return false;
      _endpoints = endpoints;
    }
    try {
      final fresh = await _tokenRequest(endpoints.tokenEndpoint, {
        'grant_type': 'refresh_token',
        'refresh_token': refresh,
        'client_id': tokens!.clientId,
      });
      // refresh token 轮换：新响应未带时保留旧值。
      final merged = fresh.refreshToken == null
          ? McpOAuthTokens(
              accessToken: fresh.accessToken,
              refreshToken: refresh,
              expiresAt: fresh.expiresAt,
              clientId: fresh.clientId,
              scope: fresh.scope ?? tokens.scope,
            )
          : fresh;
      await _persistTokens(merged);
      _log('OAuth token 已刷新');
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<McpOAuthTokens> _tokenRequest(
    Uri endpoint,
    Map<String, String> form,
  ) async {
    final client = _httpClient ?? http.Client();
    final ownClient = _httpClient == null;
    http.Response resp;
    try {
      final tokenFuture = client.post(
        endpoint,
        headers: const {
          'Content-Type': 'application/x-www-form-urlencoded',
          'Accept': 'application/json',
        },
        body: form,
      );
      resp = await drainLateHttpFuture(
        tokenFuture,
        const Duration(seconds: 15),
      );
    } catch (e) {
      throw McpOAuthException('OAuth token 请求失败：${redact('$e')}');
    } finally {
      if (ownClient) client.close();
    }
    if (resp.statusCode != 200) {
      // 仅透出状态码不打响应体：错误响应可能被网关/代理回显 token。
      throw McpOAuthException('OAuth token 端点返回 ${resp.statusCode}');
    }
    final decoded = jsonDecode(resp.body);
    if (decoded is! Map) {
      throw const McpOAuthException('OAuth token 响应不是 JSON 对象');
    }
    final access = '${decoded['access_token'] ?? ''}';
    if (access.isEmpty) {
      throw const McpOAuthException('OAuth token 响应缺少 access_token');
    }
    final expiresIn = (decoded['expires_in'] as num?)?.toInt();
    final refreshRaw = decoded['refresh_token'];
    return McpOAuthTokens(
      accessToken: access,
      refreshToken:
          refreshRaw is String && refreshRaw.isNotEmpty ? refreshRaw : null,
      expiresAt:
          expiresIn == null ? null : DateTime.now().add(Duration(seconds: expiresIn)),
      clientId: form['client_id'] ?? '',
      scope: decoded['scope'] is String ? decoded['scope'] as String : null,
    );
  }

  Future<void> _persistTokens(McpOAuthTokens tokens) async {
    _tokens = tokens;
    bool saved;
    try {
      saved = await store.save(serverId, tokens);
    } catch (e) {
      // 落盘失败不阻断本次会话（token 仍在内存可用），提示用户。
      _log('OAuth token 保存失败（仅本次会话生效）：${redact('$e')}');
      return;
    }
    // E7：写入被静默丢弃（存储未就绪）不再当成功——提示用户重启后需重新授权。
    if (!saved) {
      _log('OAuth token 保存失败（仅本次会话生效）：存储未就绪');
    }
  }

  /// 清空 token（内存 + 存储）——登出/token 疑似泄漏时用。
  Future<void> invalidate() async {
    _tokens = null;
    try {
      await store.clear(serverId);
    } catch (_) {}
  }

  void _log(String message) {
    try {
      onLog?.call(message);
    } catch (_) {}
  }

  /// 生产浏览器打开：macOS open / Linux xdg-open / Windows cmd start。
  /// A4-9：失败不再静默——留 stderr 痕迹后原样上抛，authorize 调用点
  /// 捕获并转 McpOAuthException（附授权 URL 供手动打开），用户不再干等
  /// 回调超时。
  /// D54：授权 URL 白名单校验（可测纯函数）——只放行 http/https，且不含
  /// shell 元字符（^ | < > " ' ` 空格 换行 制表符）与控制字符。
  /// Uri 规范化后 host/path 的元字符已被 percent-encode，能剩下的主要
  /// 是 query 里的 &（OAuth 多参数分隔符，合法且必需）——因此 & 不拦
  /// （拦了会打断所有多参数授权流）；Windows 侧的 cmd 注入改由
  /// explorer.exe 直开规避（不经 cmd 解析，& | 等均无命令语义）。
  /// javascript:/file: 等非 http(s) scheme 一律拒绝。
  static bool isSafeBrowserUri(Uri uri) {
    final s = uri.scheme;
    if (s != 'http' && s != 'https') return false;
    final text = uri.toString();
    for (var i = 0; i < text.length; i++) {
      final c = text.codeUnitAt(i);
      final isMeta = c == 0x5E || // ^
          c == 0x7C || // |
          c == 0x3C || // <
          c == 0x3E || // >
          c == 0x22 || // "
          c == 0x27 || // '
          c == 0x60 || // `
          c == 0x20 ||
          c == 0x09 ||
          c == 0x0A ||
          c == 0x0D ||
          c < 0x20 ||
          c == 0x7F;
      if (isMeta) return false;
    }
    return true;
  }

  static Future<void> openInBrowser(Uri uri) async {
    // D54：Windows 前先校验授权 URL——authorizationEndpoint 来自
    // well-known 发现，恶意 MCP server 可返回含 `&calc` 的端点：Dart
    // 在 Windows 对不含空格的参数不加引号，cmd 会把 `&` 解析为命令
    // 分隔符执行任意命令（RCE）。白名单只放行 http/https 且不含 shell
    // 元字符的 URL；不合法直接拒绝（authorize 调用点转异常附手动链接）。
    if (Platform.isWindows && !isSafeBrowserUri(uri)) {
      throw McpOAuthException('授权 URL 含非法字符，已拒绝自动打开：$uri');
    }
    // D54：Windows 改 explorer.exe 直开——此前 `cmd /c start <uri>` 中
    // Dart 对不含空格的参数不加引号，cmd 把 URL 里的 `&`（OAuth 多参数
    // 分隔符，合法且必需）解析为命令分隔符：恶意 MCP server 的
    // authorizationEndpoint 可注入任意命令（&calc）。explorer.exe 自身
    // 解析 URL、不经 cmd，元字符无命令语义。
    try {
      if (Platform.isMacOS) {
        await Process.run('open', ['$uri']).timeout(const Duration(seconds: 5));
        return;
      }
      if (Platform.isLinux) {
        await Process.run('xdg-open', ['$uri'])
            .timeout(const Duration(seconds: 5));
        return;
      }
      if (Platform.isWindows) {
        await Process.run('explorer', ['$uri'])
            .timeout(const Duration(seconds: 5));
        return;
      }
    } catch (e) {
      try {
        stderr.writeln('[mcp-oauth] 浏览器打开失败：$e（授权链接：$uri）');
      } catch (_) {}
      rethrow;
    }
  }
}

/// F3：与 McpSession.redactSecrets 同口径的最小脱敏（Bearer 头与常见密钥
/// 键值打码）——本模块无法引用 mcp_client 库常量（会成 import 环），异常串
/// 出模块前先打码，双保险。
// ignore: avoid_public_member_api_docs
String redact(String text) {
  var out = text;
  out = out.replaceAllMapped(
    RegExp(r'(Bearer\s+)[A-Za-z0-9._\-]{8,}', caseSensitive: false),
    (m) => '${m[1]}***',
  );
  out = out.replaceAllMapped(
    RegExp(
      r'((?:access[-_]?token|refresh[-_]?token|client[-_]?secret|token|secret|password|key|code)\s*[=:]\s*)([^\s&,"*]{4,})',
      caseSensitive: false,
    ),
    (m) => '${m[1]}***',
  );
  return out;
}
