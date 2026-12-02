// Round 回归：CDP 连接复位须清空在途弹窗信封与「下一弹窗先占」登记。
// 修复前 _resetCdpInner 清了 _sessionUrls/_sessionFrames 等连接级归因表，
// 却漏掉 _pendingDialogSids/_pendingDialogDecision：断连后 dialogAccept 仍
// 按旧会话信封路由（Chrome 侧已随旧连接释放 → no dialog 误报已处理），
// 残留登记还会被下一连接的无关注册误消费。本测试锁定 reset 后弹窗状态为空。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/browser/browser_service.dart';
import 'package:my_ide/browser/chrome_cdp.dart';

/// 本机回环 fake DevTools：ws 信令桩（Page.handleJavaScriptDialog 报无活动
/// 对话框，驱动 dialogAccept 走「登记」分支）。
class _FakeDevTools {
  _FakeDevTools({this.hangDialog = false});

  late HttpServer server;
  WebSocket? sock;
  final sent = <Map<String, dynamic>>[];

  /// hangDialog=true 时 Page.handleJavaScriptDialog 只记录不回包——模拟
  /// dismiss 在途（信封仍在 _pendingDialogSids 队列中）的窗口，供 reset
  /// 清理断言使用；置回 false 即恢复正常回包。
  bool hangDialog;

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
        if (msg['method'] == 'Page.handleJavaScriptDialog') {
          if (hangDialog) return;
          sock?.add(jsonEncode({
            'id': msg['id'],
            'error': {'code': -32000, 'message': 'No dialog is showing'},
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

  List<Map<String, dynamic>> dialogEnvelopes() => sent
      .where((m) => m['method'] == 'Page.handleJavaScriptDialog')
      .toList();
}

Map<String, dynamic> _openingEvent({
  String type = 'confirm',
  String message = '确认？',
  String sessionId = '',
}) =>
    {
      'method': 'Page.javascriptDialogOpening',
      'params': {'type': type, 'message': message, 'url': 'https://a.test/'},
      if (sessionId.isNotEmpty) 'sessionId': sessionId,
    };

void main() {
  test('reset 后在途弹窗信封清空：dialogAccept 不再按旧 sid 路由', () async {
    final srv = _FakeDevTools(hangDialog: true);
    await srv.start();
    final c1 = await CdpClient.connect(srv.httpUri);
    final svc = BrowserService();
    svc.attachCdpForTest(c1);
    addTearDown(() async {
      svc.dispose();
      await c1.close();
      await srv.stop();
    });
    await srv.waitSock();

    // 注入一枚带 sessionId 的弹窗事件；fake 端点在 dismiss 回包前挂着，
    // sid 停留在待定队列（真实断连窗口内同样如此）。
    svc.handleDialogOpeningForTest(_openingEvent(sessionId: 'sess-old'));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(svc.pendingDialogSidsForTest, contains('sess-old'),
        reason: '前置：flatten 子会话弹窗 sid 已入待定队列');

    // 连接复位：旧连接的信封必须随之清空（sessionId 已随旧 client 失效）。
    await svc.resetCdpForTest();
    expect(svc.pendingDialogSidsForTest, isEmpty,
        reason: 'reset 同处清 _pendingDialogSids（与 _sessionUrls 同生命周期）');

    // 复位后重连（同端点复用语义），dialogAccept 不得再命中旧信封。
    srv.hangDialog = false;
    final before = srv.sent.length;
    final c2 = await CdpClient.connect(srv.httpUri);
    svc.attachCdpForTest(c2);
    await srv.waitSock();
    final out = await svc.dialogAccept(true);
    expect(out, contains('已登记'));
    for (final env in srv.sent.skip(before)) {
      if (env['method'] != 'Page.handleJavaScriptDialog') continue;
      expect('${env['sessionId'] ?? ''}', isNot('sess-old'),
          reason: '复位后的 dialogAccept 不得路由到旧连接会话信封');
    }
    await c2.close();
  });

  test('reset 后 pending dialog 决策登记清空：下一弹窗回退自动 dismiss',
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

    // 无活动弹窗 → no dialog → 登记「下一弹窗接受」。
    final out = await svc.dialogAccept(true, promptText: '张三');
    expect(out, contains('已登记'));
    expect(svc.pendingDialogDecisionForTest, isNotNull);
    // 复位前快照 accept=true 信封数（dialogAccept 自身发出的那次）。
    final acceptedBeforeReset = srv
        .dialogEnvelopes()
        .where((m) => (m['params'] as Map?)?['accept'] == true)
        .length;

    // 连接复位：登记随之清空（旧连接的登记不得跨连接生效）。
    await svc.resetCdpForTest();
    expect(svc.pendingDialogDecisionForTest, isNull,
        reason: 'reset 同处清 _pendingDialogDecision');

    // 新连接的弹窗事件：无登记 → 走自动 dismiss 默认（不再消费旧登记）。
    final calls = <(String, Map<String, dynamic>?, String)>[];
    svc.handleDialogOpeningForTest(
      _openingEvent(message: '复位后的新弹窗'),
      (m, p, s) => calls.add((m, p, s)),
    );
    expect(calls, hasLength(1));
    expect(calls.single.$2?['accept'], isFalse,
        reason: 'reset 已清 _pendingDialogDecision：不得误消费旧连接的登记');
    // 复位后不得新增 accept=true 信封（登记不会被跨连接复放）。
    final acceptedAfterReset = srv
        .dialogEnvelopes()
        .where((m) => (m['params'] as Map?)?['accept'] == true)
        .length;
    expect(acceptedAfterReset, acceptedBeforeReset,
        reason: '复位后的弹窗只走自动 dismiss：不得复放旧登记的 accept=true');
  });
}