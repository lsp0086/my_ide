// A3-2 回归：手势滚动方向反向。CDP Input.synthesizeScrollGesture 位移语义
// 为正值=向左/上滚（与 wheel deltaX/deltaY 正值=向右/下相反）——此前按
// “正=向下”直传元素中心偏移，元素在下半屏（dy>0）反而向上滚出视口。修后
// 手势路径取反传 CDP（与 wheel 回退路径同口径）。走本机回环 fake DevTools
// （假 CDP 流），不启动真实 Chrome。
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

/// 本机回环假 DevTools：/json/version + /json/list + ws 信令桩，
/// 按 [respond] 回包并记录全部带 id 请求。
class _FakeDevTools {
  late HttpServer server;
  WebSocket? sock;
  final List<Map<String, dynamic>> sent = [];
  Map<String, dynamic>? Function(Map<String, dynamic> msg) respond = (_) =>
      {'id': 0, 'result': const {}};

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
          final resp = respond(msg);
          // respond 可返回 null（无回包）——null 时不回写，防可空解引用。
          if (resp != null && resp['id'] != 0) {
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

/// 元素桩应答：右下象限元素（中心 600,450）+ 视口 800x600。
/// waitForSelector 命中即返 'yes'（免真实 DOM）。
Map<String, dynamic>? _pageStub(Map<String, dynamic> msg) {
  switch (msg['method']) {
    case 'Runtime.evaluate':
      return {
        'id': msg['id'],
        'result': {'result': {'value': 'yes'}},
      };
    case 'DOM.getDocument':
      return {
        'id': msg['id'],
        'result': {'root': {'nodeId': 1}},
      };
    case 'DOM.querySelector':
      return {
        'id': msg['id'],
        'result': {'nodeId': 7},
      };
    case 'DOM.getContentQuads':
      return {
        'id': msg['id'],
        'result': {'quads': [[500, 400, 700, 400, 700, 500, 500, 500]]},
      };
    case 'Page.getLayoutMetrics':
      return {
        'id': msg['id'],
        'result': {
          'cssVisualViewport': {'clientWidth': 800, 'clientHeight': 600},
        },
      };
    default:
      return {'id': msg['id'], 'result': const {}};
  }
}

void main() {
  test('A3-2：元素在下半屏，手势路径 yDistance 取反（负=向下滚入视口）', () async {
    final srv = _FakeDevTools();
    srv.respond = _pageStub;
    await srv.start();
    final svc = BrowserService(policy: _AllowAllPolicy());
    await svc.attachExternal(endpoint: srv.httpUri.toString());
    try {
      await svc.evaluate('1');
      await svc.scrollGestureTo('div.br');
      final g = srv.sent
          .firstWhere((m) => m['method'] == 'Input.synthesizeScrollGesture');
      final p = g['params'] as Map;
      // 元素中心 (600,450)，视口中心 (400,300) → 逻辑偏移 dx=200, dy=150
      //（元素在右下半屏，需向右/下滚）。CDP 语义正值=向左/上滚 → 传负值。
      expect(p['xDistance'], -200.0, reason: 'dx 取反（此前直传 +200 向左滚）');
      expect(p['yDistance'], -150.0, reason: 'dy 取反（此前直传 +150 向上滚出视口）');
      // 不走 wheel 回退（synthesizeScrollGesture 未报 -32601）。
      expect(
        srv.sent.any((m) => m['method'] == 'Input.dispatchMouseEvent'),
        isFalse,
      );
    } finally {
      await svc.dispose();
      await srv.stop();
    }
  });

  test('A3-2 对照：wheel 回退路径保持正位移语义（deltaX/deltaY 与逻辑偏移同号）', () async {
    final srv = _FakeDevTools();
    srv.respond = (msg) {
      if (msg['method'] == 'Input.synthesizeScrollGesture') {
        // 旧内核无该命令 → -32601 优雅降级 wheel。
        return {
          'id': msg['id'],
          'error': {'code': -32601, 'message': 'not found'},
        };
      }
      return _pageStub(msg);
    };
    await srv.start();
    final svc = BrowserService(policy: _AllowAllPolicy());
    await svc.attachExternal(endpoint: srv.httpUri.toString());
    try {
      await svc.evaluate('1');
      final out = await svc.scrollGestureTo('div.br');
      expect(out, contains('滚轮'));
      final w = srv.sent
          .firstWhere((m) => m['method'] == 'Input.dispatchMouseEvent');
      final p = w['params'] as Map;
      expect(p['deltaX'], 200.0, reason: 'wheel 正=向右，与逻辑偏移同号');
      expect(p['deltaY'], 150.0, reason: 'wheel 正=向下，与逻辑偏移同号');
    } finally {
      await svc.dispose();
      await srv.stop();
    }
  });
}
