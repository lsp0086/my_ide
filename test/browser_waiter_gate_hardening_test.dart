// C 组（C47-C53）缺陷修复回归：trace 收尾漏发 Tracing.end、load 等待器
// 主帧门被子会话/子帧武装、reload 重试复用旧连接 loaderId、子帧收敛
// loaderId 校验、子会话 Page.enable、networkIdleEvent lifecycle 降级、
// 陈旧拒绝条目证据污染。行为用例走本机回环 fake DevTools；口径用例按
// 源码锚定（与 browser_cdp_gap_fixes_test 同惯例）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_browser_tools.dart';
import 'package:my_ide/ai/url_fetch_policy.dart';
import 'package:my_ide/browser/browser_service.dart';

String _src(String rel) {
  var out = File('lib/$rel').readAsStringSync();
  final stem = rel.split('/').last.replaceAll('.dart', '');
  final parts = File('lib/$rel')
      .parent
      .listSync()
      .whereType<File>()
      .where((f) {
        final name = f.uri.pathSegments.last;
        return name.startsWith('${stem}_') && name.endsWith('.dart');
      })
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  for (final f in parts) {
    out += f.readAsStringSync();
  }
  return out;
}

class _FakeDevTools {
  late HttpServer server;
  final List<WebSocket> _socks = [];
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
        req.response.write(jsonEncode([
          {
            'id': 't1',
            'type': 'page',
            'url': 'https://a.test/',
            'webSocketDebuggerUrl': '$wsBase/devtools/page/t1',
          },
        ]));
        await req.response.close();
        return;
      }
      final ws = await WebSocketTransformer.upgrade(req);
      _socks.add(ws);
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
        onDone: () => _socks.remove(ws),
      );
    });
  }

  Uri get httpUri => Uri.parse('http://127.0.0.1:${server.port}');

  int countOf(String method) => sent.where((m) => m['method'] == method).length;

  Future<void> stop() async {
    for (final s in List.of(_socks)) {
      try {
        await s.close();
      } catch (_) {}
    }
    await server.close(force: true);
  }
}

/// 全允许抓取策略（external 分支门禁放行，与 gap fixes 测试同口径）。
class _AllowAllPolicy extends UrlFetchPolicy {
  @override
  Future<String?> rejectResolved(Uri uri) async => null;

  @override
  Future<List<InternetAddress>?> lookupChecked(String host) async => null;
}

void main() {
  test('C47：ReportEvents 回落档 traceEnd 补发 Tracing.end，可再次起采',
      () async {
    // 复现：流式起采失败回落 ReportEvents 后，traceEnd 整块 if
    // （_traceStreaming）被跳过，Tracing.end 永不发送；下次 traceStart
    // 的 Tracing.start 因 "already started" 两试均败，trace 直到重连前
    // 永久不可用。
    final srv = _FakeDevTools();
    srv.onMessage = (msg) {
      final method = '${msg['method']}';
      if (method == 'Tracing.start') {
        final stream = (msg['params'] as Map?)?['stream'] == true;
        if (stream) {
          // 老内核：ReturnAsStream 参数报错 → 回落 ReportEvents。
          return {
            'id': msg['id'],
            'error': {'code': -32601, 'message': 'stream unsupported'},
          };
        }
        return {'id': msg['id'], 'result': const {}};
      }
      if (method == 'Tracing.end') {
        return {'id': msg['id'], 'result': const {}};
      }
      if (method == 'Runtime.evaluate') {
        return {
          'id': msg['id'],
          'result': {
            'result': {'type': 'number', 'value': 1},
          },
        };
      }
      return {'id': msg['id'], 'result': const {}};
    };
    await srv.start();
    final svc = BrowserService(policy: _AllowAllPolicy());
    final tools = AgentBrowserTools(service: svc);
    try {
      await svc.attachExternal(endpoint: srv.httpUri.toString());
      await svc.evaluate('1');
      // currentUrl 非空基线（工具层"尚未打开页面"守卫用）。
      svc.handleMainNavEventForTest('Page.frameNavigated', {
        'frame': {'id': 'main', 'url': 'https://a.test/'},
      });
      // 第一次起采（回落 ReportEvents 档）。直调 service 层（工具层另包
      // UNTRUSTED 围栏，本用例只验协议行为）。
      await svc.traceStart();
      expect(srv.countOf('Tracing.start'), greaterThanOrEqualTo(1),
          reason: '起采已发出（流式尝试+回落重试，计数 ≥1）');
      // 收尾：回落档也必须发 Tracing.end。
      await svc.traceEnd();
      expect(srv.countOf('Tracing.end'), 1,
          reason: 'C47：ReportEvents 回落档补发 Tracing.end');
      // 再次起采：不得因 already started 失败（内核侧采集已停）。
      await svc.traceStart();
      expect(
          srv.countOf('Tracing.start'), greaterThan(srv.countOf('Tracing.end')),
          reason: 'C47：再次起采成功（又是流式失败+回落两试）');
    } finally {
      await tools.dispose();
      await srv.stop();
    }
  });

  group('C 组源码口径锚定', () {
    test('C48：主帧 Document 响应门过滤子会话/子帧', () {
      final src = _src('browser/chrome_cdp_load_waiter.dart');
      final i = src.indexOf('_sawMainFrameResponse = true;');
      expect(i, greaterThan(0));
      final start = src.lastIndexOf("m == 'Network.responseReceived'", i);
      expect(start, greaterThanOrEqualTo(0));
      final win = src.substring(start, i);
      expect(win.contains("e['sessionId']"), isTrue,
          reason: 'C48：OOPIF 子会话（信封 sessionId 非空）不得武装主帧门');
      expect(win.contains('_childFrames.contains'), isTrue,
          reason: 'C48：同进程子帧 Document 响应不得武装主帧门');
    });

    test('C49：reload loaderId 快照在重试闭包内', () {
      final src = _src('browser/browser_service_navigation.dart');
      expect(src.contains('final lid = (loaderId ?? c.targetLoaderId).trim();'),
          isTrue,
          reason: 'C49：lid 与当前连接同源（换连后取新 client 的 loaderId）');
    });

    test('C50：waitFrames 子帧收敛校验 loaderId', () {
      final src = _src('browser/chrome_cdp_load_waiter.dart');
      final i = src.indexOf('bool _isSubframeLoad(');
      final win = src.substring(i);
      expect(win.contains('eventLoader != loaderId'), isTrue,
          reason: 'C50：旧页迟到子帧 load（loaderId 不匹配）不得收敛');
    });

    test('C51：子会话 enable 队列含 Page.enable', () {
      final src = _src('browser/browser_service_cdp_events.dart');
      expect(src.contains("'Page.enable',"), isTrue,
          reason: 'C51：OOPIF 弹窗事件须按会话显式 enable');
    });

    test('C52：networkIdleEvent 档 lifecycle 失败降级', () {
      final src = _src('browser/browser_service_network_wait.dart');
      expect(src.contains('cdp.lifecycleOk'), isTrue,
          reason: 'C52：lifecycleOk=false 时降级，不恒等满超时');
      expect(src.contains("effectiveMode = 'response';"), isTrue);
    });

    test('C53：评估后维持原口径——陈旧拒绝仍写 console（证据可查）', () {
      // 评估结论：既有回归 browser_cdp_regression_test 明确锚定"拒绝
      // 证据仍须可查（url 按本导航归因）"，stale 只拦真址/blocked。
      // 本项不采纳加守卫（会破坏已确立语义），仅固定口径防误改。
      final src = _src('browser/browser_service_nav_events.dart');
      expect(src.contains('C53 评估后维持原口径'), isTrue);
    });
  });
}