// G3 登录态整体导出/恢复（browser_storage_export/import，对标 Playwright
// storageState）：导出 cookie+storage 落盘 artifacts（值不进对话），
// 导入按 CDP/evaluate 反向写回。走本机回环 fake DevTools 端点，不起真 Chrome。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_browser_tools.dart';
import 'package:my_ide/ai/agent_tool_schemas.dart';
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

  Map<String, dynamic>? firstOf(String method) {
    for (final m in sent) {
      if (m['method'] == method) return m;
    }
    return null;
  }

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

/// Storage.getCookies fixture：两条 cookie（含会话凭据形态 sessionid）。
Map<String, dynamic> cookiesResponse() => {
      'cookies': [
        {
          'name': 'sessionid',
          'value': 'sk-live-cookie-value',
          'domain': '.a.test',
          'path': '/',
          'secure': true,
          'httpOnly': true,
          'session': true,
        },
        {
          'name': 'theme',
          'value': 'dark',
          'domain': '.a.test',
          'path': '/',
        },
      ],
    };

/// 导出 evaluate（location.origin + Object.entries）回包。
Map<String, dynamic> storageReadResponse(Map<String, dynamic> msg) => {
      'id': msg['id'],
      'result': {
        'result': {
          'type': 'string',
          'value': jsonEncode({
            'origin': 'https://a.test',
            'ls': [
              ['token', 'ls-secret-value'],
              ['lang', 'zh'],
            ],
            'ss': [
              ['tab', 't1'],
            ],
          }),
        },
      },
    };

void main() {
  group('G3 登录态导出/恢复', () {
    test('导出：落盘 artifacts，输出只含名字计数（值不回显）', () async {
      final rig = await _Rig().start((msg) {
        final method = '${msg['method'] ?? ''}';
        if (method == 'Storage.getCookies') {
          return {'id': msg['id'], 'result': cookiesResponse()};
        }
        if (method == 'Runtime.evaluate' &&
            '${(msg['params'] as Map)['expression']}'.contains('Object.entries')) {
          return storageReadResponse(msg);
        }
        return {'id': msg['id'], 'result': const {}};
      });
      try {
        final r = await rig.tools.execute('browser_storage_export', const {});
        expect(r.ok, isTrue);
        expect(r.output, contains('登录态已导出'));
        expect(r.output, contains('cookies 2 条'));
        // 脱敏口径：名字可回显，值（会话凭据形态）不得进对话。
        expect(r.output, contains('sessionid'));
        expect(r.output, isNot(contains('sk-live-cookie-value')));
        expect(r.output, isNot(contains('ls-secret-value')));
        expect(r.output, contains('storage 3 条'));
        expect(r.output, contains('https://a.test'));
        // 导出文件本体含原值（供回写），路径在输出中给出。
        // 路径锚定同时兼容盘符（C:\）与斜杠（/）起点：Windows 下手拼
        // '/xxx/browser-storage-....json' 正则在纯反斜杠路径上永不命中。
        final abs = RegExp(r'(?:[A-Za-z]:[\\/]|/)[^\s（]*browser-storage-[^\s（]*\.json')
            .firstMatch(r.output)
            ?.group(0);
        expect(abs, isNotNull);
        final f = File(abs!);
        expect(f.existsSync(), isTrue);
        final exported = jsonDecode(f.readAsStringSync()) as Map;
        final cookies = exported['cookies'] as List;
        expect((cookies[0] as Map)['name'], 'sessionid');
        expect((cookies[0] as Map)['value'], 'sk-live-cookie-value');
        final originEntry = (exported['origins'] as List).single as Map;
        expect(originEntry['origin'], 'https://a.test');
        expect((originEntry['localStorage'] as List).length, 2);
        expect((originEntry['sessionStorage'] as List).length, 1);
        // 任务书口径：打包元信息 capturedAt/url（采集时间与采集时页面）。
        expect(exported['capturedAt'], isA<String>());
        expect(exported['capturedAt'] as String, isNotEmpty);
        expect(exported['url'], 'https://a.test/');
        // 只读标记口径（任务书：export 只读、import 写档）。
        expect(AgentToolSchemas.isReadOnly('browser_storage_export'), isTrue);
        expect(AgentToolSchemas.isReadOnly('browser_storage_import'), isFalse);
      } finally {
        await rig.stop();
      }
    });

    test('导入回环：导出产物恢复 cookie（Storage.setCookies）与 storage（evaluate）', () async {
      final setCookiesCalls = <List<Map<String, dynamic>>>[];
      final storageJs = <String>[];
      // 先导出落盘，再以同 fake 端点导入（回环）。
      final rig = await _Rig().start((msg) {
        final method = '${msg['method'] ?? ''}';
        final expr =
            method == 'Runtime.evaluate'
                ? '${(msg['params'] as Map)['expression']}'
                : '';
        if (method == 'Storage.getCookies') {
          return {'id': msg['id'], 'result': cookiesResponse()};
        }
        if (method == 'Runtime.evaluate' && expr.contains('Object.entries')) {
          return storageReadResponse(msg);
        }
        if (method == 'Storage.setCookies') {
          setCookiesCalls.add(
            ((msg['params'] as Map)['cookies'] as List)
                .whereType<Map>()
                .map((e) => Map<String, dynamic>.from(e))
                .toList(),
          );
          return {'id': msg['id'], 'result': const {}};
        }
        if (method == 'Runtime.evaluate' && expr.contains('location.origin')) {
          return {
            'id': msg['id'],
            'result': {
              'result': {'type': 'string', 'value': 'https://a.test'},
            },
          };
        }
        if (method == 'Runtime.evaluate' && expr.contains('setItem')) {
          storageJs.add(expr);
          // 假端点不执行 JS：按 payload 条目数回报（真 Chrome 返回 n）。
          final payload = expr.substring(
            expr.indexOf('var d=') + 6,
            expr.indexOf(';var n'),
          );
          final decoded = jsonDecode(payload) as Map;
          return {
            'id': msg['id'],
            'result': {
              'result': {
                'value':
                    (decoded['ls'] as List).length +
                    (decoded['ss'] as List).length,
              },
            },
          };
        }
        return {'id': msg['id'], 'result': const {}};
      });
      try {
        final exportR = await rig.tools.execute('browser_storage_export', const {});
        final abs = RegExp(r'(?:[A-Za-z]:[\\/]|/)[^\s（]*browser-storage-[^\s（]*\.json')
            .firstMatch(exportR.output)
            ?.group(0)!;
        final importR = await rig.tools.execute('browser_storage_import', {
          'path': abs,
        });
        expect(importR.ok, isTrue, reason: importR.output);
        expect(importR.output, contains('cookies 2 条'));
        expect(importR.output, contains('storage 3 条'));
        // cookie 按 CDP 批量写回：名字/值/属性对齐导出内容。
        expect(setCookiesCalls, hasLength(1));
        final cookieParams = setCookiesCalls.single;
        expect(cookieParams, hasLength(2));
        final session = cookieParams.firstWhere((c) => c['name'] == 'sessionid');
        expect(session['value'], 'sk-live-cookie-value');
        expect(session['secure'], isTrue);
        expect(session['httpOnly'], isTrue);
        // session 标志位非 CookieParam 字段，不得透传。
        expect(session.containsKey('session'), isFalse);
        // storage 按 evaluate 写回：payload 含条目与 setItem 调用。
        expect(storageJs, hasLength(1));
        expect(storageJs.single, contains('localStorage.setItem'));
        expect(storageJs.single, contains('sessionStorage.setItem'));
        expect(storageJs.single, contains('ls-secret-value'));
      } finally {
        await rig.stop();
      }
    });

    test('导入越预算文件拒绝（大小上限防失控）', () async {
      final rig = await _Rig().start((msg) {
        return {'id': msg['id'], 'result': const {}};
      });
      final tmp = await Directory.systemTemp.createTemp('storage-import-test');
      try {
        // 服务侧预算注入缩小值（默认 2MB 不便造大文件），工具层同源读取。
        rig.svc.storageStateMaxBytes = 1024;
        final big = File('${tmp.path}/big.json');
        await big.writeAsString(jsonEncode({'pad': 'x' * 9000}));
        final r = await rig.tools.execute('browser_storage_import', {
          'path': big.path,
        });
        expect(r.ok, isFalse);
        expect(r.output, contains('超出预算'));
        // 文件不存在显式报错。
        final missing = await rig.tools.execute('browser_storage_import', {
          'path': '${tmp.path}/nope.json',
        });
        expect(missing.ok, isFalse);
        expect(missing.output, contains('不存在'));
        // 非法 JSON 报解析失败。
        final bad = File('${tmp.path}/bad.json');
        await bad.writeAsString('{not-json');
        final badR = await rig.tools.execute('browser_storage_import', {
          'path': bad.path,
        });
        expect(badR.ok, isFalse);
        expect(badR.output, contains('解析失败'));
      } finally {
        await tmp.delete(recursive: true);
        await rig.stop();
      }
    });

    test('导出超预算：storage 条目截断并标注，cookie 优先保留', () async {
      final rig = await _Rig().start((msg) {
        final method = '${msg['method'] ?? ''}';
        if (method == 'Storage.getCookies') {
          return {'id': msg['id'], 'result': cookiesResponse()};
        }
        if (method == 'Runtime.evaluate' &&
            '${(msg['params'] as Map)['expression']}'.contains('Object.entries')) {
          // 50 条大 storage，预算缩到 1KB 必然截断。
          return {
            'id': msg['id'],
            'result': {
              'result': {
                'type': 'string',
                'value': jsonEncode({
                  'origin': 'https://a.test',
                  'ls': [
                    for (var i = 0; i < 50; i++) ['k$i', 'v' * 100],
                  ],
                  'ss': const [],
                }),
              },
            },
          };
        }
        return {'id': msg['id'], 'result': const {}};
      });
      rig.svc.storageStateMaxBytes = 1024;
      try {
        final r = await rig.tools.execute('browser_storage_export', const {});
        expect(r.ok, isTrue);
        expect(r.output, contains('已截断'));
        // 截断标记进导出文件。
        // 路径锚定同时兼容盘符（C:\）与斜杠（/）起点：Windows 下手拼
        // '/xxx/browser-storage-....json' 正则在纯反斜杠路径上永不命中。
        final abs = RegExp(r'(?:[A-Za-z]:[\\/]|/)[^\s（]*browser-storage-[^\s（]*\.json')
            .firstMatch(r.output)
            ?.group(0);
        expect(abs, isNotNull);
        final exported = jsonDecode(File(abs!).readAsStringSync()) as Map;
        expect(exported['truncated'], isTrue);
        // cookie 优先保留。
        expect((exported['cookies'] as List).length, 2);
      } finally {
        await rig.stop();
      }
    });
  });
}
