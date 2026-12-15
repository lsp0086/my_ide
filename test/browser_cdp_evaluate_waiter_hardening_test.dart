// 浏览器 CDP 加固回归（求值与事件等待器）：
// - Runtime.evaluate 老内核降级重试收窄为仅 -32602 且点名 serializationOptions
//   （序列化阶段报错不得重发，防副作用 eval 双跑）；
// - NetworkEventWaiter 主连接档过滤 sessionId 非空事件（OOPIF/worker 不误命中）。
// 行为测试走本机回环 fake DevTools，不启动真实 Chrome。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/browser/chrome_cdp.dart';

/// 本机回环假 DevTools：/json/list 返回单一 page target，ws 信令桩。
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

  int countOf(String method) => sent.where((m) => m['method'] == method).length;

  Map<String, dynamic>? lastOf(String method) {
    for (final m in sent.reversed) {
      if (m['method'] == method) return m;
    }
    return null;
  }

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
  group('Runtime.evaluate 降级重试条件收窄', () {
    test('仅 -32602 且点名 serializationOptions 才去参重试一次', () async {
      final srv = _FakeDevTools();
      srv.onMessage = (msg) {
        if (msg['method'] == 'Runtime.evaluate') {
          final params = (msg['params'] as Map?) ?? const {};
          if (params.containsKey('serializationOptions')) {
            return {
              'id': msg['id'],
              'error': {
                'code': -32602,
                'message': "Unknown parameter 'serializationOptions'",
              },
            };
          }
          return {
            'id': msg['id'],
            'result': {
              'result': {'type': 'number', 'value': 42},
            },
          };
        }
        return {'id': msg['id'], 'result': const {}};
      };
      await srv.start();
      CdpClient? c;
      try {
        c = await CdpClient.connect(srv.httpUri);
        final r = await c.evaluate('1+1');
        // send() 返回已剥信封的 CDP result：{'result': {type, value}}。
        final inner = r['result'] as Map;
        expect(inner['value'], 42, reason: '去参重试后应成功');
        expect(srv.countOf('Runtime.evaluate'), 2, reason: '首发+去参重试共 2 次');
        final retry = srv.lastOf('Runtime.evaluate')!['params'] as Map;
        expect(
          retry.containsKey('serializationOptions'),
          isFalse,
          reason: '重试必须去掉 serializationOptions',
        );
      } finally {
        try {
          await c?.close();
        } catch (_) {}
        await srv.stop();
      }
    });

    test('序列化阶段报错（非 -32602）不重发，防副作用 eval 双跑', () async {
      final srv = _FakeDevTools();
      srv.onMessage = (msg) {
        if (msg['method'] == 'Runtime.evaluate') {
          return {
            'id': msg['id'],
            'error': {
              'code': -32000,
              'message': 'Serialization failed (serialization)',
            },
          };
        }
        return {'id': msg['id'], 'result': const {}};
      };
      await srv.start();
      CdpClient? c;
      try {
        c = await CdpClient.connect(srv.httpUri);
        await expectLater(
          c.evaluate('sideEffect()'),
          throwsA(isA<StateError>()),
        );
        expect(
          srv.countOf('Runtime.evaluate'),
          1,
          reason: '序列化阶段报错必须只发一次（重发即副作用双跑）',
        );
      } finally {
        try {
          await c?.close();
        } catch (_) {}
        await srv.stop();
      }
    });

    test('泛化 Invalid parameters（非 serializationOptions 点名）不重试', () async {
      final srv = _FakeDevTools();
      srv.onMessage = (msg) {
        if (msg['method'] == 'Runtime.evaluate') {
          return {
            'id': msg['id'],
            'error': {'code': -32601, 'message': 'Invalid parameters: foo'},
          };
        }
        return {'id': msg['id'], 'result': const {}};
      };
      await srv.start();
      CdpClient? c;
      try {
        c = await CdpClient.connect(srv.httpUri);
        await expectLater(c.evaluate('1'), throwsA(isA<StateError>()));
        expect(srv.countOf('Runtime.evaluate'), 1);
      } finally {
        try {
          await c?.close();
        } catch (_) {}
        await srv.stop();
      }
    });

    test('-32602 泛化 Invalid parameters 命中词表，去 serializationOptions 重试一次', () async {
      // 第6轮-C2：Chrome 老内核实际只回 'Invalid parameters' 不点名参数名
      // （词表放宽目的即此），该形态必须去 serializationOptions 重试一次，
      // 老内核上 evaluate 通道才可用。
      final srv = _FakeDevTools();
      srv.onMessage = (msg) {
        if (msg['method'] == 'Runtime.evaluate') {
          final params = (msg['params'] as Map?) ?? const {};
          if (params.containsKey('serializationOptions')) {
            return {
              'id': msg['id'],
              'error': {'code': -32602, 'message': 'Invalid parameters: timeout'},
            };
          }
          return {
            'id': msg['id'],
            'result': {
              'result': {'type': 'number', 'value': 7},
            },
          };
        }
        return {'id': msg['id'], 'result': const {}};
      };
      await srv.start();
      CdpClient? c;
      try {
        c = await CdpClient.connect(srv.httpUri);
        final r = await c.evaluate('3+4');
        final inner = r['result'] as Map;
        expect(inner['value'], 7, reason: '去参重试后应成功');
        expect(srv.countOf('Runtime.evaluate'), 2, reason: '首发+去参重试共 2 次');
        final retry = srv.lastOf('Runtime.evaluate')!['params'] as Map;
        expect(
          retry.containsKey('serializationOptions'),
          isFalse,
          reason: '重试必须去掉 serializationOptions',
        );
      } finally {
        try {
          await c?.close();
        } catch (_) {}
        await srv.stop();
      }
    });

    test('-32602 消息未命中形态词表不重试（值域类错误单发）', () async {
      // 词表外的参数错（如 timeout 值域）——去 serializationOptions 也修
      // 不动该参数，重发纯属双发，保持一次即抛。
      final srv = _FakeDevTools();
      srv.onMessage = (msg) {
        if (msg['method'] == 'Runtime.evaluate') {
          return {
            'id': msg['id'],
            'error': {'code': -32602, 'message': 'timeout value out of range'},
          };
        }
        return {'id': msg['id'], 'result': const {}};
      };
      await srv.start();
      CdpClient? c;
      try {
        c = await CdpClient.connect(srv.httpUri);
        await expectLater(c.evaluate('1'), throwsA(isA<StateError>()));
        expect(srv.countOf('Runtime.evaluate'), 1);
      } finally {
        try {
          await c?.close();
        } catch (_) {}
        await srv.stop();
      }
    });
  });

  group('NetworkEventWaiter 主连接档过滤子会话事件', () {
    test('sessionId 非空的命中事件不收敛等待，同事件无 sessionId 即收敛', () async {
      final ctrl = StreamController<Map<String, dynamic>>.broadcast();
      final waiter = NetworkEventWaiter(
        _StreamSource(ctrl.stream),
        timeout: const Duration(seconds: 2),
        mode: 'request',
        matches: (url) => url.contains('x.test'),
      );
      try {
        // OOPIF/worker 子会话事件（信封 sessionId 非空）：不得命中主帧等待。
        ctrl.add({
          'method': 'Network.requestWillBeSent',
          'params': {
            'request': {'url': 'https://x.test/a'},
            'requestId': 'r1',
          },
          'sessionId': 'sid-worker-1',
        });
        await _pump(50);
        expect(
          waiter.isDone,
          isFalse,
          reason: '子会话事件不得命中主连接等待器',
        );
        // 同一事件无 sessionId（主连接）：正常收敛。
        ctrl.add({
          'method': 'Network.requestWillBeSent',
          'params': {
            'request': {'url': 'https://x.test/a'},
            'requestId': 'r1',
          },
        });
        final r = await waiter.future;
        expect(r['url'], 'https://x.test/a');
        expect(r['requestId'], 'r1');
      } finally {
        waiter.dispose();
        await ctrl.close();
      }
    });

    test('networkIdleEvent 档同样过滤子会话 lifecycle 事件', () async {
      final ctrl = StreamController<Map<String, dynamic>>.broadcast();
      final waiter = NetworkEventWaiter(
        _StreamSource(ctrl.stream),
        timeout: const Duration(seconds: 2),
        mode: 'networkIdleEvent',
        matches: (_) => true,
      );
      try {
        ctrl.add({
          'method': 'Page.lifecycleEvent',
          'params': {'name': 'networkIdle'},
          'sessionId': 'sid-oopif',
        });
        await _pump(50);
        expect(waiter.isDone, isFalse);
        ctrl.add({
          'method': 'Page.lifecycleEvent',
          'params': {'name': 'networkIdle'},
        });
        await waiter.future;
      } finally {
        waiter.dispose();
        await ctrl.close();
      }
    });
  });
}

/// NetworkEventWaiter 可注入的最小事件源。
class _StreamSource implements LoadEventSource {
  _StreamSource(this.events);
  @override
  final Stream<Map<String, dynamic>> events;
}
