import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/browser/browser_service.dart';
import 'package:my_ide/browser/chrome_cdp.dart';

/// C1 回归：OOPIF 跨进程 iframe 帧寻址通道——frameId|frameUrl 定位
/// flatten 子会话，eval/click/fill/read 按信封路由（此前子会话仅事件
/// 归并采集，跨进程 iframe 读/调/查错全部不可达）。

class _FakeDevTools {
  late HttpServer server;
  WebSocket? sock;
  final sent = <Map<String, dynamic>>[];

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
      ws.listen((data) {
        final Map<String, dynamic> msg;
        try {
          msg = jsonDecode('$data') as Map<String, dynamic>;
        } catch (_) {
          return;
        }
        sent.add(msg);
        if ('${msg['method'] ?? ''}' == 'Runtime.evaluate') {
          final sid = '${msg['sessionId'] ?? ''}';
          sock?.add(jsonEncode({
            'id': msg['id'],
            if (sid.isNotEmpty) 'sessionId': sid,
            'result': {
              'result': {'value': 'frame-eval:$sid'},
            },
          }));
          return;
        }
        sock?.add(jsonEncode({'id': msg['id'], 'result': <String, dynamic>{}}));
      }, onError: (_) {}, onDone: () {});
    });
  }

  Future<void> waitSock() async {
    for (var i = 0; i < 100 && sock == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Uri get httpUri => Uri.parse('http://127.0.0.1:${server.port}');

  Future<void> stop() async {
    try {
      await sock?.close();
    } catch (_) {}
    await server.close(force: true);
  }

  Map<String, dynamic>? lastFrameEval(String sessionId) {
    final hits = sent
        .where((m) =>
            m['method'] == 'Runtime.evaluate' &&
            '${m['sessionId'] ?? ''}' == sessionId)
        .toList();
    return hits.isEmpty ? null : hits.last;
  }
}

void main() {
  test('evaluateInFrame 按 frameId 路由子会话信封；frameUrl 子串匹配；未匹配报可读错误',
      () async {
    final srv = _FakeDevTools();
    await srv.start();
    final c = await CdpClient.connect(srv.httpUri);
    final svc = BrowserService();
    svc.attachCdpForTest(c);
    addTearDown(() async {
      svc.dispose();
      await c.close();
      await srv.stop();
    });
    await srv.waitSock();

    // 登记 flatten 子会话：sid=o1，frameId=F9，url=https://ads.example/inner
    svc.attachedToTargetForTest({
      'sessionId': 'o1',
      'frameId': 'F9',
      'targetInfo': {
        'type': 'iframe',
        'url': 'https://ads.example/inner',
      },
    });
    // 等待子会话 enable 队列首条发出（队列串行，首条 Runtime.enable）。
    for (var i = 0; i < 100; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      if (srv.sent.any((m) => '${m['sessionId'] ?? ''}' == 'o1')) break;
    }

    // frameId 路由：信封带 sessionId=o1。
    final out = await svc.evaluateInFrame('1+1', frameId: 'F9');
    expect(out, contains('frame-eval:o1'));
    expect(srv.lastFrameEval('o1'), isNotNull);

    // frameUrl 子串匹配同会话。
    final out2 = await svc.evaluateInFrame(
      '2+2',
      frameUrl: 'ads.example',
    );
    expect(out2, contains('frame-eval:o1'));

    // 未匹配帧：可读错误（不含内部细节）。
    await expectLater(
      svc.evaluateInFrame('1', frameId: 'NOPE'),
      throwsA(isA<StateError>().having(
        (e) => '$e',
        'message',
        contains('帧不可寻址'),
      )),
    );
  });

  test('detach 后帧寻址表摘除，旧 frameId 不再路由到死会话', () async {
    final srv = _FakeDevTools();
    await srv.start();
    final c = await CdpClient.connect(srv.httpUri);
    final svc = BrowserService();
    svc.attachCdpForTest(c);
    addTearDown(() async {
      svc.dispose();
      await c.close();
      await srv.stop();
    });
    await srv.waitSock();
    svc.attachedToTargetForTest({
      'sessionId': 'o2',
      'frameId': 'F1',
      'targetInfo': {'type': 'iframe', 'url': 'https://b.test/'},
    });
    for (var i = 0; i < 100; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      if (srv.sent.any((m) => '${m['sessionId'] ?? ''}' == 'o2')) break;
    }
    // detach：o2 摘除后 F1 不可寻址。
    svc.handleDetachedForTest({
      'method': 'Target.detachedFromTarget',
      'params': {'sessionId': 'o2'},
    });
    await expectLater(
      svc.evaluateInFrame('1', frameId: 'F1'),
      throwsA(isA<StateError>()),
    );
  });
}
