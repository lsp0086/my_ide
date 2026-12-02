// A3-6 回归：健康探测并发两方按真实结果判定。读码确认当前实现已正确：
// _probeHealth 存入槽位的是 ping.then((_) {}) 派生 future（保留错误），
// catchError 只挂在独立派生 future 上（防 unhandled error），并发方
// await inFlight 仍收到失败（Dart 多监听语义，独立脚本实证）。本测试把
// 该语义锁死：并发两方共享同一条在途探测（单飞，只发一条 evaluate），
// 失败时两方都得到失败（若并发方被吞错误报健康，失败计数只会是 1）。
// 走本机回环 fake DevTools（假 CDP 流），不启动真实 Chrome。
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
class _FakeDevTools {
  late HttpServer server;
  WebSocket? sock;
  final List<Map<String, dynamic>> sent = [];
  Map<String, dynamic>? Function(Map<String, dynamic> msg) onMessage = (msg) =>
      {'id': msg['id'], 'result': const {}};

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

void main() {
  test('A3-6：并发两方共享在途探测——失败时两方都得到失败（不误报健康）', () async {
    final srv = _FakeDevTools();
    await srv.start();
    final svc = BrowserService(policy: _AllowAllPolicy());
    await svc.attachExternal(endpoint: srv.httpUri.toString());
    try {
      // 预热建连（_buildCdpLocked 路径不做健康 ping，_lastHealthyPingAt
      // 保持 null，下方 tick 不会命中 10s 节流）。
      await svc.evaluate('1');
      // 探测命令回协议错误，文案带 socket 级关键词（_isSocketLevelError
      // 命中，心跳按真实失败计数；否则忙页超时不下结论）。
      srv.onMessage = (msg) {
        if (msg['method'] == 'Runtime.evaluate') {
          return {
            'id': msg['id'],
            'error': {
              'code': -32000,
              'message': 'CDP 已关闭（模拟探测失败）',
            },
          };
        }
        return {'id': msg['id'], 'result': const {}};
      };
      final before = srv.sent
          .where((m) =>
              m['method'] == 'Runtime.evaluate' &&
              '${(m['params'] as Map)['expression']}' == '1')
          .length;
      // 复位意图世代基线（tick 前采样）。
      final beforeSeq = svc.buildSeqForTest;
      // 并发两方同一事件轮内进入 _probeHealth：首启方占槽，并发方等同一
      // future（单飞）。
      final t1 = svc.heartbeatTickForTest();
      final t2 = svc.heartbeatTickForTest();
      await Future.wait([t1, t2]);
      // 共享单飞：两方只发出一条探测表达式 '1' 的 Runtime.evaluate
      //（其余 evaluate 为失败后复位/对账流量，不计）。
      final probes = srv.sent
          .where((m) =>
              m['method'] == 'Runtime.evaluate' &&
              '${(m['params'] as Map)['expression']}' == '1')
          .length;
      expect(
        probes - before,
        1,
        reason: '并发方等同一在途 future，不自建第二条探测',
      );
      // 校验点：两方都按真实结果判定。直接读 heartbeatFailuresForTest 会
      // 被失败后的 _resetCdp→_stopHeartbeat 清零（复位入口先停心跳），改用
      // 复位意图世代观测：连续 2 次 socket 级失败才触发 _resetCdp（在 tick
      // 的 catch 内 await 完成）——若并发方被吞错误报健康，计数只有 1，
      // 复位不会发生、世代不增。
      expect(
        svc.buildSeqForTest,
        greaterThan(beforeSeq),
        reason: '两方各计一次 socket 级失败（累计 2）触发复位；'
            '并发方被吞错即计数仅 1 不复位',
      );
    } finally {
      await svc.dispose();
      await srv.stop();
    }
  });
}
