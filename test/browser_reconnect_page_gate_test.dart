// Round 回归：重连后 URL 对账同步须走门禁 + 清当页缓冲。
// 修复前 _reconcileReconnectedPage 只同步 _currentUrl 并留 nav 痕迹：
//  (a) file/私网/元数据地址会被无条件同步进 _currentUrl，工具层
//      read/screenshot 直接把脏页内容当本页证据输出（无 blocked 标注）；
//  (b) 旧页 console/network/请求缓冲不随新页 URL 清空，串页归因。
// 现复用 _handleMainNavUrl 的门禁 + _clearPageBuffersKeepFrom 口径。
// 既有"URL 漂移即同步"回归见 test/browser_read_snapshot_channel_test.dart
// （C13 重连后对账组），本文件只补门禁/清缓冲两条新用例。

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/url_fetch_policy.dart';
import 'package:my_ide/browser/browser_service.dart';
import 'package:my_ide/browser/chrome_cdp.dart';

/// 全放行策略——对账 URL 一律过门禁（不伪造拒绝）。
class _AllowAllPolicy extends UrlFetchPolicy {
  @override
  Future<String?> rejectResolved(Uri uri) async => null;

  @override
  Future<List<InternetAddress>?> lookupChecked(String host) async => null;
}

/// 本机回环 fake DevTools：ws 信令桩。Page.getFrameTree 返回帧树 URL，
/// Runtime.evaluate('location.href') 返回 [liveUrl]（可逐用例改写）。
class _FakeDevTools {
  _FakeDevTools({this.liveUrl = 'https://a.test/page'});

  late HttpServer server;
  final List<WebSocket> _socks = [];
  final List<Map<String, dynamic>> sent = [];
  String liveUrl;

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    final wsBase = 'ws://127.0.0.1:${server.port}';
    server.listen((req) async {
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
          final resp = _respond(msg);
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

  Map<String, dynamic>? _respond(Map msg) {
    final method = '${msg['method'] ?? ''}';
    final params = (msg['params'] as Map?) ?? const {};
    switch (method) {
      case 'Runtime.evaluate':
        final expr = '${params['expression'] ?? ''}';
        if (expr.contains('location.href')) {
          return _value(msg, liveUrl);
        }
        return _value(msg, '1');
      case 'Page.getFrameTree':
        return {
          'id': msg['id'],
          'result': {
            'frameTree': {
              'frame': {'id': 'f1', 'url': 'https://a.test/'},
            },
          },
        };
      default:
        return {'id': msg['id'], 'result': <String, dynamic>{}};
    }
  }

  Map<String, dynamic> _value(Map msg, Object? v) => {
        'id': msg['id'],
        'result': {
          'result': {'type': 'string', 'value': v},
        },
      };

  Uri get httpUri => Uri.parse('http://127.0.0.1:${server.port}');

  Future<void> stop() async {
    for (final s in List.of(_socks)) {
      try {
        await s.close();
      } catch (_) {}
    }
    await server.close(force: true);
  }
}

void main() {
  test('对账门禁：非 http(s) 漂移地址被拒 → 同步真址并标注 blocked', () async {
    final srv = _FakeDevTools(liveUrl: 'file:///etc/passwd');
    await srv.start();
    final svc = BrowserService(policy: _AllowAllPolicy());
    CdpClient? c;
    try {
      c = await CdpClient.connect(srv.httpUri);
      svc.attachCdpForTest(c);
      svc.handleMainNavEventForTest('Page.frameNavigated', {
        'frame': {'id': 'main', 'url': 'https://a.test/'},
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await svc.reconcileReconnectedPageForTest(c);
      expect(svc.currentUrl, 'file:///etc/passwd',
          reason: 'D1 同口径：拒绝仍同步真址（不洗白成旧公网 URL）');
      expect(svc.urlBlocked, isTrue,
          reason: '门禁拒绝必须标注 blocked，工具层据此隔离私页内容');
      expect(
        svc.console.entries.any((e) =>
            e.message.contains('重连后对账') &&
            e.message.contains('门禁拒绝')),
        isTrue,
        reason: '拒绝须留痕可查',
      );
    } finally {
      await svc.dispose();
      await c?.close();
      await srv.stop();
    }
  });

  test('对账放行：跨文档漂移同步 URL 并清当页缓冲（保留新证据）', () async {
    final srv = _FakeDevTools(liveUrl: 'https://b.test/other');
    await srv.start();
    final svc = BrowserService(policy: _AllowAllPolicy());
    CdpClient? c;
    try {
      c = await CdpClient.connect(srv.httpUri);
      svc.attachCdpForTest(c);
      svc.handleMainNavEventForTest('Page.frameNavigated', {
        'frame': {'id': 'main', 'url': 'https://a.test/'},
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      // 旧页证据：对账前压入 console/network/请求表条目。
      svc.console.pushText('error', '旧页错误', url: 'https://a.test/old.js');
      svc.networkFailures.push('https://a.test/old.js', 'net::ERR_FAILED');
      await svc.reconcileReconnectedPageForTest(c);
      expect(svc.currentUrl, 'https://b.test/other');
      expect(svc.urlBlocked, isFalse, reason: 'http(s) 公网地址放行');
      expect(
        svc.console.entries.any((e) => e.message == '旧页错误'),
        isFalse,
        reason: '跨文档对账须清当页 console 缓冲（防旧页证据串页）',
      );
      expect(
        svc.console.entries.any((e) => e.message.contains('重连后对账')),
        isTrue,
        reason: '同步痕迹仍须可查',
      );
    } finally {
      await svc.dispose();
      await c?.close();
      await srv.stop();
    }
  });

  test('对账同文档 hash 漂移：只同步 URL 不清缓冲', () async {
    final srv = _FakeDevTools(liveUrl: 'https://a.test/page#/next');
    await srv.start();
    final svc = BrowserService(policy: _AllowAllPolicy());
    CdpClient? c;
    try {
      c = await CdpClient.connect(srv.httpUri);
      svc.attachCdpForTest(c);
      // 本地认知为同源 hash 地址（漂移仅 fragment 不同）。
      svc.handleMainNavEventForTest('Page.frameNavigated', {
        'frame': {'id': 'main', 'url': 'https://a.test/page#/prev'},
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      svc.console.pushText('error', '同页错误', url: 'https://a.test/app.js');
      await svc.reconcileReconnectedPageForTest(c);
      expect(svc.currentUrl, 'https://a.test/page#/next');
      expect(
        svc.console.entries.any((e) => e.message == '同页错误'),
        isTrue,
        reason: '同文档导航不清缓冲（R3-B3 口径：同文档证据保留）',
      );
      expect(svc.urlBlocked, isFalse);
    } finally {
      await svc.dispose();
      await c?.close();
      await srv.stop();
    }
  });
}