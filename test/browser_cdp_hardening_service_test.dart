// 浏览器 CDP 加固回归（service 层：登录态导入与外部端点重连）：
// - storageStateImport 单 origin 兜底收紧（origin 不一致显式报错不谎报成功）；
// - 外部端点重连以 _currentUrl 为 targetUrl 提示，未命中显式报错不静默回退
//   pages.first。
// 行为测试走本机回环 fake DevTools，不启动真实 Chrome。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_browser_tools.dart';
import 'package:my_ide/ai/url_fetch_policy.dart';
import 'package:my_ide/browser/browser_service.dart';
import 'package:my_ide/browser/chrome_cdp.dart';

/// 门禁恒放行策略（不触真实 DNS）。
class _AllowAllPolicy extends UrlFetchPolicy {
  @override
  Future<String?> rejectResolved(Uri uri) async => null;

  @override
  Future<List<InternetAddress>?> lookupChecked(String host) async => null;
}

/// 本机回环假 DevTools：/json/version + /json/list 返回 [targets]，ws 信令桩，
/// 记录 ws 升级路径（重连选中哪个标签可断言）。
class _FakeDevTools {
  late HttpServer server;
  WebSocket? sock;
  final List<Map<String, dynamic>> sent = [];
  final List<String> upgradePaths = [];
  List<Map<String, dynamic>> targets = [
    {
      'id': 't1',
      'type': 'page',
      'url': 'https://a.test/',
      'webSocketDebuggerUrl': 'ws://127.0.0.1:0/devtools/page/t1',
    },
  ];
  Map<String, dynamic>? Function(Map<String, dynamic> msg) onMessage = (_) =>
      null;

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((req) async {
      if (req.uri.path == '/json/version') {
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({
            'webSocketDebuggerUrl':
                'ws://127.0.0.1:${server.port}/devtools/page/t1',
          }),
        );
        await req.response.close();
        return;
      }
      if (req.uri.path == '/json/list') {
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode([
            for (final t in targets)
              {
                ...t,
                'webSocketDebuggerUrl': '${t['webSocketDebuggerUrl']}'
                    .replaceFirst('127.0.0.1:0', '127.0.0.1:${server.port}'),
              },
          ]),
        );
        await req.response.close();
        return;
      }
      upgradePaths.add(req.uri.path);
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
          if (msg['id'] != null) sent.add(msg);
          final resp = onMessage(msg);
          if (resp != null) {
            try {
              ws.add(jsonEncode(resp));
            } catch (_) {}
          }
        },
        onError: (_) {},
        onDone: () {},
      );
    });
  }

  Uri get httpUri => Uri.parse('http://127.0.0.1:${server.port}');

  Future<void> stop() async {
    try {
      await sock?.close();
    } catch (_) {}
    await server.close(force: true);
  }
}

Future<void> _pump([int ms = 30]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  group('storageStateImport 单 origin 兜底收紧', () {
    /// 单 origin 导入产物（[origin] 为产物来源）。
    File writeArtifact(Directory dir, String origin) {
      return File('${dir.path}/storage-state-import.json')
        ..writeAsStringSync(jsonEncode({
          'origins': [
            {
              'origin': origin,
              'localStorage': [
                ['token', 'ls-secret-value'],
              ],
              'sessionStorage': const [],
            },
          ],
        }));
    }

    Future<BrowserService> rig(
      _FakeDevTools srv, {
      required String currentUrl,
    }) async {
      final c = await CdpClient.connect(srv.httpUri);
      final svc = BrowserService(policy: _AllowAllPolicy());
      svc.attachCdpForTest(c);
      svc.handleMainNavEventForTest('Page.frameNavigated', {
        'frame': {'id': 'main', 'url': currentUrl},
      });
      await _pump();
      return svc;
    }

    Map<String, dynamic>? Function(Map<String, dynamic> msg) responder(
      String pageOrigin, {
      bool originUnreadable = false,
    }) =>
        (msg) {
          final method = '${msg['method'] ?? ''}';
          if (method == 'Runtime.evaluate') {
            final expr = '${(msg['params'] as Map)['expression']}';
            if (expr.contains('location.origin')) {
              if (originUnreadable) {
                return {
                  'id': msg['id'],
                  'error': {'code': -32000, 'message': 'denied'},
                };
              }
              return {
                'id': msg['id'],
                'result': {
                  'result': {'type': 'string', 'value': pageOrigin},
                },
              };
            }
            if (expr.contains('setItem')) {
              // 假端点不执行 JS：按 payload 条目数回报。
              final payload = expr.substring(
                expr.indexOf('var d=') + 6,
                expr.indexOf(';var n'),
              );
              final decoded = jsonDecode(payload) as Map;
              return {
                'id': msg['id'],
                'result': {
                  'result': {
                    'value': (decoded['ls'] as List).length +
                        (decoded['ss'] as List).length,
                  },
                },
              };
            }
            if (expr.trim() == '1') {
              return {
                'id': msg['id'],
                'result': {
                  'result': {'type': 'number', 'value': 1},
                },
              };
            }
          }
          return {'id': msg['id'], 'result': const {}};
        };

    test('产物 origin 与当前页不一致：显式报错不谎报成功', () async {
      final srv = _FakeDevTools();
      srv.onMessage = responder('https://b.test');
      await srv.start();
      final tmp = await Directory.systemTemp.createTemp('st-import');
      BrowserService? svc;
      try {
        svc = await rig(srv, currentUrl: 'https://b.test/');
        final tools = AgentBrowserTools(service: svc);
        final artifact = writeArtifact(tmp, 'https://a.test');
        final r = await tools.execute('browser_storage_import', {
          'path': artifact.path,
        });
        expect(r.ok, isFalse, reason: 'origin 不一致必须报错而非谎报成功');
        expect(r.output, contains('origin 不匹配'));
        expect(r.output, contains('https://a.test'));
        expect(r.output, contains('https://b.test'));
      } finally {
        await svc?.dispose();
        await tmp.delete(recursive: true);
        await srv.stop();
      }
    });

    test('产物 origin 与当前页一致：正常导入（语义不回归）', () async {
      final srv = _FakeDevTools();
      srv.onMessage = responder('https://b.test');
      await srv.start();
      final tmp = await Directory.systemTemp.createTemp('st-import');
      BrowserService? svc;
      try {
        svc = await rig(srv, currentUrl: 'https://b.test/');
        final tools = AgentBrowserTools(service: svc);
        final artifact = writeArtifact(tmp, 'https://b.test');
        final r = await tools.execute('browser_storage_import', {
          'path': artifact.path,
        });
        expect(r.ok, isTrue, reason: r.output);
        expect(r.output, contains('storage 1 条'));
        expect(r.output, contains('https://b.test'));
      } finally {
        await svc?.dispose();
        await tmp.delete(recursive: true);
        await srv.stop();
      }
    });

    test('当前页 origin 不可读（无从比对）：保留原采信口径', () async {
      final srv = _FakeDevTools();
      srv.onMessage = responder('https://b.test', originUnreadable: true);
      await srv.start();
      final tmp = await Directory.systemTemp.createTemp('st-import');
      BrowserService? svc;
      try {
        svc = await rig(srv, currentUrl: 'https://b.test/');
        final tools = AgentBrowserTools(service: svc);
        final artifact = writeArtifact(tmp, 'https://a.test');
        final r = await tools.execute('browser_storage_import', {
          'path': artifact.path,
        });
        expect(
          r.ok,
          isTrue,
          reason: 'curOrigin 取不到时无从判定不一致，保留单 origin 采信兜底',
        );
      } finally {
        await svc?.dispose();
        await tmp.delete(recursive: true);
        await srv.stop();
      }
    });
  });

  group('外部端点重连 URL 提示', () {
    test('重连按 _currentUrl 命中同址标签（不静默回退 pages.first）', () async {
      final srv = _FakeDevTools();
      srv.targets = [
        {
          'id': 't1',
          'type': 'page',
          'url': 'https://a.test/',
          'webSocketDebuggerUrl': 'ws://127.0.0.1:0/devtools/page/t1',
        },
        {
          'id': 't2',
          'type': 'page',
          'url': 'https://b.test/',
          'webSocketDebuggerUrl': 'ws://127.0.0.1:0/devtools/page/t2',
        },
      ];
      srv.onMessage = (msg) {
        if (msg['method'] == 'Runtime.evaluate' &&
            '${(msg['params'] as Map)['expression']}'.trim() == '1') {
          return {
            'id': msg['id'],
            'result': {
              'result': {'type': 'number', 'value': 1},
            },
          };
        }
        return {'id': msg['id'], 'result': const {}};
      };
      await srv.start();
      final svc = BrowserService(policy: _AllowAllPolicy());
      try {
        await svc.attachExternal(endpoint: srv.httpUri.toString());
        // 本地认知当前页为 b.test（对账/导航后漂移到第二标签）。
        svc.handleMainNavEventForTest('Page.frameNavigated', {
          'frame': {'id': 'main', 'url': 'https://b.test/'},
        });
        await _pump();
        // WS 瞬断重连：reset 清空 _cdp（旧 targetId 丢失）→ 重建。
        await svc.resetCdpForTest();
        await svc.evaluate('1');
        expect(
          srv.upgradePaths.where((p) => p.endsWith('/t2')),
          isNotEmpty,
          reason: '重连必须按 _currentUrl 命中 b.test 标签，不得静默连 pages.first',
        );
        expect(svc.status()['targetId'], 't2');
      } finally {
        await svc.dispose();
        await srv.stop();
      }
    });

    test('未命中同址标签：显式报错（不静默连它页）', () async {
      final srv = _FakeDevTools();
      srv.targets = [
        {
          'id': 't1',
          'type': 'page',
          'url': 'https://a.test/',
          'webSocketDebuggerUrl': 'ws://127.0.0.1:0/devtools/page/t1',
        },
      ];
      srv.onMessage = (msg) => {'id': msg['id'], 'result': const {}};
      await srv.start();
      final svc = BrowserService(policy: _AllowAllPolicy());
      try {
        await svc.attachExternal(endpoint: srv.httpUri.toString());
        svc.handleMainNavEventForTest('Page.frameNavigated', {
          'frame': {'id': 'main', 'url': 'https://b.test/'},
        });
        await _pump();
        await svc.resetCdpForTest();
        await expectLater(
          svc.evaluate('1'),
          throwsA(
            isA<StateError>().having(
              (e) => '$e',
              'message',
              contains('未找到目标页面：https://b.test/'),
            ),
          ),
          reason: '未命中须显式报错，不得静默回退唯一标签',
        );
      } finally {
        await svc.dispose();
        await srv.stop();
      }
    });
  });
}
