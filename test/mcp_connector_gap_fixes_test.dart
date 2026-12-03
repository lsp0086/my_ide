// A4 组（MCP/连接器）10 项修复回归测试。覆盖：
// - A4-1 HTTP 在途取消门（mcp_client_protocol）：cancel 快速结算并释放 _httpInFlight 槽；
// - A4-2 OAuth authorize 单飞（mcp_oauth）：并发/重试共享同一授权 Future；
// - A4-3 cron 收尾回灌判代（agent_runner_cron，源码口径）；
// - A4-4 钉钉部分送达只摘未送达（dingtalk_connector，源码口径）；
// - A4-5 卡片回调失败回滚去重键（钉钉/飞书，源码口径）；
// - A4-6 飞书 WS 看门狗随 PingInterval 重排（feishu_ws_client，源码口径）；
// - A4-7 stopRealtime 代际丢弃（feishu_connector，源码口径）；
// - A4-8 stderr 判定收窄（mcp_client_transport，行为）；
// - A4-9 OAuth launcher 失败上浮（mcp_oauth，行为）；
// - A4-10 skill 显式启用优先于指纹停用（skill_manager，行为）。
//
// harness 参考 mcp_client_regression_test（假 stdio 进程 / HTTP MockClient /
// readLibSource）与 mcp_oauth_flow_test（假授权服务器 / 假 launcher），模式复制
// 到本文件，不改原文件。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_ide/mcp/mcp_client.dart';
import 'package:my_ide/mcp/mcp_config.dart';
import 'package:my_ide/mcp/mcp_oauth.dart';
import 'package:my_ide/settings/secret_vault.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/skills/skill_manager.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// 读取 lib 源码：主文件与同名 `_` 前缀的 part 文件（整库断言口径，
/// 与 mcp_client_regression_test 同名模式一致）。
String readLibSource(String relPath) {
  var out = File('lib/$relPath').readAsStringSync();
  final stem = relPath.split('/').last.replaceAll('.dart', '');
  final parts = File('lib/$relPath')
      .parent
      .listSync()
      .whereType<File>()
      .where((f) {
        final name = f.uri.pathSegments.last;
        return name.startsWith('${stem}_') && name.endsWith('.dart');
      })
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  for (final f in parts) {
    out += f.readAsStringSync();
  }
  return out;
}

/// 轮询等待条件成立（真 socket/异步回调用，避免固定 sleep 的脆断言）。
Future<void> pumpUntil(
  bool Function() cond, {
  Duration timeout = const Duration(seconds: 5),
  Duration step = const Duration(milliseconds: 20),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!cond()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('pumpUntil 条件在 $timeout 内未成立');
    }
    await Future<void>.delayed(step);
  }
}

/// JSON-RPC 成功响应（Streamable HTTP 纯 JSON 形态）。
http.Response _rpcOk(Object? id, Map<String, dynamic> result) => http.Response(
      jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result}),
      200,
      headers: {'content-type': 'application/json'},
    );

/// 协议编排用假 stdin：writeln 捕获请求行回调测试侧「server」。
class _FakeStdin implements IOSink {
  _FakeStdin(this.onLine);

  final void Function(String line) onLine;
  final List<String> lines = [];

  @override
  void writeln([Object? obj = '']) {
    final s = '$obj';
    lines.add(s);
    final line = s.endsWith('\n') ? s.substring(0, s.length - 1) : s;
    if (line.isNotEmpty) onLine(line);
  }

  @override
  Future<void> flush() => Future<void>.value();

  @override
  Encoding get encoding => utf8;
  @override
  set encoding(Encoding value) {}
  @override
  void write(Object? obj) => writeln(obj);
  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      writeln(objects.join(separator));
  @override
  void writeCharCode(int charCode) => writeln(String.fromCharCode(charCode));
  @override
  void add(List<int> data) => writeln(utf8.decode(data, allowMalformed: true));
  @override
  void addError(Object error, [StackTrace? stackTrace]) {}
  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final chunk in stream) {
      add(chunk);
    }
  }

  @override
  Future<void> close() async {}
  @override
  Future<void> get done => Future<void>.value();
}

/// 假 MCP stdio 进程：initialize/tools/list 正常回包，stderr 可注入
/// （A4-8 判定收窄验证用）。
class _StdioFakeProcess implements Process {
  final stdoutCtrl = StreamController<List<int>>();
  final stderrCtrl = StreamController<List<int>>();
  final _exitCode = Completer<int>();

  @override
  late final IOSink stdin = _FakeStdin(_onLine);

  void _onLine(String line) {
    Map<String, dynamic> msg;
    try {
      msg = Map<String, dynamic>.from(jsonDecode(line) as Map);
    } catch (_) {
      return;
    }
    if (!msg.containsKey('id')) return; // notification：不回包
    final method = '${msg['method']}';
    dynamic result;
    if (method == 'initialize') {
      result = {
        'protocolVersion': '2024-11-05',
        'capabilities': <String, dynamic>{},
        'serverInfo': {'name': 'fake', 'version': '0.0.1'},
      };
    } else if (method == 'tools/list') {
      result = {'tools': []};
    } else {
      result = <String, dynamic>{};
    }
    stdoutCtrl.add(utf8.encode(
        '${jsonEncode({'jsonrpc': '2.0', 'id': msg['id'], 'result': result})}\n'));
  }

  @override
  Stream<List<int>> get stdout => stdoutCtrl.stream;
  @override
  Stream<List<int>> get stderr => stderrCtrl.stream;
  @override
  Future<int> get exitCode => _exitCode.future;
  @override
  int get pid => 424242;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    if (!_exitCode.isCompleted) _exitCode.complete(0);
    return true;
  }
}

/// 假授权服务器：well-known 发现 + 授权端点（302 回 loopback）+ token 端点
/// （校验 grant/code 后发 token），模式取自 mcp_oauth_flow_test。
class _FakeAuthServer {
  HttpServer? _server;
  int port = 0;
  final tokenRequests = <Map<String, String>>[];
  String? issuedCode;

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
      issuedCode = 'auth-code-a4';
      final redirect = Uri.parse(q['redirect_uri'] ?? '').replace(
        queryParameters: {'code': issuedCode!, 'state': q['state'] ?? ''},
      );
      req.response.statusCode = 302;
      await req.response.redirect(redirect);
      await req.response.close();
      return;
    }
    if (req.method == 'POST' && path == '/token') {
      final body = await utf8.decoder.bind(req).join();
      final form = Uri.splitQueryString(body);
      tokenRequests.add(Map<String, String>.from(form));
      if (form['grant_type'] == 'authorization_code' &&
          form['code'] == issuedCode) {
        await _json(req, {
          'access_token': 'at-a4',
          'refresh_token': 'rt-a4',
          'expires_in': 3600,
          'token_type': 'Bearer',
        });
        return;
      }
      await _json(req, {'error': 'invalid_grant'}, status: 400);
      return;
    }
    req.response.statusCode = 404;
    await req.response.close();
  }
}

void main() {
  setUp(() async {
    // SecretVault 测试钩子：设备密钥文件走临时目录，绝不触碰真钥匙串。
    final dir = await Directory.systemTemp.createTemp('a4-mcp-conn-');
    SecretVault.setTestSupportDir(dir.path);
    SecretVault.setTestKeychain(available: false);
  });

  tearDown(() async {
    SecretVault.setTestSupportDir(null);
    SecretVault.setTestKeychain(available: null);
    McpSession.httpClientForTest = null;
    McpSession.processFactoryForTest = null;
  });

  // —— A4-1 / A4-8：MCP 客户端行为 ————————————————————————————————————
  group('A4 MCP 客户端行为', () {
    test('A4-1 HTTP 在途取消门：cancel 快速返回且在途槽释放（后续调用不再熔断）',
        () async {
      var slowCalls = 0;
      final slowGate = Completer<http.Response>();
      McpSession.httpClientForTest = MockClient((request) async {
        if (request.method == 'GET') {
          // SSE 常驻通道：405 → 永久停开哨兵，不产生退避重连定时器。
          return http.Response('', 405);
        }
        final body = jsonDecode(request.body) as Map;
        final method = '${body['method']}';
        if (method == 'initialize') {
          return _rpcOk(body['id'], {
            'protocolVersion': '2024-11-05',
            'capabilities': <String, dynamic>{},
            'serverInfo': {'name': 'fake', 'version': '0.0.1'},
          });
        }
        if (method == 'tools/list') {
          return _rpcOk(body['id'], {'tools': []});
        }
        if (method == 'tools/call') {
          slowCalls++;
          if (slowCalls == 1) return slowGate.future; // 慢 server：挂起不回包
          return _rpcOk(body['id'], {
            'content': [
              {'type': 'text', 'text': 'pong'},
            ],
          });
        }
        return http.Response('{}', 200);
      });
      addTearDown(() => McpSession.httpClientForTest = null);
      // 保险：即使断言提前失败也放行挂起的底层请求，不留 300s 超时定时器。
      addTearDown(() {
        if (!slowGate.isCompleted) {
          slowGate.complete(_rpcOk(0, <String, dynamic>{}));
        }
      });
      final session = McpSession(McpServerConfig(
        id: 'a41-srv',
        name: 'a41-srv',
        transport: McpTransportType.http,
        url: 'http://127.0.0.1:9917/mcp',
        // 内层超时调大：修复前取消不生效时慢请求占槽至内层超时（上限 300s）。
        timeoutSeconds: 300,
        // 熔断阈值 1：槽位未释放则第二个请求必被「在途请求过多」拒绝。
        maxConcurrent: 1,
      ));
      addTearDown(session.disconnect);
      await session.connect().timeout(const Duration(seconds: 10));
      expect(session.connected, isTrue);

      // 第一个 tools/call：挂起在慢 POST 上（取消门已挂载）。
      final cancel = McpRpcCancel();
      final slow = session.callTool('echo', {}, cancelToken: cancel);
      await pumpUntil(() => slowCalls >= 1);
      final sw = Stopwatch()..start();
      cancel.cancel();
      final r1 = await slow.timeout(const Duration(seconds: 5));
      sw.stop();
      expect(r1.ok, isFalse);
      expect(r1.output, contains('MCP 请求超时'), reason: r1.output);
      expect(sw.elapsed, lessThan(const Duration(seconds: 4)),
          reason: '取消门必须快速结算（内层超时 300s，等其触发远超 4s）');

      // 放行底层挂起请求：Future.any 输家的迟来完成被吸收，无未处理错误。
      slowGate.complete(_rpcOk(0, <String, dynamic>{}));

      // 关键回归点：在途槽已释放——第二个调用不再触发「在途请求过多，已熔断」。
      final r2 = await session
          .callTool('echo', {})
          .timeout(const Duration(seconds: 5));
      expect(r2.ok, isTrue, reason: r2.output);
      expect(r2.output, contains('pong'));
    });

    test('A4-8 stderr 判定收窄：中文裸词 info 行不覆盖 _lastError，结构性错误行仍覆盖',
        () async {
      final fake = _StdioFakeProcess();
      McpSession.processFactoryForTest = (command, args) async => fake;
      addTearDown(() => McpSession.processFactoryForTest = null);
      final session = McpSession(
        McpServerConfig(id: 'a48-srv', name: 'a48-srv', command: 'fake-mcp'),
      );
      addTearDown(session.disconnect);
      await session.connect().timeout(const Duration(seconds: 10));
      expect(session.lastError, isNull);

      // 先建立真实错误摘要（英文级标记，含密钥串一并验证脱敏）。
      fake.stderrCtrl.add(utf8.encode('fatal: boom token=sk-live-abcdefghi\n'));
      await pumpUntil(() => (session.lastError ?? '').contains('fatal'));
      expect(session.lastError, isNot(contains('sk-live')));
      final errorSummary = session.lastError;

      // 普通中文 info 行：含裸词「错误」但非「错误：」结构性形态，不得覆盖。
      fake.stderrCtrl.add(utf8.encode('操作完成，无错误提示\n'));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(session.lastError, errorSummary,
          reason: 'A4-8：中文裸词 info 行不得冲掉真实错误摘要');

      // 结构性错误行（英文级标记）仍覆盖。
      fake.stderrCtrl.add(utf8.encode('ERROR: boom\n'));
      await pumpUntil(() => (session.lastError ?? '').contains('ERROR: boom'));
    });
  });

  // —— A4-2 / A4-9：OAuth 行为 ———————————————————————————————————————
  group('A4 OAuth 行为', () {
    test('A4-2 authorize 单飞：并发两次调用浏览器 launcher 只拉起一次', () async {
      final auth = _FakeAuthServer();
      await auth.start();
      addTearDown(auth.close);
      var launcherCalls = 0;
      final client = McpOAuthClient(
        serverId: 'a42-srv',
        serverUrl: Uri.parse('http://127.0.0.1:${auth.port}/mcp'),
        clientId: 'test-client',
        scopes: ['mcp:read'],
        // 假「浏览器」：GET 授权 URL 并跟随 302 回 loopback（模拟用户批准）。
        launcher: (uri) async {
          launcherCalls++;
          await http.get(uri);
        },
        store: McpOAuthTokenStore(backendForTest: {}),
        callbackTimeout: const Duration(seconds: 10),
      );
      final f1 = client.authorize();
      final f2 = client.authorize();
      final tokens =
          await Future.wait([f1, f2]).timeout(const Duration(seconds: 15));
      expect(launcherCalls, 1,
          reason: 'A4-2：并发 authorize 必须共享同一在途 Future，授权页只拉起一次');
      expect(tokens.map((t) => t.accessToken), everyElement('at-a4'));
      expect(auth.tokenRequests, hasLength(1),
          reason: '单飞贯穿全流程：token 端点只收到一次换 token 请求');
    });

    test('A4-9 launcher 抛错上浮：authorize 抛 McpOAuthException 且错误信息附授权 URL',
        () async {
      const authEndpoint = 'http://auth.invalid/authorize';
      final client = McpOAuthClient(
        serverId: 'a49-srv',
        serverUrl: Uri.parse('http://auth.invalid/mcp'),
        manualAuthorizationEndpoint: Uri.parse(authEndpoint),
        manualTokenEndpoint: Uri.parse('http://auth.invalid/token'),
        clientId: 'test-client',
        // 注入抛错 launcher（模拟生产 openInBrowser 打开失败后 rethrow）。
        launcher: (uri) async => throw StateError('测试注入：浏览器打开失败'),
        store: McpOAuthTokenStore(backendForTest: {}),
        callbackTimeout: const Duration(seconds: 5),
      );
      await expectLater(
        client.authorize(),
        throwsA(isA<McpOAuthException>().having(
          (e) => e.message,
          'message',
          allOf(
            contains('浏览器打开授权页失败'),
            contains(authEndpoint),
            contains('code_challenge'),
          ),
        )),
      );
      expect(client.hasTokens, isFalse, reason: '失败后不得落任何 token');
    });
  });

  // —— A4-3 ~ A4-7：连接器源码口径 ————————————————————————————————————
  group('A4 连接器源码口径', () {
    test('A4-3 cron 收尾回灌判代：identical(_cronScheduler, sched) 先于写盘', () {
      final src = readLibSource('ai/agent_runner_cron.dart');
      const write = 'CronJob.encodeList(sched.jobs)';
      var writes = 0;
      var idx = src.indexOf(write);
      while (idx >= 0) {
        final from = idx - 200 < 0 ? 0 : idx - 200;
        final window = src.substring(from, idx);
        final genAt = window.indexOf('identical(_cronScheduler, sched)');
        expect(genAt, greaterThanOrEqualTo(0),
            reason: 'A4-3：每处 sched.jobs 回灌写盘前必须有 identical 判代'
                '（dispose 后在途轮不得覆写用户已删除/修改的任务）');
        writes++;
        idx = src.indexOf(write, idx + write.length);
      }
      expect(writes, 2, reason: '首轮收尾与排队补跑两处回灌都需判代');
    });

    test('A4-4 钉钉部分送达：send 失败 catch 只摘未送达分片的回显登记', () {
      final src = readLibSource('ai/dingtalk_connector.dart');
      final sendIdx =
          src.indexOf('Future<void> send(RemoteOutbound msg) async {');
      expect(sendIdx, greaterThanOrEqualTo(0));
      final endIdx = src.indexOf('Future<void> _sendViaWebhook', sendIdx);
      expect(endIdx, greaterThan(sendIdx));
      final body = src.substring(sendIdx, endIdx);
      // delivered 计数 + onPartDelivered 送达进度回调（webhook 与 REST 两路）。
      expect(body, contains('var delivered = 0;'));
      expect(RegExp('onPartDelivered: markSent').allMatches(body).length, 2,
          reason: 'webhook 与 REST 两路发送都必须回报送达进度');
      // catch 路径：从 delivered 起只摘未送达分片，不得从 0 全量摘除。
      final catchIdx = body.indexOf('} catch (_) {');
      expect(catchIdx, greaterThan(0));
      final catchBody = body.substring(catchIdx);
      expect(catchBody,
          contains('for (var i = delivered; i < parts.length; i++)'));
      expect(
          catchBody, contains('_unregisterOutboundEcho(threadId, parts[i])'));
      expect(catchBody, isNot(contains('i = 0')),
          reason: '已送达分片的回显登记必须保留（全量摘除会重新打开自激回环窗口）');
    });

    test('A4-5 卡片回调派发失败回滚去重键：钉钉 cardKey 与飞书 dedupKey', () {
      final ding = readLibSource('ai/dingtalk_connector.dart');
      final dCall = ding.indexOf('_onCardAction?.call(cardAction)');
      expect(dCall, greaterThanOrEqualTo(0));
      final dWin = ding.substring(dCall, math.min(ding.length, dCall + 200));
      expect(dWin, contains('_seenCardActions.remove(cardKey)'),
          reason: 'A4-5：钉钉卡片 handler 抛错必须回滚 cardKey 去重键（重投帧不再被挡）');
      expect(dWin, contains('rethrow'));

      final fs = readLibSource('ai/feishu_connector.dart');
      final fCall = fs.indexOf('_onCardAction?.call(action)');
      expect(fCall, greaterThanOrEqualTo(0));
      final fWin = fs.substring(fCall, math.min(fs.length, fCall + 200));
      expect(fWin, contains('_seenCardActions.remove(dedupKey)'),
          reason: 'A4-5：飞书卡片 handler 抛错必须回滚 dedupKey 去重键');
      expect(fWin, contains('rethrow'));
    });

    test('A4-6 飞书 WS 看门狗重排：服务端 PingInterval 更新处调用 _resetWatchdog', () {
      final src = readLibSource('ai/feishu_ws_client.dart');
      final idx = src.indexOf('pi.clamp(10, 600)');
      expect(idx, greaterThanOrEqualTo(0), reason: '服务端下发 PingInterval 的钳制点');
      final win = src.substring(idx, math.min(src.length, idx + 300));
      expect(win, contains('_schedulePing()'));
      final resetAt = win.indexOf('_resetWatchdog()');
      expect(resetAt, greaterThanOrEqualTo(0),
          reason: 'A4-6：PingInterval 更新后必须重排读看门狗（否则按旧间隔误判读超时断连）');
      expect(win.indexOf('_schedulePing()'), lessThan(resetAt));
    });

    test('A4-7 stopRealtime 代际丢弃：gen 捕获/推进与派发前校验（源码口径）', () {
      final src = readLibSource('ai/feishu_connector.dart');
      // startRealtime：代际 ++ 捕获并注入 ws 事件闭包。
      final startIdx = src.indexOf('final gen = ++_realtimeGen;');
      expect(startIdx, greaterThanOrEqualTo(0),
          reason: 'startRealtime 必须 ++ 捕获代际');
      final genUse = src.indexOf('gen: gen', startIdx);
      expect(genUse, greaterThan(startIdx), reason: '代际必须注入 ws onEvent 闭包');
      // stopRealtime 与 close 均推进代际。
      final stopIdx = src.indexOf('Future<void> stopRealtime() async {');
      final closeIdx = src.indexOf('Future<void> close() async {');
      expect(stopIdx, greaterThan(startIdx));
      expect(closeIdx, greaterThan(stopIdx));
      final stopGen = src.indexOf('_realtimeGen++', stopIdx);
      expect(stopGen, greaterThan(stopIdx), reason: 'stopRealtime 必须推进代际');
      expect(stopGen, lessThan(closeIdx), reason: '该 ++ 须位于 stopRealtime 体内');
      final closeGen = src.indexOf('_realtimeGen++', closeIdx);
      expect(closeGen, greaterThan(closeIdx), reason: 'close 必须推进代际');
      // _handleWsEvent：代际不匹配在派发（_handleWsEventInner）前丢弃。
      final handleIdx = src.indexOf('Future<void> _handleWsEvent(');
      expect(handleIdx, greaterThan(startIdx));
      final win = src.substring(handleIdx, math.min(src.length, handleIdx + 480));
      final dropAt = win.indexOf('if (gen != _realtimeGen) return;');
      expect(dropAt, greaterThanOrEqualTo(0),
          reason: 'A4-7：代际不匹配必须丢弃事件（stop 后旧闭包不得再派发/登记 _seen）');
      final dispatchAt = win.indexOf('_handleWsEventInner');
      expect(dispatchAt, greaterThan(dropAt), reason: '丢弃校验必须先于派发');
    });
  });

  // —— A4-10：Skill 显式启用优先（行为） ——————————————————————————————
  test('A4-10 skill 显式启用优先：指纹停用态 skill setEnabled(true) 后 isEnabled 保持',
      () async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    final ws = await Directory.systemTemp.createTemp('a410_ws_');
    final skillRoot = await Directory.systemTemp.createTemp('a410_skills_');
    final dir = Directory(p.join(skillRoot.path, 'fp-skill'));
    await dir.create(recursive: true);
    await File(p.join(dir.path, 'SKILL.md')).writeAsString('''
---
name: fp-skill
description: A4-10 指纹停用态回归
fingerprints: ["marker-a410.lock"]
---

# 正文
''');
    // addTearDown LIFO：先摘扫描源（refresh 时目录仍在），再删目录。
    addTearDown(() async {
      await ws.delete(recursive: true);
      await skillRoot.delete(recursive: true);
    });
    final mgr = SkillManager.instance;
    await mgr.addExtraGlobalDir(skillRoot.path);
    addTearDown(() => mgr.removeExtraGlobalDir(skillRoot.path));
    await mgr.ensureLoaded(workspaceRoot: ws.path, forceRefresh: true);
    final found = mgr.skills.where((s) => s.name == 'fp-skill').toList();
    expect(found, isNotEmpty, reason: '临时 skill 应被扫描加载：${mgr.lastError}');
    final skill = found.first;
    // 基线：工作区无 marker-a410.lock → 指纹停用态。
    expect(mgr.isEnabled(skill), isFalse,
        reason: '指纹未命中时 skill 应为停用态');
    // 显式启用：isEnabled 立即为 true（优先于指纹默认停用）。
    await mgr.setEnabled(skill, true);
    expect(mgr.isEnabled(skill), isTrue,
        reason: 'A4-10：显式启用必须优先于指纹默认停用');
    // 双写落盘：skills.explicitEnabledIds 含该 id。
    final explicit =
        SettingsStore.instance.getString('skills.explicitEnabledIds');
    expect(explicit, isNotNull,
        reason: 'A4-10：显式启用集必须落盘 skills.explicitEnabledIds');
    // 落盘值是 JSON 数组：Windows 路径中的反斜杠会被转义（\\），必须
    // 先解码再断言，直接对原始串 contains 会在 Windows 上误失败。
    final explicitIds = (jsonDecode(explicit!) as List).cast<String>();
    expect(explicitIds, contains(skill.id));
    // 刷新（重扫）后保持。
    await mgr.ensureLoaded(workspaceRoot: ws.path, forceRefresh: true);
    final skill2 = mgr.skills.where((s) => s.name == 'fp-skill').first;
    expect(mgr.isEnabled(skill2), isTrue, reason: '刷新后显式启用保持');
  });
}
