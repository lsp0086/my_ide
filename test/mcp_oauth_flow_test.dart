import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_ide/mcp/mcp_client.dart';
import 'package:my_ide/mcp/mcp_config.dart';
import 'package:my_ide/mcp/mcp_oauth.dart';
import 'package:my_ide/settings/secret_vault.dart';

/// F3 集成测试：远程 MCP 服务器 OAuth 2.1 + PKCE(S256) 全流程——
/// 假授权服务器（发现→授权→PKCE 校验→token 存储→调用带 token→401 刷新
/// →导出/日志无 token）。

/// 假授权服务器：well-known 发现 + 授权端点（302 回 loopback）+ token 端点
/// （强制校验 PKCE S256 / code / redirect_uri / client_id / refresh 轮换）。
class _FakeAuthServer {
  HttpServer? _server;
  int port = 0;

  // 授权端点捕获。
  String? issuedCode;
  String? capturedChallenge;
  String? capturedChallengeMethod;
  String? capturedRedirectUri;
  String? capturedClientId;
  String? capturedScope;

  // token 端点台账。
  final tokenRequests = <Map<String, String>>[];
  int refreshGrantCount = 0;
  String currentRefreshToken = 'rt-1';

  /// 故障注入：授权端点记录错误的 challenge（模拟中间人/坏 server），
  /// 用于验证 token 端点 PKCE 校验拒绝 → 客户端收到 McpOAuthException。
  bool corruptChallenge = false;

  Future<void> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    port = server.port;
    // ignore: discarded_futures
    _serve();
  }

  Future<void> close() async {
    try {
      await _server?.close(force: true);
    } catch (_) {}
    _server = null;
  }

  Future<void> _serve() async {
    final server = _server;
    if (server == null) return;
    try {
      await for (final req in server) {
        await _handle(req);
      }
    } catch (_) {}
  }

  Future<void> _json(HttpRequest req, Object body, {int status = 200}) async {
    req.response.statusCode = status;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(body));
    await req.response.close();
  }

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    if (req.method == 'GET' &&
        path == '/.well-known/oauth-authorization-server/mcp') {
      await _json(req, {
        'issuer': 'http://127.0.0.1:$port',
        'authorization_endpoint': 'http://127.0.0.1:$port/authorize',
        'token_endpoint': 'http://127.0.0.1:$port/token',
      });
      return;
    }
    if (req.method == 'GET' && path == '/authorize') {
      final q = req.uri.queryParameters;
      issuedCode = 'auth-code-xyz';
      capturedChallenge = corruptChallenge
          ? 'E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM'
          : q['code_challenge'];
      capturedChallengeMethod = q['code_challenge_method'];
      capturedRedirectUri = q['redirect_uri'];
      capturedClientId = q['client_id'];
      capturedScope = q['scope'];
      final redirect = Uri.parse(q['redirect_uri'] ?? '').replace(
        queryParameters: {'code': issuedCode!, 'state': q['state'] ?? ''},
      );
      // 302 → 浏览器（测试内假 launcher 的 http.get 自动跟随）回 loopback。
      req.response.statusCode = 302;
      await req.response.redirect(redirect);
      await req.response.close();
      return;
    }
    if (req.method == 'POST' && path == '/token') {
      final body = await utf8.decoder.bind(req).join();
      final form = Uri.splitQueryString(body);
      tokenRequests.add(Map<String, String>.from(form));
      final grant = form['grant_type'];
      if (grant == 'authorization_code') {
        // PKCE(S256) 强校验：S256(code_verifier) 必须等于授权请求的
        // code_challenge；code/redirect_uri/client_id 一并校验。
        final expected = McpPkce.challenge(form['code_verifier'] ?? '');
        if (capturedChallenge == null ||
            capturedChallengeMethod != 'S256' ||
            expected != capturedChallenge ||
            form['code'] != issuedCode ||
            form['redirect_uri'] != capturedRedirectUri ||
            form['client_id'] != capturedClientId) {
          await _json(req, {'error': 'invalid_grant'}, status: 400);
          return;
        }
        currentRefreshToken = 'rt-1';
        await _json(req, {
          'access_token': 'at-1',
          'refresh_token': 'rt-1',
          'expires_in': 3600,
          'token_type': 'Bearer',
        });
        return;
      }
      if (grant == 'refresh_token') {
        refreshGrantCount++;
        if (form['refresh_token'] != currentRefreshToken) {
          await _json(req, {'error': 'invalid_grant'}, status: 400);
          return;
        }
        // 轮换：at-2 / rt-2。
        currentRefreshToken = 'rt-2';
        await _json(req, {
          'access_token': 'at-2',
          'refresh_token': 'rt-2',
          'expires_in': 3600,
        });
        return;
      }
      await _json(req, {'error': 'unsupported_grant_type'}, status: 400);
      return;
    }
    req.response.statusCode = 404;
    await req.response.close();
  }
}

Future<McpOAuthClient> _authorizedClient(
  _FakeAuthServer auth,
  Map<String, String> backend,
) async {
  final client = McpOAuthClient(
    serverId: 'f3-srv',
    serverUrl: Uri.parse('http://127.0.0.1:${auth.port}/mcp'),
    clientId: 'test-client',
    scopes: ['mcp:read'],
    // 假"浏览器"：GET 授权 URL 并跟随 302 回 loopback（模拟用户批准）。
    launcher: (uri) => http.get(uri),
    store: McpOAuthTokenStore(backendForTest: backend),
    callbackTimeout: const Duration(seconds: 10),
  );
  final tokens = await client.authorize();
  expect(tokens.accessToken, 'at-1');
  return client;
}

void main() {
  setUp(() async {
    // SecretVault 测试钩子：走临时目录设备密钥文件，绝不触碰真钥匙串。
    final dir = await Directory.systemTemp.createTemp('mcp-oauth-test-');
    SecretVault.setTestSupportDir(dir.path);
    SecretVault.setTestKeychain(available: false);
  });

  tearDown(() async {
    SecretVault.setTestSupportDir(null);
    SecretVault.setTestKeychain(available: null);
    McpSession.httpClientForTest = null;
    McpSession.processFactoryForTest = null;
  });

  group('F3 纯函数', () {
    test('PKCE S256：RFC 7636 Appendix B 官方向量', () {
      const verifier = 'dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk';
      expect(McpPkce.challenge(verifier),
          'E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM');
      // verifier 长度合法区间（32B → 43 字符）。
      final v = McpPkce.newVerifier();
      expect(v.length, 43);
      expect(McpPkce.newState().length, greaterThanOrEqualTo(20));
      expect(McpPkce.newState(), isNot(McpPkce.newState()));
    });

    test('WWW-Authenticate 解析：scope/resource_metadata 提示提取', () {
      final parsed = McpOAuthDiscovery.parseWwwAuthenticate(
          'Bearer realm="mcp", scope="mcp:read mcp:write", '
          'resource_metadata="http://x/.well-known/oauth-protected-resource"');
      expect(parsed['scope'], 'mcp:read mcp:write');
      expect(parsed['resource_metadata'],
          'http://x/.well-known/oauth-protected-resource');
      expect(parsed['realm'], 'mcp');
      expect(McpOAuthDiscovery.parseWwwAuthenticate('Basic realm="x"'), isEmpty);
      expect(McpOAuthDiscovery.parseWwwAuthenticate(''), isEmpty);
    });

    test('well-known 候选：path 插入式优先', () {
      final cands = McpOAuthDiscovery.wellKnownCandidates(
          Uri.parse('https://mcp.example.com/mcp'));
      expect(cands.first.toString(),
          'https://mcp.example.com/.well-known/oauth-authorization-server/mcp');
      expect(cands[1].toString(),
          'https://mcp.example.com/.well-known/oauth-authorization-server');
      expect(cands[2].toString(),
          'https://mcp.example.com/.well-known/openid-configuration');
    });

    test('手动端点优先于发现', () async {
      final endpoints = await McpOAuthDiscovery.discover(
        serverUrl: Uri.parse('https://mcp.example.com/mcp'),
        manualAuthorization: Uri.parse('https://auth.example.com/a'),
        manualToken: Uri.parse('https://auth.example.com/t'),
        client: MockClient((_) async => http.Response('no', 404)),
      );
      expect(endpoints!.authorizationEndpoint.toString(),
          'https://auth.example.com/a');
      expect(endpoints.tokenEndpoint.toString(), 'https://auth.example.com/t');
    });

    test('发现超时后排干迟到响应，迟到错误不变成未处理异常', () async {
      var lateHandlerCompleted = false;
      final client = MockClient((request) async {
        await Future<void>.delayed(const Duration(milliseconds: 80));
        lateHandlerCompleted = true;
        throw StateError('late socket failure');
      });

      final endpoints = await McpOAuthDiscovery.discover(
        serverUrl: Uri.parse('http://127.0.0.1:1/mcp'),
        client: client,
        timeout: const Duration(milliseconds: 20),
      );

      expect(endpoints, isNull);
      await Future<void>.delayed(const Duration(milliseconds: 180));
      expect(lateHandlerCompleted, isTrue);
    });
  });

  group('F3 全流程（假授权服务器）', () {
    test('发现→授权→PKCE 校验→token 加密存储', () async {
      final auth = _FakeAuthServer();
      await auth.start();
      addTearDown(auth.close);
      final backend = <String, String>{};
      final client = await _authorizedClient(auth, backend);
      // 授权请求形态：S256、redirect_uri 指向本地 loopback、state/challenge 带上。
      expect(auth.capturedChallengeMethod, 'S256');
      expect(auth.capturedChallenge, hasLength(43));
      expect(auth.capturedClientId, 'test-client');
      expect(auth.capturedScope, 'mcp:read');
      expect(auth.capturedRedirectUri, startsWith('http://127.0.0.1:'));
      expect(auth.capturedRedirectUri, contains('/callback'));
      // token 存储：SecretVault 密文（enc: 前缀），明文 token 不落盘。
      final raw = backend['mcpOAuthTokens:f3-srv'];
      expect(raw, isNotNull);
      expect(raw, startsWith('enc:'));
      expect(raw, isNot(contains('at-1')));
      expect(raw, isNot(contains('rt-1')));
      final loaded = await McpOAuthTokenStore(backendForTest: backend)
          .load('f3-srv');
      expect(loaded!.accessToken, 'at-1');
      expect(loaded.refreshToken, 'rt-1');
      expect(client.currentAccessToken, 'at-1');
      expect(client.hasTokens, isTrue);
    });

    test('错误 code_verifier：授权服务器 400 invalid_grant，客户端抛错', () async {
      final auth = _FakeAuthServer();
      await auth.start();
      addTearDown(auth.close);
      // 直接构造换 token 请求：verifier 与 challenge 不匹配。
      final resp = await http.post(
        Uri.parse('http://127.0.0.1:${auth.port}/token'),
        headers: {'Content-Type': 'application/x-www-form-urlencoded'},
        body: {
          'grant_type': 'authorization_code',
          'code': 'auth-code-xyz',
          'code_verifier': 'wrong-verifier-wrong-verifier-wrong-verifier-wrong',
          'redirect_uri': 'http://127.0.0.1:9/callback',
          'client_id': 'test-client',
        },
      );
      expect(resp.statusCode, 400);
      expect(jsonDecode(resp.body)['error'], 'invalid_grant');
      // 客户端侧：授权端点记录被篡改的 challenge（坏 server/中间人），
      // token 端点 PKCE 校验拒绝 → 非 200 → McpOAuthException（不打响应体）。
      auth.corruptChallenge = true;
      final client = McpOAuthClient(
        serverId: 'f3-pkce',
        serverUrl: Uri.parse('http://127.0.0.1:${auth.port}/mcp'),
        clientId: 'test-client',
        manualAuthorizationEndpoint:
            Uri.parse('http://127.0.0.1:${auth.port}/authorize'),
        manualTokenEndpoint: Uri.parse('http://127.0.0.1:${auth.port}/token'),
        launcher: (uri) => http.get(uri),
        store: McpOAuthTokenStore(backendForTest: {}),
        callbackTimeout: const Duration(seconds: 10),
      );
      await expectLater(
        client.authorize(),
        throwsA(isA<McpOAuthException>()),
      );
      // 失败后不落任何 token。
      expect(client.hasTokens, isFalse);
    });

    test('调用带 Bearer→401→单飞刷新→重试成功；token 不进日志/导出', () async {
      final auth = _FakeAuthServer();
      await auth.start();
      addTearDown(auth.close);
      final backend = <String, String>{};
      final client = await _authorizedClient(auth, backend);

      // MCP 协议层：MockClient 按授权头分流——at-1 一律 401（模拟 token
      // 服务端失效），at-2 放行。
      final authHeaderSeq = <String?>[];
      McpSession.httpClientForTest = MockClient((req) async {
        authHeaderSeq.add(req.headers['authorization']);
        if (req.method == 'GET') {
          // SSE 常驻通道：不支持 → 405 停开。
          return http.Response('', 405);
        }
        final body = jsonDecode(req.body) as Map;
        final method = '${body['method']}';
        if (req.headers['authorization'] == 'Bearer at-2') {
          final result = method == 'initialize'
              ? {
                  'protocolVersion': '2026-07-28',
                  'capabilities': <String, dynamic>{},
                  'serverInfo': {'name': 'f3', 'version': '0.0.1'},
                }
              : {
                  'tools': [
                    {
                      'name': 't',
                      'description': 'd',
                      'inputSchema': {'type': 'object', 'properties': {}},
                    },
                  ],
                };
          return http.Response(
            jsonEncode({'jsonrpc': '2.0', 'id': body['id'], 'result': result}),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response(
          'token expired',
          401,
          headers: {'www-authenticate': 'Bearer scope="mcp:read"'},
        );
      });

      final session = McpSession(McpServerConfig(
        id: 'f3-srv',
        name: 'f3-srv',
        transport: McpTransportType.http,
        url: 'http://mcp.invalid/mcp',
        oauthEnabled: true,
        oauthClientId: 'test-client',
        oauthScopes: ['mcp:read'],
      ));
      session.oauthClient = client;
      await session.connect().timeout(const Duration(seconds: 15));
      expect(session.connected, isTrue);
      addTearDown(session.disconnect);
      // 授权头序列：首次 initialize 用 at-1 被 401；刷新后全部走 at-2。
      expect(authHeaderSeq.first, 'Bearer at-1');
      expect(authHeaderSeq.where((h) => h == 'Bearer at-1'), hasLength(1),
          reason: '旧 token 只用一次，401 后不再复用');
      expect(authHeaderSeq.where((h) => h == 'Bearer at-2').length,
          greaterThanOrEqualTo(2),
          reason: '刷新后重试与后续请求都带新 token');
      // 401 触发记录 WWW-Authenticate 提示。
      expect(client.wwwAuthHintForTest, contains('scope="mcp:read"'));
      // 刷新恰一次（grant_type=refresh_token），轮换到 at-2/rt-2。
      expect(auth.refreshGrantCount, 1);
      expect(client.currentAccessToken, 'at-2');
      // 导出（脱敏导出通道）与日志：token 绝不出现。
      final exportJson = McpConfigImporter.exportRedactedJson([
        McpServerConfig(
          id: 'f3-srv',
          name: 'f3-srv',
          transport: McpTransportType.http,
          url: 'http://mcp.invalid/mcp',
          oauthEnabled: true,
          oauthClientId: 'test-client',
        ),
      ]);
      expect(exportJson, isNot(contains('at-1')));
      expect(exportJson, isNot(contains('at-2')));
      expect(exportJson, isNot(contains('rt-1')));
      expect(exportJson, isNot(contains('rt-2')));
      expect(exportJson, contains('"oauthEnabled": true'));
      final joinedLogs = session.logs.join('\n');
      expect(joinedLogs, isNot(contains('at-1')));
      expect(joinedLogs, isNot(contains('at-2')));
      expect(joinedLogs, isNot(contains('rt-1')));
      // 存储密文随轮换更新且无明文。
      final raw2 = backend['mcpOAuthTokens:f3-srv']!;
      expect(raw2, startsWith('enc:'));
      expect(raw2, isNot(contains('at-2')));
      final reloaded =
          await McpOAuthTokenStore(backendForTest: backend).load('f3-srv');
      expect(reloaded!.accessToken, 'at-2');
      expect(reloaded.refreshToken, 'rt-2');
    });

    test('并发刷新单飞：共享同一 Future，token 端点只收到一次 refresh', () async {
      final auth = _FakeAuthServer();
      await auth.start();
      addTearDown(auth.close);
      final backend = <String, String>{};
      final client = await _authorizedClient(auth, backend);
      final results = await Future.wait(
          [client.refreshTokens(), client.refreshTokens(), client.refreshTokens()]);
      expect(results, everyElement(isTrue));
      expect(auth.refreshGrantCount, 1, reason: '并发刷新必须单飞');
      expect(client.currentAccessToken, 'at-2');
      expect(client.cachedTokensForTest!.refreshToken, 'rt-2');
    });

    test('SecretVault 加解密回环：token 密文可解密且新后端读不到', () async {
      final backend = <String, String>{};
      final store = McpOAuthTokenStore(backendForTest: backend);
      const tokens = McpOAuthTokens(
        accessToken: 'at-secret-value',
        refreshToken: 'rt-secret-value',
        clientId: 'c1',
      );
      await store.save('s1', tokens);
      expect(backend['mcpOAuthTokens:s1'], startsWith('enc:'));
      final loaded = await store.load('s1');
      expect(loaded!.accessToken, 'at-secret-value');
      // 清除后读不到。
      await store.clear('s1');
      expect(await store.load('s1'), isNull);
    });
  });
}
