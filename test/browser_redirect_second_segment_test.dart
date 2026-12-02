// A3-1 回归：addRoute 拦截激活时 open 30x 页，重定向第二段请求永久挂死。
// _pausedHandledRequestIds 字段注释承诺“redirect 换段（requestWillBeSent 带
// redirectResponse）清除标记”，但该分支此前从未清除（全库仅 reconnect 复位
// 清空）——Chrome 以同一 requestId 对第二段再发 Fetch.requestPaused，被
// “已受理”去重（20l(2)）跳过不回应，加载挂死。修后换段即摘除标记，第二段
// 照常 continueRequest。走本机回环 fake DevTools（假 CDP 流），不启动真实
// Chrome。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/url_fetch_policy.dart';
import 'package:my_ide/browser/browser_service.dart';

/// 门禁恒放行策略（不触真实 DNS）。
class _AllowAllPolicy extends UrlFetchPolicy {
  @override
  Future<String?> rejectResolved(Uri uri) async => null;

  @override
  Future<List<InternetAddress>?> lookupChecked(String host) async => null;
}

/// 本机回环假 DevTools：/json/version + /json/list + ws 信令桩。
/// 带 id 请求按 [onMessage] 回包；[pushEvent] 向活动连接注入 CDP 事件
/// （经真实 client 事件流进 _handleCdpEvent）。
class _FakeDevTools {
  late HttpServer server;
  WebSocket? sock;
  final List<Map<String, dynamic>> sent = [];
  Map<String, dynamic>? Function(Map<String, dynamic> msg) onMessage = (_) =>
      null;

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    final wsBase = 'ws://127.0.0.1:${server.port}';
    server.listen((req) async {
      if (req.uri.path == '/json/version') {
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({'webSocketDebuggerUrl': '$wsBase/devtools/page/t1'}),
        );
        await req.response.close();
        return;
      }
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

  void pushEvent(Map<String, dynamic> event) {
    final s = sock;
    if (s == null) return;
    try {
      s.add(jsonEncode(event));
    } catch (_) {}
  }

  int countOf(String method) =>
      sent.where((m) => m['method'] == method).length;

  Future<void> stop() async {
    try {
      await sock?.close();
    } catch (_) {}
    await server.close(force: true);
  }
}

/// 外部端点装配：attachExternal 触发 _buildCdpLocked 真实建连+事件订阅。
class _Rig {
  late _FakeDevTools srv;
  late BrowserService svc;

  Future<_Rig> start() async {
    srv = _FakeDevTools();
    srv.onMessage = (msg) => {'id': msg['id'], 'result': const {}};
    await srv.start();
    svc = BrowserService(policy: _AllowAllPolicy());
    await svc.attachExternal(endpoint: srv.httpUri.toString());
    // 预热：触发 _buildCdpLocked 挂事件订阅，pushEvent 才有活连接可达。
    await svc.evaluate('1');
    return this;
  }

  Future<void> stop() async {
    await svc.dispose();
    await srv.stop();
  }
}

Future<void> _waitFor(bool Function() cond, {int timeoutMs = 3000}) async {
  for (var i = 0; i < timeoutMs && !cond(); i += 20) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  test('A3-1：redirect 换段摘除已受理标记，第二段 requestPaused 照常回应', () async {
    final rig = await _Rig().start();
    try {
      // 拦截激活（Fetch.enable patterns 全域 '*'）但规则不命中该 URL——
      // 与生产“addRoute 后全部请求被暂停、未命中规则放行”同口径。
      await rig.svc.addRoute(
        BrowserRouteRule(id: 'r1', pattern: 'https://other.test/*'),
      );
      // 第一段：requestPaused → 受理并 continueRequest（登记已受理标记）。
      rig.srv.pushEvent({
        'method': 'Fetch.requestPaused',
        'params': {
          'requestId': '900.1',
          'request': {'url': 'https://a.test/302'},
        },
      });
      await _waitFor(() => rig.srv.countOf('Fetch.continueRequest') == 1);
      expect(
        rig.svc.pausedHandledRequestIdsForTest,
        contains('900.1'),
        reason: '第一段受理后登记标记（20l(2) 同段去重前提）',
      );
      // 重定向：同 requestId 带 redirectResponse 的 requestWillBeSent——
      // 修复点：换段即摘除标记。
      rig.srv.pushEvent({
        'method': 'Network.requestWillBeSent',
        'params': {
          'requestId': '900.1',
          'request': {'url': 'https://b.test/final'},
          'redirectResponse': {'url': 'https://a.test/302', 'status': 302},
        },
      });
      await _waitFor(
        () => !rig.svc.pausedHandledRequestIdsForTest.contains('900.1'),
      );
      // 第二段：同 requestId 的 requestPaused 必须再次被回应（此前被
      // 残留标记跳过不回应 → 加载永久挂死）。
      rig.srv.pushEvent({
        'method': 'Fetch.requestPaused',
        'params': {
          'requestId': '900.1',
          'request': {'url': 'https://b.test/final'},
        },
      });
      await _waitFor(() => rig.srv.countOf('Fetch.continueRequest') == 2);
      expect(
        rig.svc.pausedHandledRequestIdsForTest,
        contains('900.1'),
        reason: '新段受理后重新登记，同段重复投递去重语义不变',
      );
    } finally {
      await rig.stop();
    }
  });

  test('A3-1 对照：同段重复投递仍去重（不回归 Unknown interceptionId 风暴）', () async {
    final rig = await _Rig().start();
    try {
      await rig.svc.addRoute(
        BrowserRouteRule(id: 'r1', pattern: 'https://other.test/*'),
      );
      rig.srv.pushEvent({
        'method': 'Fetch.requestPaused',
        'params': {
          'requestId': '901.1',
          'request': {'url': 'https://a.test/x'},
        },
      });
      await _waitFor(() => rig.srv.countOf('Fetch.continueRequest') == 1);
      // 同段（无 redirectResponse 介入）重复投递：只回应一次。
      rig.srv.pushEvent({
        'method': 'Fetch.requestPaused',
        'params': {
          'requestId': '901.1',
          'request': {'url': 'https://a.test/x'},
        },
      });
      await _waitFor(() => false, timeoutMs: 200);
      expect(rig.srv.countOf('Fetch.continueRequest'), 1);
    } finally {
      await rig.stop();
    }
  });
}
