// A3-3/A3-4 回归：子会话 URL 归因更新。
// A3-3：_sessionUrls 仅在 attachedToTarget 登记初址（常为 about:blank），
// Target.targetInfoChanged 此前只回填 _discoveredTargets——子页导航后
// console/异常/网络失败事件按 _sessionUrls[sid] 归因永久错挂初址。修后
// targetInfoChanged（子会话信封）同步更新 _sessionUrls。
// A3-4：openInNewTab 显式 Target.attachToTarget 不产生 attachedToTarget
// 事件，临时会话 sid 不入 _sessionUrls，事件按 _currentUrl 回退归因旧页；
// 修后 attach 成功即登记（about:blank 占位）、导航成功回填真址。autoAttach
// 为页面级（挂当前页 client），兄弟新 tab 不会被再挂（无双 enable 前提）。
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

  void pushEvent(Map<String, dynamic> event) {
    final s = sock;
    if (s == null) return;
    try {
      s.add(jsonEncode(event));
    } catch (_) {}
  }

  bool sentTo(String method, String sessionId) =>
      sent.any((m) => m['method'] == method && m['sessionId'] == sessionId);

  Future<void> stop() async {
    try {
      await sock?.close();
    } catch (_) {}
    await server.close(force: true);
  }
}

/// 外部端点装配：attachExternal 触发 _buildCdpLocked 真实建连+事件订阅。
class _Rig {
  late _FakeDevTools srv;
  late BrowserService svc;

  Future<_Rig> start() async {
    srv = _FakeDevTools();
    await srv.start();
    svc = BrowserService(policy: _AllowAllPolicy());
    await svc.attachExternal(endpoint: srv.httpUri.toString());
    // 预热：触发 _buildCdpLocked 挂事件订阅，pushEvent 才有活连接可达。
    await svc.evaluate('1');
    return this;
  }

  Future<void> stop() async {
    await svc.dispose();
    await srv.stop();
  }
}

Future<void> _waitFor(bool Function() cond, {int timeoutMs = 3000}) async {
  for (var i = 0; i < timeoutMs && !cond(); i += 20) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  test('A3-3：子会话 targetInfoChanged 同步 _sessionUrls，console 归因新 URL', () async {
    final rig = await _Rig().start();
    try {
      // 子会话 attach（flatten 信封）：登记初址 about:blank。
      rig.srv.pushEvent({
        'method': 'Target.attachedToTarget',
        'params': {
          'sessionId': 's9',
          'targetInfo': {'targetId': 'tt9', 'url': 'about:blank'},
        },
      });
      await _waitFor(() => rig.svc.hasSessionUrlForTest('s9'));
      expect(rig.svc.sessionUrlForTest('s9'), 'about:blank');
      // 子页导航：targetInfoChanged（子会话信封）此前只回填
      // _discoveredTargets，_sessionUrls 永远停在初址。
      rig.srv.pushEvent({
        'method': 'Target.targetInfoChanged',
        'sessionId': 's9',
        'params': {
          'targetInfo': {'targetId': 'tt9', 'url': 'https://child.test/inner'},
        },
      });
      await _waitFor(
        () => rig.svc.sessionUrlForTest('s9') == 'https://child.test/inner',
      );
      // 归因行为：子会话 console（无内嵌 url）按会话 URL 归因。
      rig.srv.pushEvent({
        'method': 'Console.messageAdded',
        'sessionId': 's9',
        'params': {
          'message': {'level': 'error', 'text': 'boom-in-child'},
        },
      });
      await _waitFor(
        () => rig.svc.console.entries.any(
          (e) => e.message.contains('boom-in-child'),
        ),
      );
      expect(
        rig.svc.console.entries
            .lastWhere((e) => e.message.contains('boom-in-child'))
            .message
            .contains('at https://child.test/inner'),
        isTrue,
        reason: '子页导航后 console 事件须归因新 URL（此前错挂 about:blank）',
      );
    } finally {
      await rig.stop();
    }
  });

  test('A3-3 对照：主会话（信封无 sessionId）targetInfoChanged 不写 _sessionUrls', () async {
    final rig = await _Rig().start();
    try {
      rig.srv.pushEvent({
        'method': 'Target.targetInfoChanged',
        'params': {
          'targetInfo': {'targetId': 't1', 'url': 'https://a.test/main'},
        },
      });
      await _waitFor(() => false, timeoutMs: 150);
      expect(rig.svc.hasSessionUrlForTest('t1'), isFalse);
    } finally {
      await rig.stop();
    }
  });

  test('B1：子目标 autoAttach 挂起后在 enable 批次 finally 放行', () async {
    final rig = await _Rig().start();
    try {
      rig.srv.pushEvent({
        'method': 'Target.attachedToTarget',
        'params': {
          'sessionId': 's8',
          'targetInfo': {'targetId': 'tt8', 'url': 'https://w.test/'},
        },
      });
      await _waitFor(
        () => rig.srv.sentTo('Runtime.runIfWaitingForDebugger', 's8'),
      );
      expect(
        rig.srv.sentTo('Runtime.runIfWaitingForDebugger', 's8'),
        isTrue,
        reason: 'waitForDebuggerOnStart 挂起的子目标必须被显式放行，否则页面假死',
      );
      final sessionMethods = rig.srv.sent
          .where((m) => m['sessionId'] == 's8')
          .map((m) => '${m['method']}')
          .toList();
      expect(sessionMethods, contains('Runtime.enable'));
      expect(
        sessionMethods.indexOf('Runtime.runIfWaitingForDebugger'),
        greaterThan(sessionMethods.indexOf('Runtime.enable')),
        reason: '放行必须在 enable 之后，避免采集域漏事件',
      );
      final src = File(
        'lib/browser/browser_service_cdp.dart',
      ).readAsStringSync();
      expect(src, contains("'waitForDebuggerOnStart': true"));
    } finally {
      await rig.stop();
    }
  });

  test('B2：Browser.downloadWillBegin 按 frameId 归因子会话当前页', () async {
    final rig = await _Rig().start();
    try {
      rig.srv.pushEvent({
        'method': 'Target.attachedToTarget',
        'params': {
          'sessionId': 's9',
          'frameId': 'f9',
          'targetInfo': {'targetId': 'tt9', 'url': 'about:blank'},
        },
      });
      await _waitFor(() => rig.svc.hasSessionUrlForTest('s9'));
      rig.srv.pushEvent({
        'method': 'Target.targetInfoChanged',
        'sessionId': 's9',
        'params': {
          'targetInfo': {'targetId': 'tt9', 'url': 'https://b.test/inner'},
        },
      });
      await _waitFor(
        () => rig.svc.sessionUrlForTest('s9') == 'https://b.test/inner',
      );
      rig.srv.pushEvent({
        'method': 'Browser.downloadWillBegin',
        'params': {
          'frameId': 'f9',
          'guid': 'g-b2',
          'url': 'https://cdn.test/file.zip',
          'suggestedFilename': 'file.zip',
        },
      });
      await _waitFor(
        () =>
            rig.svc.console.entries.any((e) => e.message.contains('file.zip')),
      );
      final entry = rig.svc.console.entries.lastWhere(
        (e) => e.message.contains('file.zip'),
      );
      expect(
        entry.url,
        'https://b.test/inner',
        reason: '下载事件无 sessionId，必须按 frameId 查子会话 URL，不能错挂主页面',
      );
      final src = File(
        'lib/browser/browser_service_cdp_handler.dart',
      ).readAsStringSync();
      expect(
        src,
        contains("params['frameId']"),
        reason: 'handler 须提取 download frameId',
      );
      final instanceSrc = File(
        'lib/browser/browser_service_instance.dart',
      ).readAsStringSync();
      expect(instanceSrc, contains('Browser.setDownloadBehavior'));
      expect(
        instanceSrc,
        isNot(contains("send('Page.setDownloadBehavior'")),
        reason: 'Page 版已 Deprecated，不得再作为下载行为入口',
      );
    } finally {
      await rig.stop();
    }
  });

  test('A3-4：openInNewTab 显式 attach 登记 _sessionUrls 且不重复 enable', () async {
    final rig = await _Rig().start();
    try {
      rig.srv.onMessage = (msg) {
        if (msg['method'] == 'Target.createTarget') {
          return {
            'id': msg['id'],
            'result': {'targetId': 't2'},
          };
        }
        if (msg['method'] == 'Target.attachToTarget') {
          return {
            'id': msg['id'],
            'result': {'sessionId': 'sid-2'},
          };
        }
        return {'id': msg['id'], 'result': const {}};
      };
      final id = await rig.svc.openInNewTab('https://b.test/page');
      expect(id, 't2');
      // 修复点：临时会话登记 URL（导航成功回填真址；生产 detach 事件会
      // 经 _onDetachedFromTarget 摘除）。
      expect(
        rig.svc.sessionUrlForTest('sid-2'),
        'https://b.test/page',
        reason: '显式 attach 后临时会话事件不再回退归因旧页',
      );
      // 导航经 flatten 子会话信封，用完即 detach。
      final nav = rig.srv.sent.firstWhere(
        (m) => m['method'] == 'Page.navigate',
      );
      expect(nav['sessionId'], 'sid-2');
      expect((nav['params'] as Map)['url'], 'https://b.test/page');
      expect(
        rig.srv.sent.where((m) => m['method'] == 'Target.detachFromTarget'),
        isNotEmpty,
      );
      // 不重复 enable：临时会话只 navigate 不 enable（读码确认：页面级
      // setAutoAttach 挂当前页 client，兄弟新 tab 不产生第二个会话）。
      expect(
        rig.srv.sentTo('Runtime.enable', 'sid-2'),
        isFalse,
        reason: '临时会话不得重复 enable',
      );
      expect(rig.srv.sentTo('Network.enable', 'sid-2'), isFalse);
    } finally {
      await rig.stop();
    }
  });
}
