// C1 browser_open html= 本地渲染回归：导航 about:blank（不触 URL 门禁）
// → Page.setDocumentContent 挂内容 → 现有 read 通道照常可见挂载正文；
// 含外链脚本的 html 挂载后外链请求不被本工具导航、请求表无登记。
// 走本机回环 fake DevTools（与 browser_storage_state_test 同机制独立副本），
// 不启动真实 Chrome。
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

/// 本机回环 fake DevTools：/json/list + ws 信令桩。带 id 请求记录到 [sent]
/// 并按 [onMessage] 回包；[pushEvent] 可向活动连接注入 CDP 事件（供
/// Page.navigate 触发主帧 frameNavigated 收敛 load 等待器）。
class _FakeDevTools {
  late HttpServer server;
  final List<WebSocket> _socks = [];
  final List<Map<String, dynamic>> sent = [];
  Map<String, dynamic>? Function(Map<String, dynamic> msg) onMessage = (_) =>
      null;

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    final wsBase = 'ws://127.0.0.1:${server.port}';
    server.listen((req) async {
      if (req.uri.path == '/json/list') {
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode([
            {
              'id': 't1',
              'type': 'page',
              'url': 'https://a.test/',
              'webSocketDebuggerUrl': '$wsBase/devtools/page/t1',
            },
          ]),
        );
        await req.response.close();
        return;
      }
      final ws = await WebSocketTransformer.upgrade(req);
      _socks.add(ws);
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
        onDone: () => _socks.remove(ws),
      );
    });
  }

  Uri get httpUri => Uri.parse('http://127.0.0.1:${server.port}');

  void pushEvent(String method, Map<String, dynamic> params) {
    for (final s in List.of(_socks)) {
      try {
        s.add(jsonEncode({'method': method, 'params': params}));
      } catch (_) {}
    }
  }

  List<Map<String, dynamic>> allOf(String method) =>
      sent.where((m) => m['method'] == method).toList();

  Future<void> stop() async {
    for (final s in List.of(_socks)) {
      try {
        await s.close();
      } catch (_) {}
    }
    await server.close(force: true);
  }
}

/// DOMSnapshot fixture：html>body>h1（文本"你好"），browser_read 快照通道
/// 直出（免走 outerHtml 降级轮询）。
Map<String, dynamic> _localHtmlSnapshot() => {
      'domNodes': [
        {'nodeType': 9, 'nodeName': '#document', 'childNodeIndexes': [1]},
        {'nodeType': 1, 'nodeName': 'HTML', 'childNodeIndexes': [2]},
        {'nodeType': 1, 'nodeName': 'BODY', 'childNodeIndexes': [3]},
        {'nodeType': 1, 'nodeName': 'H1', 'childNodeIndexes': [4]},
        {'nodeType': 3, 'nodeName': '#text', 'nodeValue': '你好'},
      ],
      'layoutTreeNodes': const [],
    };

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
    tools = AgentBrowserTools(service: svc);
    return this;
  }

  Future<void> stop() async {
    await tools.dispose();
    await svc.dispose();
    await srv.stop();
  }
}

void main() {
  group('C1 browser_open html 本地渲染（Page.setDocumentContent）', () {
    test('open html= 挂载后 read 可见正文，导航走 about:blank 不触 URL 门禁', () async {
      Map<String, dynamic>? setDocParams;
      // 回调内引用 srv：经 holder 中转（Page.navigate 仅在 start 返回后发出，
      // 届时 holder 已填充；connect 期 enable 命令不触 push 分支）。
      final srvs = <_FakeDevTools>[];
      final rig = await _Rig().start((msg) {
        final method = '${msg['method'] ?? ''}';
        final params = (msg['params'] as Map?) ?? const {};
        if (method == 'Page.navigate') {
          // 主帧 frameNavigated 收敛 navigateAndWait 的 load 等待器
          // （无 loaderId/frameId 约束的占位代凭导航事件收敛）。
          if (srvs.isNotEmpty) {
            srvs.first.pushEvent('Page.frameNavigated', {
              'frame': {'id': 'main', 'url': 'about:blank'},
            });
          }
          return {'id': msg['id'], 'result': const {}};
        }
        if (method == 'Page.setDocumentContent') {
          setDocParams = Map<String, dynamic>.from(params);
          return {'id': msg['id'], 'result': const {}};
        }
        if (method == 'DOMSnapshot.captureSnapshot') {
          return {
            'id': msg['id'],
            'result': _localHtmlSnapshot(),
          };
        }
        return {'id': msg['id'], 'result': const {}};
      });
      srvs.add(rig.srv);
      try {
        final r = await rig.tools.execute('browser_open', {
          'html': '<h1>你好</h1>',
        });
        expect(r.ok, isTrue, reason: r.output);
        expect(r.output, contains('本地渲染'));
        expect(r.output, contains('about:blank'));
        // 挂载通道：Page.setDocumentContent（frameId 省略即主帧，html 原样下发）。
        final setDoc = rig.srv.allOf('Page.setDocumentContent');
        expect(setDoc, hasLength(1));
        expect(setDocParams!['html'], '<h1>你好</h1>');
        expect(setDocParams!.containsKey('frameId'), isFalse);
        // 导航目标：about:blank（不触 URL 门禁；不向业务 URL 发导航）。
        final navs = rig.srv.allOf('Page.navigate');
        expect(navs, hasLength(1));
        expect((navs.single['params'] as Map)['url'], 'about:blank');
        expect(rig.svc.currentUrl, 'about:blank');
        expect(rig.svc.urlBlocked, isFalse);
        // 现有 read 通道照常可用：快照读出挂载正文。
        final read = await rig.tools.execute('browser_read', const {});
        expect(read.ok, isTrue, reason: read.output);
        expect(read.output, contains('你好'));
      } finally {
        await rig.stop();
      }
    });

    test('含外链脚本的 html 网络门禁仍拦：外链不进导航、请求表无登记', () async {
      const html =
          '<h1>hook</h1><script src="https://evil.test/track.js"></script>';
      // 回调内引用 srv：经 holder 中转（同上首个用例口径）。
      final srvs = <_FakeDevTools>[];
      final rig = await _Rig().start((msg) {
        final method = '${msg['method'] ?? ''}';
        if (method == 'Page.navigate') {
          if (srvs.isNotEmpty) {
            srvs.first.pushEvent('Page.frameNavigated', {
              'frame': {'id': 'main', 'url': 'about:blank'},
            });
          }
          return {'id': msg['id'], 'result': const {}};
        }
        if (method == 'DOMSnapshot.captureSnapshot') {
          return {'id': msg['id'], 'result': _localHtmlSnapshot()};
        }
        return {'id': msg['id'], 'result': const {}};
      });
      srvs.add(rig.srv);
      try {
        final r = await rig.tools.execute('browser_open', {'html': html});
        expect(r.ok, isTrue, reason: r.output);
        expect(r.output, contains('URL 门禁'));
        // setDocumentContent 原样挂载（含外链 script src）。
        final setDoc = rig.srv.allOf('Page.setDocumentContent').single;
        expect((setDoc['params'] as Map)['html'], contains('evil.test'));
        // 外链子资源不经工具导航（仅 about:blank 一条导航）。
        final navs = rig.srv.allOf('Page.navigate');
        expect(navs, hasLength(1));
        expect((navs.single['params'] as Map)['url'], 'about:blank');
        // fake 端点无真实网络：请求表（Network.requestWillBeSent 事件登记）
        // 不得出现外链——document 停留 about:blank，外链加载由页面环境
        // 决定，本工具链路不产生任何放行请求。
        expect(
          rig.svc.requests.items.any((e) => e.url.contains('evil.test')),
          isFalse,
        );
      } finally {
        await rig.stop();
      }
    });

    test('超限拒绝：html >256KB 拒收且不触达 CDP', () async {
      final rig = await _Rig().start((msg) {
        return {'id': msg['id'], 'result': const {}};
      });
      try {
        final r = await rig.tools.execute('browser_open', {
          'html': 'x' * (256 * 1024 + 1),
        });
        expect(r.ok, isFalse);
        expect(r.output, contains('超限'));
        // 拒收即无 CDP 副作用：无导航、无挂载。
        expect(rig.srv.allOf('Page.navigate'), isEmpty);
        expect(rig.srv.allOf('Page.setDocumentContent'), isEmpty);
      } finally {
        await rig.stop();
      }
    });

    test('url 与 html 二选一：同传拒绝、均缺省维持原报错口径', () async {
      final rig = await _Rig().start((msg) {
        return {'id': msg['id'], 'result': const {}};
      });
      try {
        final both = await rig.tools.execute('browser_open', {
          'url': 'https://a.test/',
          'html': '<h1>x</h1>',
        });
        expect(both.ok, isFalse);
        expect(both.output, contains('二选一'));
        final neither = await rig.tools.execute('browser_open', const {});
        expect(neither.ok, isFalse);
        expect(neither.output, contains('browser_open 缺少 url'));
      } finally {
        await rig.stop();
      }
    });
  });
}
