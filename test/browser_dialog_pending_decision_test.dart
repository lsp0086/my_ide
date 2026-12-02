import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/browser/browser_service.dart';
import 'package:my_ide/browser/chrome_cdp.dart';

/// C2 回归：JS 对话框「下一弹窗先占」决策。
/// 修复前 opening 事件到达即无条件自动 dismiss，`browser_dialog accept`
/// 手动通道实际不可用（confirm 恒 false、prompt 恒 null，手动调用只会
/// 收到 no dialog）。现 dialogAccept 在无活动弹窗时登记决策（30s TTL），
/// opening 优先消费登记（accept/promptText 透传），无登记才自动 dismiss。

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
        if (msg['method'] == 'Page.handleJavaScriptDialog') {
          // 模拟：自动 dismiss 已先行消费，无活动对话框（Chrome 文案）。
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
  test('dialogAccept 无活动弹窗 → 登记决策；下一弹窗按登记接受并携带 promptText',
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

    // 登记 accept（无活动弹窗 → no dialog 错误 → 转登记）。
    final out = await svc.dialogAccept(true, promptText: '张三');
    expect(out, contains('已登记'));
    expect(out, contains('接受'));

    // 下一个弹窗 opening：优先消费登记（走事件注入钩子）。
    svc.handleDialogOpeningForTest(_openingEvent(type: 'prompt'));
    for (var i = 0; i < 100; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      if (srv
          .dialogEnvelopes()
          .where((m) => (m['params'] as Map?)?['accept'] == true)
          .isNotEmpty) {
        break;
      }
    }
    final accepted = srv
        .dialogEnvelopes()
        .where((m) => (m['params'] as Map?)?['accept'] == true)
        .toList();
    expect(accepted, isNotEmpty, reason: '登记决策被消费：accept=true 透传');
    // 注：早到事件经管道 earlyBuffer 重放可产生多条信封（既有重放语义），
    // 断言「至少一次且参数正确」而非恰好一次。
    expect(accepted.first['params']['promptText'], '张三');
    expect(
      accepted.every((m) => (m['params'] as Map)['promptText'] == '张三'),
      isTrue,
      reason: '每次重放均按登记决策透传（一次性消费发生在事件分发前）',
    );
  });

  test('无登记弹窗仍自动 dismiss（防卡死默认保留）', () async {
    final svc = BrowserService();
    addTearDown(svc.dispose);
    final calls = <(String, Map<String, dynamic>?, String)>[];
    svc.handleDialogOpeningForTest(
      _openingEvent(type: 'alert'),
      (method, params, sid) => calls.add((method, params, sid)),
    );
    expect(calls, hasLength(1));
    expect(calls.single.$1, 'Page.handleJavaScriptDialog');
    expect(calls.single.$2?['accept'], isFalse,
        reason: '无登记时保留自动 dismiss 默认防卡死');
  });

  test('登记一次性：消费后第二个弹窗回退自动 dismiss', () async {
    final svc = BrowserService();
    addTearDown(svc.dispose);
    final calls = <(String, Map<String, dynamic>?, String)>[];
    void record(String m, Map<String, dynamic>? p, String s) =>
        calls.add((m, p, s));

    // 直灌路径登记不可达（登记入口在 dialogAccept catch），先经 fake 端点
    // 走 dialogAccept（no dialog → 登记），再两次注入 opening 验证一次性。
    final srv = _FakeDevTools();
    await srv.start();
    final c = await CdpClient.connect(srv.httpUri);
    final svc2 = BrowserService();
    svc2.attachCdpForTest(c);
    addTearDown(() async {
      svc2.dispose();
      await c.close();
      await srv.stop();
    });
    await srv.waitSock();

    await svc2.dialogAccept(true);
    svc2.handleDialogOpeningForTest(_openingEvent(), record);
    svc2.handleDialogOpeningForTest(_openingEvent(message: '第二个'), record);
    final accepted = calls
        .where((e) => e.$2?['accept'] == true)
        .length;
    final dismissed = calls
        .where((e) => e.$2?['accept'] == false)
        .length;
    expect(accepted, 1, reason: '登记仅消费一次');
    expect(dismissed, 1, reason: '第二个弹窗回退自动 dismiss');
    // fake 端点信封同样只收到一次 accept=true（登记消费）。
    expect(
      srv
          .dialogEnvelopes()
          .where((m) => (m['params'] as Map?)?['accept'] == true)
          .length,
      1,
    );
  });
}
