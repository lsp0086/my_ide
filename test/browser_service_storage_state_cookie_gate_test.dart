// C4 回归：storageState 导入 cookie 归属校验——修前仅校验 name 非空，
// 无 url 又无 domain 的 cookie 会被照发 Storage.setCookies（Chrome 侧
// 无法定位归属，整批写回失败/静默丢失），导入谎报成功。修后构造期逐条
// 要求 url 或 domain 至少其一，缺失显式拒绝并指明第几条/名字。
// 覆盖：①缺 domain 又缺 url 的 cookie 整批被拒且错误含条目定位；
//      ②仅 domain（无 url）合法 cookie 不受影响（既有导出产物形态）；
//      ③仅 url（无 domain）同样合法；
//      ④合法整批导入仍照常下发 Storage.setCookies。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_browser_tools.dart';
import 'package:my_ide/ai/url_fetch_policy.dart';
import 'package:my_ide/browser/browser_service.dart';
import 'package:my_ide/browser/chrome_cdp.dart';

class _AllowAllPolicy extends UrlFetchPolicy {
  @override
  Future<String?> rejectResolved(Uri uri) async => null;

  @override
  Future<List<InternetAddress>?> lookupChecked(String host) async => null;
}

class _FakeDevTools {
  late HttpServer server;
  WebSocket? sock;
  final List<Map<String, dynamic>> sent = [];
  Map<String, dynamic>? Function(Map<String, dynamic> msg) onMessage = (_) =>
      null;

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((req) async {
      if (req.uri.path == '/json/list') {
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode([
            {
              'id': 't1',
              'type': 'page',
              'url': 'https://a.test/',
              'webSocketDebuggerUrl':
                  'ws://127.0.0.1:${server.port}/devtools/page/t1',
            },
          ]),
        );
        await req.response.close();
        return;
      }
      final ws = await WebSocketTransformer.upgrade(req);
      sock = ws;
      ws.listen(
        (data) {
          final Map<String, dynamic> msg;
          try {
            msg = jsonDecode('$data') as Map<String, dynamic>;
          } catch (_) {
            return;
          }
          sent.add(msg);
          final resp = onMessage(msg);
          if (resp != null) ws.add(jsonEncode(resp));
        },
        onError: (_) {},
        onDone: () {},
      );
    });
  }

  Uri get httpUri => Uri.parse('http://127.0.0.1:${server.port}');

  List<Map<String, dynamic>> allOf(String method) =>
      sent.where((m) => m['method'] == method).toList();

  Future<void> stop() async {
    try {
      await sock?.close();
    } catch (_) {}
    await server.close(force: true);
  }
}

class _Rig {
  late _FakeDevTools srv;
  late BrowserService svc;
  late AgentBrowserTools tools;

  Future<_Rig> start(
    Map<String, dynamic>? Function(Map<String, dynamic> msg) onMessage,
  ) async {
    srv = _FakeDevTools();
    srv.onMessage = onMessage;
    await srv.start();
    final c = await CdpClient.connect(srv.httpUri);
    svc = BrowserService(policy: _AllowAllPolicy());
    svc.attachCdpForTest(c);
    svc.handleMainNavEventForTest('Page.frameNavigated', {
      'frame': {'id': 'main', 'url': 'https://a.test/'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));
    tools = AgentBrowserTools(service: svc);
    return this;
  }

  Future<void> stop() async {
    await tools.dispose();
    await svc.dispose();
    await srv.stop();
  }
}

/// location.origin 探针 + setCookies 记录桩。
Map<String, dynamic>? _originAndSetCookies(
  Map<String, dynamic> msg,
  List<List<Map<String, dynamic>>> setCookiesCalls,
) {
  final method = '${msg['method'] ?? ''}';
  if (method == 'Storage.setCookies') {
    setCookiesCalls.add(
      ((msg['params'] as Map)['cookies'] as List)
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList(),
    );
    return {'id': msg['id'], 'result': const {}};
  }
  if (method == 'Runtime.evaluate') {
    final expr = '${(msg['params'] as Map)['expression'] ?? ''}';
    if (expr.contains('location.origin')) {
      return {
        'id': msg['id'],
        'result': {
          'result': {'type': 'string', 'value': 'https://a.test'},
        },
      };
    }
  }
  return {'id': msg['id'], 'result': const {}};
}

/// 写一份导入用 JSON（cookie 形状按入参给定）。
Future<String> _writeImportJson(List<Map<String, dynamic>> cookies) async {
  final dir = await Directory.systemTemp.createTemp('storage-cookie-gate');
  addTearDown(() => dir.delete(recursive: true));
  final f = File('${dir.path}/state.json');
  await f.writeAsString(
    jsonEncode({
      'cookies': cookies,
      'origins': [
        {
          'origin': 'https://a.test',
          'localStorage': const <List<dynamic>>[],
          'sessionStorage': const <List<dynamic>>[],
        },
      ],
    }),
  );
  return f.path;
}

void main() {
  group('C4 storageState 导入 cookie 归属校验', () {
    test('缺 domain 又缺 url 的 cookie 整批被拒，错误指明第几条/名字', () async {
      final setCookies = <List<Map<String, dynamic>>>[];
      final rig = await _Rig().start((m) => _originAndSetCookies(m, setCookies));
      final path = await _writeImportJson([
        {
          'name': 'good',
          'value': 'v1',
          'domain': '.a.test',
          'path': '/',
        },
        // 第二条：有名字但既无 url 也无 domain——Chrome 无法定位归属。
        {
          'name': 'orphan',
          'value': 'v2',
          'path': '/',
        },
      ]);
      try {
        final r = await rig.tools.execute('browser_storage_import', {
          'path': path,
        });
        expect(r.ok, isFalse);
        expect(r.output, contains('第 2 条'));
        expect(r.output, contains('orphan'));
        expect(r.output, contains('url 或 domain'));
        // 整批拒绝：不得有半批 cookie 写入 Chrome。
        expect(setCookies, isEmpty);
        expect(rig.srv.allOf('Storage.setCookies'), isEmpty);
      } finally {
        await rig.stop();
      }
    });

    test('仅 domain（既有导出形态）合法：整批照常写回', () async {
      final setCookies = <List<Map<String, dynamic>>>[];
      final rig = await _Rig().start((m) => _originAndSetCookies(m, setCookies));
      // 导出产物 Cookie 无 url 字段、靠 domain（.a.test）定位——不得误杀。
      final path = await _writeImportJson([
        {
          'name': 'sessionid',
          'value': 'sk-cookie',
          'domain': '.a.test',
          'path': '/',
          'secure': true,
          'httpOnly': true,
        },
      ]);
      try {
        final r = await rig.tools.execute('browser_storage_import', {
          'path': path,
        });
        expect(r.ok, isTrue, reason: r.output);
        expect(r.output, contains('cookies 1 条'));
        expect(setCookies, hasLength(1));
        expect(setCookies.single.single['name'], 'sessionid');
        expect(setCookies.single.single['domain'], '.a.test');
        // url 缺失不得被伪造（只透传真实字段）。
        expect(setCookies.single.single.containsKey('url'), isFalse);
      } finally {
        await rig.stop();
      }
    });

    test('仅 url（无 domain）合法：归属由 url 推导', () async {
      final setCookies = <List<Map<String, dynamic>>>[];
      final rig = await _Rig().start((m) => _originAndSetCookies(m, setCookies));
      final path = await _writeImportJson([
        {
          'name': 'urlish',
          'value': 'v3',
          'url': 'https://a.test/',
          'path': '/',
        },
      ]);
      try {
        final r = await rig.tools.execute('browser_storage_import', {
          'path': path,
        });
        expect(r.ok, isTrue, reason: r.output);
        expect(r.output, contains('cookies 1 条'));
        expect(setCookies, hasLength(1));
        expect(setCookies.single.single['url'], 'https://a.test/');
      } finally {
        await rig.stop();
      }
    });

    test('合法整批导入：多条 cookie 一次 setCookies 下发（字段白名单不变）', () async {
      final setCookies = <List<Map<String, dynamic>>>[];
      final rig = await _Rig().start((m) => _originAndSetCookies(m, setCookies));
      final path = await _writeImportJson([
        {'name': 'a', 'value': '1', 'domain': '.a.test', 'path': '/'},
        {'name': 'b', 'value': '2', 'domain': '.b.test', 'path': '/'},
        {'name': 'c', 'value': '3', 'url': 'https://c.test/'},
      ]);
      try {
        final r = await rig.tools.execute('browser_storage_import', {
          'path': path,
        });
        expect(r.ok, isTrue, reason: r.output);
        expect(r.output, contains('cookies 3 条'));
        expect(setCookies, hasLength(1),
            reason: '批量一次下发（未退化成逐条发送）');
        expect(setCookies.single.map((c) => c['name']).toList(), ['a', 'b', 'c']);
      } finally {
        await rig.stop();
      }
    });

    test('源码口径：校验发生在 params.add 之前，覆盖 url/domain 至少其一', () async {
      final src = await File(
        'lib/browser/browser_service_storage_state.dart',
      ).readAsString();
      final gateIdx = src.indexOf("if (url.isEmpty && domain.isEmpty) {");
      expect(gateIdx, greaterThanOrEqualTo(0),
          reason: 'C4：url/domain 至少其一的校验必须存在');
      final addIdx = src.indexOf('params.add({');
      expect(addIdx, greaterThan(gateIdx),
          reason: 'C4：校验必须早于 params.add（构造期拦截）');
      // 错误信息含条目定位（第几条 + 名字）。
      expect(
        src.contains(
          "第 \${cookieCount + 1} 条 cookie「\$name」缺少 url 或 domain",
        ),
        isTrue,
        reason: 'C4：拒绝信息须指明第几条/名字',
      );
    });
  });
}