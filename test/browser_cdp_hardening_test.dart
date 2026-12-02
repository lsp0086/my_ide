// 浏览器 CDP 加固回归（截图与传输通道）：
// - fullPage 截图按边长钳制（>16384px 降级视口截图并标注 fullPageClamped）；
// - 写通道错误结算（WebSocket.add 无发送 Future，经 socket.done 消费统一 close）。
// 行为测试走本机回环 fake DevTools，不启动真实 Chrome；写通道结算为源码口径
// （需注入半死 socket，行为通道不可密闭复现）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_browser_tools.dart';
import 'package:my_ide/ai/url_fetch_policy.dart';
import 'package:my_ide/browser/browser_service.dart';
import 'package:my_ide/browser/chrome_cdp.dart';

/// 读取 lib 源码（单文件 part 直读）。
String _src(String libPath) => File('lib/$libPath').readAsStringSync();

/// 门禁恒放行策略（不触真实 DNS）。
class _AllowAllPolicy extends UrlFetchPolicy {
  @override
  Future<String?> rejectResolved(Uri uri) async => null;

  @override
  Future<List<InternetAddress>?> lookupChecked(String host) async => null;
}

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

/// 截图通道 fake 应答（健康探测/metrics/字体/截图数据）。
Map<String, dynamic>? _screenshotResponder(
  Map<String, dynamic> msg, {
  required double contentWidth,
  required double contentHeight,
}) {
  final method = '${msg['method'] ?? ''}';
  if (method == 'Page.getLayoutMetrics') {
    return {
      'id': msg['id'],
      'result': {
        'cssContentSize': {'width': contentWidth, 'height': contentHeight},
      },
    };
  }
  if (method == 'Page.captureScreenshot') {
    return {
      'id': msg['id'],
      'result': {
        'data': base64Encode(const [1, 2, 3, 4, 5, 6, 7, 8]),
      },
    };
  }
  if (method == 'Runtime.evaluate') {
    final expr = '${(msg['params'] as Map?)?['expression'] ?? ''}';
    if (expr.trim() == '1') {
      return {
        'id': msg['id'],
        'result': {
          'result': {'type': 'number', 'value': 1},
        },
      };
    }
    return {
      'id': msg['id'],
      'result': {
        'result': {'type': 'string', 'value': 'nofonts'},
      },
    };
  }
  return {'id': msg['id'], 'result': const {}};
}

void main() {
  group('fullPage 截图按边长钳制', () {
    test('纯函数：超限判定边界（16384 恰好不超，16384.5/20000 超限）', () {
      expect(CdpClient.fullPageOverEdgeForTest(null), isNull);
      expect(
        CdpClient.fullPageOverEdgeForTest({
          'width': CdpClient.fullPageMaxEdge,
          'height': 10,
        }),
        isNull,
        reason: '恰好等于上限不判超限',
      );
      expect(
        CdpClient.fullPageOverEdgeForTest({
          'width': CdpClient.fullPageMaxEdge + 0.5,
          'height': 10,
        }),
        CdpClient.fullPageMaxEdge + 0.5,
      );
      expect(
        CdpClient.fullPageOverEdgeForTest({'width': 200, 'height': 20000.0}),
        20000.0,
      );
      // 非数值尺寸无从度量：仅按可度量边判定。
      expect(
        CdpClient.fullPageOverEdgeForTest({'width': 'x', 'height': 20000}),
        20000.0,
      );
    });

    test('行为：超限页 fullPage 降级视口截图（无 captureBeyondViewport/clip）并标注',
        () async {
      final srv = _FakeDevTools();
      srv.onMessage = (msg) => _screenshotResponder(
            msg,
            contentWidth: 200,
            contentHeight: 20000,
          );
      await srv.start();
      CdpClient? c;
      final svc = BrowserService(policy: _AllowAllPolicy());
      try {
        c = await CdpClient.connect(srv.httpUri);
        svc.attachCdpForTest(c);
        final path = await svc.screenshot(fullPage: true);
        expect(File(path).existsSync(), isTrue);
        final cap = srv.lastOf('Page.captureScreenshot')!;
        final params = cap['params'] as Map;
        expect(
          params.containsKey('captureBeyondViewport'),
          isFalse,
          reason: '超限页必须降级为视口截图，不得直发全页位图',
        );
        expect(params.containsKey('clip'), isFalse);
        final snap = svc.lastShotSnapshotForTest;
        expect(snap, isNotNull);
        expect(snap!.path, path);
        expect(
          snap.fullPageClamped,
          isTrue,
          reason: '降级必须经 ShotSnapshot 标注 fullPageClamped',
        );
        expect(snap.fallback, isFalse);
        try {
          await File(path).delete();
        } catch (_) {}
      } finally {
        await svc.dispose();
        try {
          await c?.close();
        } catch (_) {}
        await srv.stop();
      }
    });

    test('行为：常规尺寸 fullPage 语义不变（clip+captureBeyondViewport，无降级标注）',
        () async {
      final srv = _FakeDevTools();
      srv.onMessage = (msg) =>
          _screenshotResponder(msg, contentWidth: 200, contentHeight: 900);
      await srv.start();
      CdpClient? c;
      final svc = BrowserService(policy: _AllowAllPolicy());
      try {
        c = await CdpClient.connect(srv.httpUri);
        svc.attachCdpForTest(c);
        final path = await svc.screenshot(fullPage: true);
        final cap = srv.lastOf('Page.captureScreenshot')!;
        final params = cap['params'] as Map;
        expect(params['captureBeyondViewport'], isTrue);
        expect(params['clip'], {
          'x': 0,
          'y': 0,
          'width': 200.0,
          'height': 900.0,
          'scale': 1.0,
        });
        expect(svc.lastShotSnapshotForTest!.fullPageClamped, isFalse);
        try {
          await File(path).delete();
        } catch (_) {}
      } finally {
        await svc.dispose();
        try {
          await c?.close();
        } catch (_) {}
        await srv.stop();
      }
    });

    test('工具层输出标注 fullPageClamped 降级口径', () async {
      final srv = _FakeDevTools();
      srv.onMessage = (msg) => _screenshotResponder(
            msg,
            contentWidth: 200,
            contentHeight: 20000,
          );
      await srv.start();
      CdpClient? c;
      final svc = BrowserService(policy: _AllowAllPolicy());
      try {
        c = await CdpClient.connect(srv.httpUri);
        svc.attachCdpForTest(c);
        svc.handleMainNavEventForTest('Page.frameNavigated', {
          'frame': {'id': 'main', 'url': 'https://a.test/'},
        });
        await _pump();
        final tools = AgentBrowserTools(service: svc);
        final r = await tools.execute('browser_screenshot', {
          'fullPage': true,
        });
        expect(r.ok, isTrue, reason: r.output);
        expect(r.output, contains('fullPageClamped'));
        final snap = svc.lastShotSnapshotForTest!;
        try {
          await File(snap.path).delete();
        } catch (_) {}
      } finally {
        await svc.dispose();
        try {
          await c?.close();
        } catch (_) {}
        await srv.stop();
      }
    });
  });

  group('写通道错误结算（源码口径）', () {
    test('connect 挂接 socket.done 错误消费并按传输错快速结算在途调用', () {
      final src = _src('browser/chrome_cdp.dart');
      expect(
        src.contains('socket.done.then<void>'),
        isTrue,
        reason: 'WebSocket.add 返回 void，异步写败须经 done future 消费',
      );
      expect(
        src.contains('写入通道错误'),
        isTrue,
        reason: '写通道错误须以 CDP 已关闭前缀结算（_isTransportError 归传输错）',
      );
      // send() 同步抛错快速结算保留（在途表摘除 + 抛 CDP 发送失败）。
      expect(
        src.contains("throw StateError('CDP 发送失败：\$e')"),
        isTrue,
      );
      expect(src.contains('_pending.remove(id);'), isTrue);
    });
  });
}
