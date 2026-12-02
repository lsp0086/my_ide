// 子会话 Fetch 拦截同步队列复检回归（C3）：_syncChildSessionFetch 的队列
// 任务出队时复检会话存活——死会话（detach 摘除登记）不再逐条 5s 超时
// 占住全局串行 enable 队列（对照 _onAttachedToTarget 的 C12 同口径复检）。
// 走本机回环 fake DevTools，不启动真实 Chrome。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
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

/// 本机回环假 DevTools：ws 按 [onMessage] 回包，[hang] 可让指定
/// method+sessionId 的命令挂起（记录 msg），[releaseHung] 补发回包解挂。
class _FakeDevTools {
  late HttpServer server;
  WebSocket? sock;
  final List<Map<String, dynamic>> sent = [];
  final List<Map<String, dynamic>> hung = [];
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

  /// 挂起指定命令（不回包），记录挂起帧供 release。
  void hang(Map<String, dynamic> msg) => hung.add(msg);

  /// 补发全部挂起帧的回包（解挂）。
  void releaseHung() {
    final s = sock;
    if (s == null) return;
    for (final m in List.of(hung)) {
      try {
        s.add(jsonEncode({'id': m['id'], 'result': const {}}));
      } catch (_) {}
    }
    hung.clear();
  }

  bool hasSent(String method, {String? sessionId}) => sent.any(
    (m) => m['method'] == method && (sessionId == null || m['sessionId'] == sessionId),
  );

  Uri get httpUri => Uri.parse('http://127.0.0.1:${server.port}');

  Future<void> stop() async {
    try {
      await sock?.close();
    } catch (_) {}
    await server.close(force: true);
  }
}

void main() {
  test('C3：队列任务出队复检存活——detach 后不再向死会话发 Fetch.enable', () async {
    final srv = _FakeDevTools();
    srv.onMessage = (msg) {
      // 子会话 s1 的 enable 批次挂起（撑开队列），主会话命令正常回包。
      if (msg['method'] == 'Runtime.enable' && msg['sessionId'] == 's1') {
        srv.hang(msg);
        return null;
      }
      return {'id': msg['id'], 'result': const {}};
    };
    await srv.start();
    final svc = BrowserService(policy: _AllowAllPolicy());
    final c = await CdpClient.connect(srv.httpUri);
    svc.attachCdpForTest(c);
    try {
      // 登记 OOPIF 子会话：入队 enable 批次（首项挂起，占住队列）。
      svc.attachedToTargetForTest({
        'sessionId': 's1',
        'targetInfo': {'url': 'https://a.test/frame'},
      });
      await _waitFor(() => srv.hasSent('Runtime.enable', sessionId: 's1'));
      // 配置凭据并激活 auth 拦截：_syncChildSessionFetch 排队 Fetch.enable(s1)
      // ——排在挂起的 enable 批次之后。
      svc.setBasicAuth(username: 'u', password: 'p', url: 'https://a.test/');
      final enableFut = svc.enableAuthInterceptionForTest('https://a.test/x');
      await _waitFor(() => false, timeoutMs: 30); // 让排队动作先落地。
      // 等待窗口内子会话 detach（登记摘除）。
      svc.handleDetachedForTest({
        'method': 'Target.detachedFromTarget',
        'params': {'sessionId': 's1'},
      });
      // 解挂：enable 批次恢复，C12 复检短路；Fetch.enable 任务出队时
      // C3 复检亦应短路——不再向死会话发送。
      srv.releaseHung();
      await enableFut;
      expect(
        srv.hasSent('Fetch.enable', sessionId: 's1'),
        isFalse,
        reason: 'C3：死会话的队列任务出队时须复检存活并跳过（不占队列 5s 超时）',
      );
      // 对照：主会话 Fetch.enable 正常下发（拦截语义不回归）。
      expect(srv.hasSent('Fetch.enable'), isTrue);
    } finally {
      await svc.dispose();
      try {
        await c.close();
      } catch (_) {}
      await srv.stop();
    }
  });
}

Future<void> _waitFor(bool Function() cond, {int timeoutMs = 2000}) async {
  for (var i = 0; i < timeoutMs && !cond(); i += 10) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}
