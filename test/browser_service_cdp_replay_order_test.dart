// CDP 重连建连回放时序回归（C2）：正式订阅先挂、缓冲回放后执行的旧时序下，
// await earlySub.cancel() 期间新事件被实时处理，enable 重放的历史事件晚于
// 新事件落地（console 时序倒置）。修后回放窗内新事件先入队，回放完成再串行消费。
// 走本机回环 fake DevTools，不启动真实 Chrome。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_browser_tools.dart';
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
          sent.add(msg);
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

  void pushEvent(Map<String, dynamic> event) {
    final s = sock;
    if (s == null) return;
    try {
      s.add(jsonEncode(event));
    } catch (_) {}
  }

  Uri get httpUri => Uri.parse('http://127.0.0.1:${server.port}');

  Future<void> stop() async {
    try {
      await sock?.close();
    } catch (_) {}
    await server.close(force: true);
  }
}

void main() {
  test('C2：回放窗内新事件排队，enable 重放的历史事件先于新事件落地', () async {
    final srv = _FakeDevTools();
    srv.onMessage = (msg) {
      // 建连 enable 期注入的事件进 earlyBuffer → 回放序列。
      if (msg['method'] == 'Log.enable') {
        srv.pushEvent(_consoleEvent('replayed-during-enable'));
      }
      // 路由拦截 Fetch.enable 由正式订阅挂接后 unawaited 发出——其事件
      // 恰落在 listen→cancel 的回放窗口，修后必须排队等回放完成再消费。
      if (msg['method'] == 'Fetch.enable') {
        srv.pushEvent(_consoleEvent('live-during-replay-window'));
      }
      return {'id': msg['id'], 'result': const {}};
    };
    await srv.start();
    final svc = BrowserService(policy: _AllowAllPolicy());
    final tools = AgentBrowserTools(service: svc);
    try {
      // 先建路由规则：建连期 _syncRouteInterception 才会发 Fetch.enable。
      await svc.addRoute(
        BrowserRouteRule(
          id: 'rt-replay',
          pattern: 'https://blocked.test/*',
          action: 'abort',
        ),
      );
      await svc.attachExternal(endpoint: srv.httpUri.toString());
      // 预热建连（事件订阅经真实 client 激活）。
      await svc.evaluate('1');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final replayed = svc.console.entries
          .where((e) => e.message.contains('replayed-during-enable'))
          .toList();
      final live = svc.console.entries
          .where((e) => e.message.contains('live-during-replay-window'))
          .toList();
      expect(replayed, hasLength(1), reason: 'enable 期事件经缓冲回放不丢');
      expect(live, hasLength(1), reason: '回放窗内新事件排队消费，不丢不双投');
      expect(
        replayed.single.seq < live.single.seq,
        isTrue,
        reason:
            'C2：回放（历史）事件须先于回放窗内新事件落地（console 时序保序）',
      );
    } finally {
      await tools.dispose();
      await svc.dispose();
      await srv.stop();
    }
  });
}

Map<String, dynamic> _consoleEvent(String text) => {
  'method': 'Runtime.consoleAPICalled',
  'params': {
    'type': 'log',
    'args': [
      {'value': text},
    ],
  },
};
