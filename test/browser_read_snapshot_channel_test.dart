// C12 browser_read 快照通道 + 外接 attach + 重连环对账 + WS 帧有界回归
// C12：浏览器读页优先 DOMSnapshot.captureSnapshot 结构化有界文本，失败降级
//      outerHtml；工具层标注通道口径。
// C15：browser_attach 经 AgentBrowserTools 可达，回环/白名单校验生效
//      （本地回环端点放行，非回环非白名单明确拒绝且不探活）。
// C13：断线重连（复用进程）后先 Page.getFrameTree + Runtime.evaluate
//      (location.href) 对账再放行，URL 漂移即同步认知。
// C6：_wsFrames 有界（50 条上限）、纳入 clearPageBuffers 与复位清理清单；
//      nextCdpIdForTest id 超 0x7fffffff 抛错（不再静默 break）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_browser_tools.dart';
import 'package:my_ide/ai/agent_tool_schemas.dart';
import 'package:my_ide/ai/url_fetch_policy.dart';
import 'package:my_ide/browser/browser_service.dart';
import 'package:my_ide/browser/chrome_cdp.dart';
import 'package:my_ide/diagnostics/app_logger.dart';

class _AllowAllPolicy extends UrlFetchPolicy {
  @override
  Future<String?> rejectResolved(Uri uri) async => null;

  @override
  Future<List<InternetAddress>?> lookupChecked(String host) async => null;
}

/// 默认门禁策略：非回环主机一律拒（不含 allowlist）——attach 白名单校验用。
class _DenyExternalPolicy extends UrlFetchPolicy {
  @override
  Future<String?> rejectResolved(Uri uri) async {
    if (uri.host == '127.0.0.1' || uri.host == 'localhost') return null;
    return 'browser-test: 外部主机被拒';
  }
}

/// 本机回环 fake DevTools：/json/version + /json/list + ws 信令桩。
class _FakeDevTools {
  _FakeDevTools({this.snapshot = const {}, this.captureSnapshotFail = false});

  late HttpServer server;
  final List<WebSocket> _socks = [];
  final List<Map<String, dynamic>> sent = [];
  Map<String, dynamic> snapshot;
  bool captureSnapshotFail;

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
    Map<String, dynamic> ok() => {'id': msg['id'], 'result': const {}};
    switch (method) {
      case 'DOMSnapshot.captureSnapshot':
        if (captureSnapshotFail) {
          return {
            'id': msg['id'],
            'error': {'code': -32601, 'message': 'not supported'},
          };
        }
        return {'id': msg['id'], 'result': Map<String, dynamic>.from(snapshot)};
      case 'Runtime.evaluate':
        final expr = '${params['expression'] ?? ''}';
        // waitForSelector 轮询：可见即停。
        if (expr.contains('getBoundingClientRect')) {
          return _value(msg, 'yes');
        }
        // C13 对账：location.href 现值。
        if (expr.contains('location.href')) {
          return _value(msg, 'https://a.test/page');
        }
        // outerHtml 降级路径（含 probe 与正式读）。
        if (expr.contains('outerHTML')) {
          return _value(
            msg,
            '<html><body><h1>降级标题</h1><p>outerHtml 文本</p></body></html>',
          );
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
        return ok();
    }
  }

  Map<String, dynamic> _value(Map msg, Object? v) => {
    'id': msg['id'],
    'result': {
      'result': {'type': 'string', 'value': v},
    },
  };

  void pushEvent(Map<String, dynamic> event) {
    for (final s in List.of(_socks)) {
      try {
        s.add(jsonEncode(event));
      } catch (_) {}
    }
  }

  List<Map<String, dynamic>> allOf(String method) =>
      sent.where((m) => m['method'] == method).toList();

  int countOf(String method) => allOf(method).length;

  List<String> evaluateExprs() => allOf(
    'Runtime.evaluate',
  ).map((m) => '${(m['params'] as Map)['expression'] ?? ''}').toList();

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

/// C12 快照：html>body>div.item#i1（文本）+ span#other（空）+ p（文本）。
Map<String, dynamic> _readSnapshot() => {
  'domNodes': [
    {
      'nodeType': 9,
      'nodeName': '#document',
      'childNodeIndexes': [1],
    },
    {
      'nodeType': 1,
      'nodeName': 'HTML',
      'childNodeIndexes': [2],
    },
    {
      'nodeType': 1,
      'nodeName': 'BODY',
      'attributes': {'class': 'page'},
      'childNodeIndexes': [3, 5],
    },
    {
      'nodeType': 1,
      'nodeName': 'DIV',
      'attributes': {'class': 'item', 'id': 'i1'},
      'childNodeIndexes': [4],
    },
    {'nodeType': 3, 'nodeName': '#text', 'nodeValue': '标题行 内容'},
    {
      'nodeType': 1,
      'nodeName': 'SPAN',
      'attributes': {'id': 'other'},
    },
  ],
  'layoutTreeNodes': const [],
};

/// 假 CDP 事件源（LoadWaiter C6/C8 单测用）。
class _FakeEventSource implements LoadEventSource {
  final _ctrl =
      StreamController<Map<String, dynamic>>.broadcast(); // ignore: close_sinks
  void emit(String method, Map<String, dynamic> params) {
    _ctrl.add({'method': method, 'params': params});
  }

  @override
  Stream<Map<String, dynamic>> get events => _ctrl.stream;
}

void main() {
  group('C12 browser_read DOMSnapshot 快照通道', () {
    test('快照通道：结构化「path :: 文本」输出，outerHtml 仅作降级', () async {
      final srv = _FakeDevTools(snapshot: _readSnapshot());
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
        final r = await svc.readPageText();
        expect(r.snapshot, isTrue, reason: '快照可用必须走快照通道');
        expect(r.text, contains('html<body<div#i1 :: 标题行 内容'));
        expect(r.text.contains('…（已截断）'), isFalse);
        // 快照命中时不得触摸 outerHtml（省一次整页 evaluate）。
        expect(
          srv.evaluateExprs().where((e) => e.contains('outerHTML')),
          isEmpty,
        );
      } finally {
        await svc.dispose();
        await c?.close();
        await srv.stop();
      }
    });

    test('降级通道：captureSnapshot 失败回退 outerHtml 且口径可区分', () async {
      final srv = _FakeDevTools(captureSnapshotFail: true);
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
        final r = await svc.readPageText();
        expect(r.snapshot, isFalse, reason: '快照失败必须降级');
        expect(r.text, contains('降级标题'));
        expect(r.text, contains('outerHtml 文本'));
        expect(
          srv.evaluateExprs().where((e) => e.contains('outerHTML')),
          isNotEmpty,
          reason: '降级路径须真实走 outerHtml',
        );
      } finally {
        await svc.dispose();
        await c?.close();
        await srv.stop();
      }
    });

    test('工具层输出标注快照/降级通道且保持 untrusted 围栏', () async {
      final srv = _FakeDevTools(snapshot: _readSnapshot());
      await srv.start();
      final svc = BrowserService(policy: _AllowAllPolicy());
      CdpClient? c;
      AgentBrowserTools? tools;
      try {
        c = await CdpClient.connect(srv.httpUri);
        svc.attachCdpForTest(c);
        svc.handleMainNavEventForTest('Page.frameNavigated', {
          'frame': {'id': 'main', 'url': 'https://a.test/'},
        });
        await Future<void>.delayed(const Duration(milliseconds: 20));
        tools = AgentBrowserTools(service: svc);
        final res = await tools.execute('browser_read', {});
        expect(res.ok, isTrue);
        expect(res.untrusted, isTrue);
        expect(res.output, contains('DOMSnapshot 快照'));
        expect(res.output, contains('标题行 内容'));
      } finally {
        await tools?.dispose();
        await c?.close();
        await srv.stop();
      }
    });

    test('有界：快照 300 元素节点输出不超过 200 行', () async {
      // 良构树：document → html → body → 300×（div#i + 文本）。
      // 有文本的元素行 = body + 300 div = 301 行，须收敛到 200 行上限。
      final nodes = <Map<String, dynamic>>[
        {
          'nodeType': 9,
          'nodeName': '#document',
          'childNodeIndexes': [1],
        },
        {
          'nodeType': 1,
          'nodeName': 'HTML',
          'childNodeIndexes': [2],
        },
        {'nodeType': 1, 'nodeName': 'BODY', 'childNodeIndexes': const <int>[]},
      ];
      final bodyKids = <int>[];
      for (var i = 0; i < 300; i++) {
        final div = nodes.length;
        nodes.add({
          'nodeType': 1,
          'nodeName': 'DIV',
          'childNodeIndexes': [div + 1],
        });
        nodes.add({'nodeType': 3, 'nodeName': '#text', 'nodeValue': '行 $i'});
        bodyKids.add(div);
      }
      nodes[2]['childNodeIndexes'] = bodyKids;
      final snap = {'domNodes': nodes, 'layoutTreeNodes': const []};
      final lines = domSnapshotReadLinesForTest(snap);
      expect(lines, hasLength(200));
    });

    test('畸形快照（越界 childNodeIndexes）不抛错，降级由调用方处理', () {
      final nodes = <Map<String, dynamic>>[
        {
          'nodeType': 9,
          'nodeName': '#document',
          'childNodeIndexes': [1],
        },
        {
          'nodeType': 1,
          'nodeName': 'HTML',
          // 引用表外下标 5（列表只有 2 节点）——不得 RangeError。
          'childNodeIndexes': [1, 5],
        },
      ];
      final snap = {'domNodes': nodes, 'layoutTreeNodes': const []};
      expect(domSnapshotReadLinesForTest(snap), isA<List<String>>());
    });
  });

  group('C15 browser_attach 工具接入', () {
    test('schema 含 browser_attach（cdpEndpoint 必填）', () {
      final tools = AgentToolSchemas.base();
      final fn = tools.firstWhere(
        (t) => '${(t['function'] as Map)['name']}' == 'browser_attach',
      );
      final params = (fn['function'] as Map)['parameters'] as Map;
      expect((params['properties'] as Map).keys, contains('cdpEndpoint'));
      expect(params['required'], contains('cdpEndpoint'));
      expect((fn['function'] as Map)['description'], contains('回环'));
    });

    test('dispatch 可达：回环 fake 端点连接成功', () async {
      final srv = _FakeDevTools();
      await srv.start();
      final svc = BrowserService(policy: _DenyExternalPolicy());
      AgentBrowserTools? tools;
      try {
        tools = AgentBrowserTools(service: svc);
        final res = await tools.execute('browser_attach', {
          'cdpEndpoint': 'http://127.0.0.1:${srv.server.port}',
        });
        expect(res.ok, isTrue, reason: '回环端点必须可达');
        expect(res.output, contains('已连接外部浏览器'));
      } finally {
        await tools?.dispose();
        await srv.stop();
      }
    });

    test('白名单校验：非回环主机明确拒绝且不探活', () async {
      final svc = BrowserService(policy: _DenyExternalPolicy());
      AgentBrowserTools? tools;
      try {
        tools = AgentBrowserTools(service: svc);
        final res = await tools.execute('browser_attach', {
          'cdpEndpoint': 'https://evil.test:9222',
        });
        expect(res.ok, isFalse);
        expect(res.output, contains('非回环且不在白名单'));
      } finally {
        await tools?.dispose();
      }
    });

    test('参数校验：缺参/非法端点不进服务层', () async {
      final svc = BrowserService(policy: _DenyExternalPolicy());
      AgentBrowserTools? tools;
      try {
        tools = AgentBrowserTools(service: svc);
        expect((await tools.execute('browser_attach', {})).ok, isFalse);
        final bad = await tools.execute('browser_attach', {
          'cdpEndpoint': 'ftp://x',
        });
        expect(bad.ok, isFalse);
        expect(bad.output, contains('非法'));
      } finally {
        await tools?.dispose();
      }
    });
  });

  group('C13 重连后对账', () {
    test('复用进程重连：Page.getFrameTree + location.href 对账后放行', () async {
      final srv = _FakeDevTools();
      await srv.start();
      final svc = BrowserService(policy: _AllowAllPolicy());
      CdpClient? c1;
      CdpClient? c2;
      try {
        c1 = await CdpClient.connect(srv.httpUri);
        svc.attachCdpForTest(c1);
        svc.handleMainNavEventForTest('Page.frameNavigated', {
          'frame': {'id': 'main', 'url': 'https://a.test/'},
        });
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(svc.currentUrl, 'https://a.test/');

        // 断线重置 + 同端点重建（复用语义）：新连接上先对账再放行读操作。
        await svc.resetCdpForTest();
        c2 = await CdpClient.connect(srv.httpUri);
        await svc.reconcileReconnectedPageForTest(c2);
        expect(
          srv.countOf('Page.getFrameTree'),
          greaterThanOrEqualTo(1),
          reason: 'C13：对账须发 Page.getFrameTree',
        );
        expect(
          srv.evaluateExprs().any((e) => e.contains('location.href')),
          isTrue,
          reason: 'C13：对账须发 Runtime.evaluate(location.href)',
        );
        expect(svc.currentUrl, 'https://a.test/page');
      } finally {
        await svc.dispose();
        await c1?.close();
        await c2?.close();
        await srv.stop();
      }
    });

    test('对账纯逻辑：URL 漂移即同步 _currentUrl 并留 console 痕迹', () async {
      final srv = _FakeDevTools();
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
        // attachCdpForTest 不触发对账（非重连路径），此处经测试钩子直调
        // 对账助手验证收敛语义：location.href 现值与本地认知不一致即同步。
        await svc.reconcileReconnectedPageForTest(c);
        expect(svc.currentUrl, 'https://a.test/page');
        expect(
          svc.console.entries.any((e) => e.message.contains('重连后对账')),
          isTrue,
          reason: 'C13：漂移必须留痕',
        );
      } finally {
        await svc.dispose();
        await c?.close();
        await srv.stop();
      }
    });

    test('源码口径：_buildCdpLocked 复用会话分支挂对账调用', () async {
      final base = File('lib/browser/browser_service.dart');
      var src = await base.readAsString();
      final parts =
          base.parent
              .listSync()
              .whereType<File>()
              .where(
                (f) =>
                    f.uri.pathSegments.last.startsWith('browser_service_') &&
                    f.uri.pathSegments.last.endsWith('.dart'),
              )
              .toList()
            ..sort((a, b) => a.path.compareTo(b.path));
      for (final f in parts) {
        src += await f.readAsString();
      }
      expect(
        src.contains('await _reconcileReconnectedPage(client)'),
        isTrue,
        reason: 'C13：重连成功路径须先对账再放行',
      );
      // 第6轮-C2：换行无关——dart format 曾把该调用拆成多行（'location.href'
      // 与 cdpTimeout: 各占一行），单行字符串取样即失配。
      expect(
        RegExp(
          r"client\.evaluate\(\s*'location\.href',\s*cdpTimeout:",
        ).hasMatch(src),
        isTrue,
        reason:
            'C13：对账须含 Runtime.evaluate(location.href)（C3：短预算 '
            'cdpTimeout 显式传入，不吃默认 20s 占 ensure 30s 总阀）',
      );
      expect(
        src.contains("client.send(\n        'Page.getFrameTree'"),
        isTrue,
        reason: 'C13：对账须含 Page.getFrameTree',
      );
    });
  });

  group('C6 WS 帧有界与 id 上限', () {
    test('_wsFrames 50 条上限：第 51 个 wsId 淘汰最旧', () async {
      final srv = _FakeDevTools();
      await srv.start();
      final svc = BrowserService(policy: _AllowAllPolicy());
      CdpClient? c;
      try {
        c = await CdpClient.connect(srv.httpUri);
        svc.attachCdpForTest(c);
        // 灌 51 个长连接帧事件（无 closed）：表必须收敛到 50。
        for (var i = 0; i < 51; i++) {
          svc.webSocketEventForTest('Network.webSocketFrameReceived', {
            'requestId': 'ws-$i',
            'url': 'wss://a.test/$i',
            'response': {'payloadData': 'x'},
          });
        }
        expect(svc.wsFrameCountForTest, 50, reason: 'C6：上限 50');
        // closed 最旧 ws-0 已被淘汰：无汇总输出（不抛错即可）。
        svc.webSocketEventForTest('Network.webSocketClosed', {
          'requestId': 'ws-0',
        });
        expect(svc.wsFrameCountForTest, 50);
        // 最新 ws-50 仍在：closed 有汇总。
        svc.webSocketEventForTest('Network.webSocketClosed', {
          'requestId': 'ws-50',
        });
        expect(svc.wsFrameCountForTest, 49);
      } finally {
        await svc.dispose();
        await c?.close();
        await srv.stop();
      }
    });

    test('clearPageBuffers 清 WS 帧计数表', () async {
      final srv = _FakeDevTools();
      await srv.start();
      final svc = BrowserService(policy: _AllowAllPolicy());
      CdpClient? c;
      try {
        c = await CdpClient.connect(srv.httpUri);
        svc.attachCdpForTest(c);
        svc.webSocketEventForTest('Network.webSocketFrameReceived', {
          'requestId': 'ws-a',
          'url': 'wss://a.test/a',
          'response': {'payloadData': 'x'},
        });
        expect(svc.wsFrameCountForTest, 1);
        svc.clearPageBuffers();
        expect(svc.wsFrameCountForTest, 0, reason: 'C6：清缓冲同清 WS 帧表');
      } finally {
        await svc.dispose();
        await c?.close();
        await srv.stop();
      }
    });

    test('reset 清理清单纳入 _wsFrames', () async {
      final srv = _FakeDevTools();
      await srv.start();
      final svc = BrowserService(policy: _AllowAllPolicy());
      CdpClient? c;
      try {
        c = await CdpClient.connect(srv.httpUri);
        svc.attachCdpForTest(c);
        svc.webSocketEventForTest('Network.webSocketFrameReceived', {
          'requestId': 'ws-a',
          'url': 'wss://a.test/a',
          'response': {'payloadData': 'x'},
        });
        expect(svc.wsFrameCountForTest, 1);
        await svc.resetCdpForTest();
        expect(svc.wsFrameCountForTest, 0, reason: 'C6：reset 同清 WS 帧表');
      } finally {
        await svc.dispose();
        await c?.close();
        await srv.stop();
      }
    });

    test('复位路径跳过 _syncRouteInterception：不向 dying 连接补发 Fetch', () async {
      final srv = _FakeDevTools();
      await srv.start();
      final svc = BrowserService(policy: _AllowAllPolicy());
      CdpClient? c;
      try {
        c = await CdpClient.connect(srv.httpUri);
        svc.attachCdpForTest(c);
        // 注册路由规则：主会话开启一次全域 Fetch.enable。
        await svc.addRoute(
          BrowserRouteRule(id: 'r1', pattern: '*a.test*', action: 'abort'),
        );
        final enableBefore = srv.countOf('Fetch.enable');
        expect(
          enableBefore,
          greaterThanOrEqualTo(1),
          reason: '路由规则须开启拦截（前置条件）',
        );
        final disableBefore = srv.countOf('Fetch.disable');
        // 复位：clearBasicAuth(syncRoutes:false) 不得向 dying 会话补发
        // Fetch.enable/disable（无谓且与在途新 build 抢时序；重连后由
        // _buildCdpLocked 重建路由拦截，规则不丢）。
        await svc.resetCdpForTest();
        expect(srv.countOf('Fetch.enable'), enableBefore);
        expect(srv.countOf('Fetch.disable'), disableBefore);
      } finally {
        await svc.dispose();
        await c?.close();
        await srv.stop();
      }
    });

    test('选页多候选未指定身份：记漂移日志（C6 first 静默漂移）', () {
      AppLogger.instance.clearForTest();
      final list = <Map<String, dynamic>>[
        {
          'id': 'p1',
          'type': 'page',
          'url': 'https://a.test/',
          'webSocketDebuggerUrl': 'ws://127.0.0.1:1/p1',
        },
        {
          'id': 'p2',
          'type': 'page',
          'url': 'https://b.test/',
          'webSocketDebuggerUrl': 'ws://127.0.0.1:1/p2',
        },
      ];
      // 多候选且未指定 targetId/url：回退首个必须记一条 warn（候选数+
      // 所选 id/url），调用方可据此显式指定身份，不再静默漂移。
      final picked = CdpClient.selectPageTarget(list);
      expect(picked.page?['id'], 'p1');
      expect(
        AppLogger.instance.recent.any(
          (e) => e.level == 'W' && e.message.contains('漂移风险'),
        ),
        isTrue,
        reason: 'C6：多候选静默取首个必须记日志',
      );
      // 指定 targetId 精确命中是正常路径：不记漂移日志（无噪音）。
      AppLogger.instance.clearForTest();
      final hit = CdpClient.selectPageTarget(list, targetId: 'p2');
      expect(hit.page?['id'], 'p2');
      expect(
        AppLogger.instance.recent.any((e) => e.message.contains('漂移风险')),
        isFalse,
      );
      // 单候选无歧义：同样不记。
      AppLogger.instance.clearForTest();
      CdpClient.selectPageTarget([list.first]);
      expect(
        AppLogger.instance.recent.any((e) => e.message.contains('漂移风险')),
        isFalse,
      );
    });

    test('nextCdpIdForTest：id 超 0x7fffffff 抛错不静默断', () {
      expect(CdpClient.nextCdpIdForTest(0, {1, 2}), 3);
      expect(CdpClient.nextCdpIdForTest(5, {1}), 6);
      // 边界：0x7fffffff 本身是合法 id（32 位有符号上限），不抛。
      expect(CdpClient.nextCdpIdForTest(0x7ffffffe, {}), 0x7fffffff);
      // seq 已达上限：下一个候选即越界，必须抛错（此前 while 不进时
      // 静默返回 0x80000000，Chrome 不认该号命令恒悬挂）。
      expect(
        () => CdpClient.nextCdpIdForTest(0x7fffffff, {}),
        throwsStateError,
        reason: 'C6：候选项越界必须抛错',
      );
      // 跳过在途键后越界同样抛错（在途号耗尽路径）。
      expect(
        () => CdpClient.nextCdpIdForTest(0x7ffffffe, {0x7fffffff}),
        throwsStateError,
        reason: 'C6：跳过在途键越界必须抛错',
      );
    });
  });

  group('C8 主帧 responseReceived 收敛条件', () {
    test('load 早于主帧响应：等 Document 响应到达才收敛', () async {
      final src = _FakeEventSource();
      final w = LoadWaiter(src, timeout: const Duration(seconds: 5));
      // 302→SPA：load 先到、主帧 document 响应迟到。
      src.emit('Page.loadEventFired', {'frameId': 'f1'});
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(w.isDone, isFalse, reason: '主帧响应未到不得判加载完成');
      // 子资源响应不算主帧 document 响应。
      src.emit('Network.responseReceived', {'frameId': 'f1', 'type': 'Script'});
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(w.isDone, isFalse, reason: '非 Document 响应不满足前置条件');
      // 主帧 document 响应到达：立即收敛。
      src.emit('Network.responseReceived', {
        'frameId': 'f1',
        'type': 'Document',
      });
      expect(await w.future, isTrue);
      await w.cancel();
    });

    test('主帧响应始终不来（Network 域未开）：静默窗兜底不悬挂', () async {
      final src = _FakeEventSource();
      final w = LoadWaiter(src, timeout: const Duration(seconds: 5));
      src.emit('Page.loadEventFired', {'frameId': 'f1'});
      // 静默窗内不收敛，窗满按原 load 事件收敛（有界兜底）。
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(w.isDone, isFalse);
      expect(await w.future, isTrue, reason: 'C8：响应缺失不得悬挂，静默窗兜底');
      await w.cancel();
    });

    test('C2 同进程 iframe Document 先于 frameNavigated 登记：不提前收敛半成品', () async {
      final src = _FakeEventSource();
      final w = LoadWaiter(src, timeout: const Duration(seconds: 5));
      // iframe 的 Document 响应先到（此时 frameNavigated 尚未登记该子帧）。
      src.emit('Network.responseReceived', {
        'frameId': 'iframe-1',
        'type': 'Document',
      });
      // 主帧 load 到达：不得因未登记 iframe 的响应而被当主帧响应提前收敛。
      src.emit('Page.loadEventFired', {'frameId': 'main'});
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(w.isDone, isFalse,
          reason: 'C2：未知 frameId 的 Document 响应不得武装主帧门控');
      // iframe 之后才登记为子帧。
      src.emit('Page.frameNavigated', {
        'frame': {'id': 'iframe-1', 'parentId': 'main', 'url': 'https://f.test/'},
      });
      // 主帧真正的 Document 响应到达后才收敛。
      src.emit('Network.responseReceived', {
        'frameId': 'main',
        'type': 'Document',
      });
      expect(await w.future, isTrue);
      await w.cancel();
    });

    test('C2 无 frameId 归属的 Document 响应保持旧口径（about:blank/data:）', () async {
      final src = _FakeEventSource();
      final w = LoadWaiter(src, timeout: const Duration(seconds: 5));
      src.emit('Page.loadEventFired', {});
      src.emit('Network.responseReceived', {'type': 'Document'});
      expect(await w.future, isTrue, reason: 'C2：无归属响应不破坏无网络口径路径');
      await w.cancel();
    });

    test('约束代：非目标帧的 Document 响应不提前放行', () async {
      final src = _FakeEventSource();
      final w = LoadWaiter(
        src,
        timeout: const Duration(seconds: 5),
        frameId: 'main-frame',
      );
      src.emit('Page.loadEventFired', {'frameId': 'main-frame'});
      // iframe 的 document 响应对主帧等待器无效。
      src.emit('Network.responseReceived', {
        'frameId': 'child-frame',
        'type': 'Document',
      });
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(w.isDone, isFalse);
      src.emit('Network.responseReceived', {
        'frameId': 'main-frame',
        'type': 'Document',
      });
      expect(await w.future, isTrue);
      await w.cancel();
    });
  });

  group('B3 browser_read 起始 URL/half 归因', () {
    test('读取 await 前捕获 startUrl/startHalf，输出不用完成时新址（源码口径）', () {
      final src = File(
        'lib/ai/agent_browser_tools_read.dart',
      ).readAsStringSync();
      final readStart = src.indexOf('Future<AgentToolResult> _read(');
      final readEnd = src.indexOf('Future<AgentToolResult> _snapshot(');
      expect(readStart, greaterThanOrEqualTo(0));
      expect(readEnd, greaterThan(readStart));
      final seg = src.substring(readStart, readEnd);
      final readIdx = seg.indexOf('readPageText');
      expect(readIdx, greaterThan(0));
      expect(
        seg.indexOf('final startUrl = service.currentUrl;'),
        lessThan(readIdx),
        reason: 'URL 必须在 await readPageText 之前捕获，否则导航后错标新址',
      );
      expect(
        seg.indexOf("final startHalf = service.status()['half'] == true;"),
        lessThan(readIdx),
        reason: 'half 标记同样要在 await 前捕获',
      );
      expect(seg, contains("'browser_read:\$startUrl'"));
    });
  });
}
