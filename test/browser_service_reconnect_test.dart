// browser_service 连接复位与重连降级行为（C1/C5/C6）
// C1：reset 同步清 offline/timezone/locale/touchEnabled/performanceEnabled/
//     tracingEnabled 与 trace 缓冲——残留标记令 status 谎报离线、指标/trace
//     因陈旧 enable 标记跳过下发而失败。
// C5：_resetCdp 幂等闩——closeTarget(当前页) 主动 reset 与 targetDestroyed
//     事件驱动的 reset 双发时 _buildSeq 只递增一次。
// C6：重连降级（load 超时/导航抛错）置 _lastLoaded=false，status 报 half。
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/url_fetch_policy.dart';
import 'package:my_ide/browser/browser_service.dart';
import 'package:my_ide/browser/chrome_cdp.dart';

/// 假 CDP 响应策略：rejectResolved 恒放行（不触真实 DNS）。
class _AllowAllPolicy extends UrlFetchPolicy {
  @override
  Future<String?> rejectResolved(Uri uri) async => null;
}

/// 本机回环假 DevTools 端点：/json/version + /json/list 返回 [targets]，
/// ws 按 [onMessage] 回包，全部命令记录到 [sent] 供断言。
class _FakeDevTools {
  late HttpServer server;
  WebSocket? sock;
  Map<String, dynamic>? Function(Map<String, dynamic> msg) onMessage = (_) =>
      null;
  final List<Map<String, dynamic>> sent = [];
  // C5：/json/list 动态条目（page+worker 混合枚举用）。
  List<Map<String, dynamic>> targets = [
    {
      'id': 't1',
      'type': 'page',
      'url': 'https://a.test/',
      'webSocketDebuggerUrl': 'ws://127.0.0.1:0/devtools/page/t1',
    },
  ];

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    // CDP connect 走 /json/list 取 webSocketDebuggerUrl——targets 默认条目
    // 硬编码端口 0 会让 WebSocket.connect 打到 0 端口直接拒绝连接
    // （Connection refused）。bind 后回填真实端口。
    targets = [
      for (final t in targets)
        {
          ...t,
          'webSocketDebuggerUrl':
              '${t['webSocketDebuggerUrl']}'.replaceFirst(
            '127.0.0.1:0',
            '127.0.0.1:${server.port}',
          ),
        },
    ];
    server.listen((req) async {
      if (req.uri.path == '/json/version') {
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({
            'webSocketDebuggerUrl':
                'ws://127.0.0.1:${server.port}/devtools/page/t1',
          }),
        );
        await req.response.close();
        return;
      }
      if (req.uri.path == '/json/list') {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(targets));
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
          if (resp != null) ws.add(jsonEncode(resp));
        },
        onError: (_) {},
        onDone: () {},
      );
    });
  }

  Future<void> waitSock() async {
    for (var i = 0; i < 100 && sock == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  /// 服务端向活动连接注入 CDP 事件（模拟 tracingComplete 等异步后到事件）。
  void pushEvent(Map<String, dynamic> event) {
    final s = sock;
    if (s == null) return;
    try {
      s.add(jsonEncode(event));
    } catch (_) {}
  }

  Uri get httpUri => Uri.parse('http://127.0.0.1:${server.port}');

  int countOf(String method) => sent.where((m) => m['method'] == method).length;

  Map<String, dynamic>? firstOf(String method) {
    for (final m in sent) {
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

/// 读取 lib 源码：主文件与同名 `_` 前缀的 part 文件（库拆分后按整库断言）。
String _lib(String rel) {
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

void main() {
  group('C1 reset 清连接级模拟/采集状态', () {
    test('offline/trace 标记复位后 status 离线字段为假且 Performance.enable 重下发',
        () async {
      final srv = _FakeDevTools();
      srv.onMessage = (msg) {
        switch (msg['method']) {
          case 'Performance.getMetrics':
            return {
              'id': msg['id'],
              'result': {
                'metrics': [
                  {'name': 'Nodes', 'value': 12},
                ],
              },
            };
          case 'Tracing.start':
          case 'Tracing.end':
          case 'Network.emulateNetworkConditions':
          case 'Emulation.setTimezoneOverride':
          case 'Emulation.setLocaleOverride':
          case 'Emulation.setTouchEmulationEnabled':
            return {'id': msg['id'], 'result': const {}};
          default:
            return {'id': msg['id'], 'result': const {}};
        }
      };
      await srv.start();
      final svc = BrowserService(policy: _AllowAllPolicy());
      CdpClient? c;
      CdpClient? c2;
      try {
        c = await CdpClient.connect(srv.httpUri);
        svc.attachCdpForTest(c);
        // 置位各类连接级模拟/采集标记。
        await svc.setOffline(true);
        await svc.setTimezoneOverride('Asia/Shanghai');
        await svc.setLocaleOverride('zh-CN');
        await svc.setTouchEmulationEnabled(true);
        await svc.performanceMetrics();
        expect(svc.offline, isTrue);
        expect(svc.timezone, 'Asia/Shanghai');
        expect(svc.locale, 'zh-CN');
        expect(svc.touchEnabled, isTrue);
        expect(
          srv.countOf('Performance.enable'),
          1,
          reason: '首次指标查询下发一次 enable',
        );

        // 触发重连复位：_resetCdp 会关闭旧 client，残留标记仍须清掉。
        await svc.resetCdpForTest();
        expect(svc.offline, isFalse, reason: 'reset 后离线字段必须为假');
        expect(svc.timezone, isNull);
        expect(svc.locale, isNull);
        expect(svc.touchEnabled, isFalse);

        // 重连（新 client 重新 attach）：指标查询须重新下发 Performance.enable，
        // 不得因陈旧 _performanceEnabled 标记跳过导致取数失败。
        c2 = await CdpClient.connect(srv.httpUri);
        svc.attachCdpForTest(c2);
        final metrics = await svc.performanceMetrics();
        expect(metrics, isNotEmpty);
        expect(
          srv.countOf('Performance.enable'),
          2,
          reason: 'C1：陈旧 enable 标记被清后须重新下发',
        );

        // trace 采集同理：reset 后 traceStart 不得因陈旧 _tracingEnabled
        // 跳过 Tracing.start（直接产出空 trace）。
        await svc.traceStart();
        expect(srv.countOf('Tracing.start'), 1);
        final trace = jsonDecode(await svc.traceEnd()) as Map<String, dynamic>;
        expect(trace['traceEvents'], isA<List>());
      } finally {
        await svc.dispose();
        await c?.close();
        await c2?.close();
        await srv.stop();
      }
    });

    test('status 不残留 offline 类字段谎报（getter 复位口径）', () async {
      final svc = BrowserService();
      try {
        // 无连接时 status 基础字段仍稳定。
        final st = svc.status();
        expect(st['url'], '');
        expect(st['health'], 'blocked');
        await svc.resetCdpForTest();
        expect(svc.offline, isFalse);
        expect(svc.touchEnabled, isFalse);
      } finally {
        await svc.dispose();
      }
    });

    test('源码口径：reset 同一段复位六项模拟/采集标记与 trace 缓冲', () {
      final src = _lib('browser/browser_service.dart');
      final fn = src.indexOf('Future<void> _resetCdp(');
      expect(fn, greaterThanOrEqualTo(0));
      // 窗口 8000：reset inner 含连接级归因表/模拟/采集全量复位（B2 弹窗
      // 信封清理等项追加后总长越出原 6000 窗口尾部两项）。
      final body = src.substring(fn, fn + 8000);
      for (final field in const [
        '_offline = false',
        '_timezone = null',
        '_locale = null',
        '_touchEnabled = false',
        '_performanceEnabled = false',
        '_tracingEnabled = false',
        '_traceEvents.clear()',
        '_tracingBytes = 0',
      ]) {
        expect(
          body.contains(field),
          isTrue,
          reason: 'C1：reset 须复位 $field',
        );
      }
    });
  });

  group('C5 reset 幂等闩', () {
    test('并发双 reset：_buildSeq 仅 +1（closeTarget 与事件驱动双发收敛）',
        () async {
      final srv = _FakeDevTools();
      srv.onMessage = (msg) => {'id': msg['id'], 'result': const {}};
      await srv.start();
      final svc = BrowserService(policy: _AllowAllPolicy());
      CdpClient? c;
      try {
        c = await CdpClient.connect(srv.httpUri);
        svc.attachCdpForTest(c);
        final before = svc.buildSeqForTest;
        // 同 tick 双发：模拟 closeTarget(当前页) 主动 reset 与
        // targetDestroyed 事件分支 unawaited reset 交错。
        final a = svc.resetCdpForTest();
        final b = svc.resetCdpForTest();
        await Future.wait([a, b]);
        expect(
          svc.buildSeqForTest,
          before + 1,
          reason: 'C5：并发/事件驱动的双 reset 只做一次',
        );
        // 闩释放后可再次正常复位。
        await svc.resetCdpForTest();
        expect(svc.buildSeqForTest, before + 2);
      } finally {
        await svc.dispose();
        await c?.close();
        await srv.stop();
      }
    });
  });

  group('C6 重连降级置半成品', () {
    test('降级标记后 status 为 half 而非 ready', () async {
      // R1-C6 回归配套：原实现裸 open('https://example.com/') 依赖
      // "无可用通道快速失败"，本机恰有带调试端口的 Chrome 时会真连
      // 真导航（15s 超时/依赖外网）。改用本文件 _FakeDevTools 打通
      // CDP 通道（commit 档收到伪造 frameNavigated 即收敛），密闭化。
      final srv = _FakeDevTools();
      srv.onMessage = (msg) {
        if (msg['method'] == 'Page.navigate') {
          Future<void>(() {
            try {
              srv.sock?.add(
                jsonEncode({
                  'method': 'Page.frameNavigated',
                  'params': {
                    'frame': {'id': 'main', 'url': 'https://example.com/'},
                  },
                }),
              );
            } catch (_) {}
          });
          return {
            'id': msg['id'],
            'result': {'frameId': 'main', 'loaderId': 'L1'},
          };
        }
        return {'id': msg['id'], 'result': const {}};
      };
      await srv.start();
      final svc = BrowserService(policy: _AllowAllPolicy());
      CdpClient? c;
      try {
        c = await CdpClient.connect(srv.httpUri);
        svc.attachCdpForTest(c);
        final via = await svc.open(
          'https://example.com/',
          waitUntil: 'commit',
        );
        expect(via, 'cdp');
        // 慢加载页重连失败：走降级标记（与 _buildCdpLocked 两分支同一 helper）。
        svc.markReconnectDegradedForTest('重连后 load 超时，已降级为半成品');
        final st = svc.status();
        expect(st['loaded'], isFalse, reason: '降级即半成品');
        expect(st['half'], isTrue, reason: 'status 必须报 half');
        expect(
          st['health'],
          'degraded',
          reason: '半成品不得谎报 ready',
        );
        // console 留降级线索。
        expect(
          svc.console.entries.any((e) => e.message.contains('降级')),
          isTrue,
        );
      } finally {
        await svc.dispose();
        await c?.close();
        await srv.stop();
      }
    });

    test('源码口径：_buildCdpLocked 两个降级分支均置 _lastLoaded=false', () {
      final src = _lib('browser/browser_service.dart');
      final fn = src.indexOf('Future<void> _buildCdpLocked(');
      expect(fn, greaterThanOrEqualTo(0));
      final body = src.substring(fn);
      // 重连导航经 _runReconnectNav 闭包执行（与 ensure 30s 预算解耦，
      // 异步挂载），降级标记收敛在闭包内。
      final okBranch = body.indexOf('_runReconnectNav(client, _currentUrl)');
      expect(okBranch, greaterThanOrEqualTo(0));
      final navIdx = src.indexOf('Future<bool> _runReconnectNav(');
      expect(navIdx, greaterThan(fn));
      expect(
        src.substring(navIdx).contains('client.navigateAndWait(url'),
        isTrue,
        reason: '重连导航闭包仍走 navigateAndWait 等 load',
      );
      // load 超时分支与 catch 分支都必须走降级标记（helper 内置 _lastLoaded=false）。
      expect(
        body.contains('_markReconnectDegraded('),
        isTrue,
        reason: 'C6：降级分支须统一标记',
      );
      // helper 自身必须同时收敛 via 与 loaded。
      final helperIdx = src.indexOf('void _markReconnectDegraded(');
      expect(helperIdx, greaterThanOrEqualTo(0));
      final helper = src.substring(helperIdx, helperIdx + 400);
      expect(helper.contains('_lastLoaded = false'), isTrue);
      expect(helper.contains("_lastVia = 'none'"), isTrue);
    });
  });

  group('C1 trace 流路径句柄后到', () {
    test('tracingComplete 在 Tracing.end 之后到达：流数据不判丢', () async {
      // 复现：纯流模式（无 dataCollected 累积）下 traceEnd 先把
      // _traceStreamHandleReady 置 null 再发 Tracing.end，真实 Chrome 的
      // tracingComplete 必然后到，handler 侧找不到等待者——恒 2s 超时
      // 判 streamLost，流路径数据全丢。
      final srv = _FakeDevTools();
      srv.onMessage = (msg) {
        if (msg['method'] == 'IO.read') {
          final traceJson = jsonEncode({
            'traceEvents': [
              {'name': 'RunTask', 'ph': 'X', 'ts': 100, 'dur': 50},
              {'name': 'v8.compile', 'ph': 'B', 'ts': 160},
            ],
          });
          return {
            'id': msg['id'],
            'result': {
              'data': base64Encode(utf8.encode(traceJson)),
              'eof': true,
            },
          };
        }
        return {'id': msg['id'], 'result': const {}};
      };
      await srv.start();
      final svc = BrowserService(policy: _AllowAllPolicy());
      CdpClient? c;
      try {
        c = await CdpClient.connect(srv.httpUri);
        svc.attachCdpForTest(c);
        await svc.traceStart();
        expect(srv.countOf('Tracing.start'), 1, reason: '流式起采须真实下发');

        // traceEnd 发起但不 await：等 Tracing.end 落地后再让事件后到
        // （真实 Chrome 的时序；钩子与 Tracing.tracingComplete 事件分支同源）。
        final fut = svc.traceEnd();
        for (var i = 0; i < 200 && srv.countOf('Tracing.end') == 0; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(srv.countOf('Tracing.end'), 1, reason: '须先停采');
        svc.tracingCompleteForTest({'stream': 'h-stream-1'});

        final out = await fut;
        final parsed = jsonDecode(out) as Map<String, dynamic>;
        expect(
          parsed['metadata'],
          isNull,
          reason: 'C1：句柄后到也必须收到流数据，不得标 streamLost',
        );
        // 流路径返回的是 trace 原文（IO 流分块拼接的 JSON）。
        final events = parsed['traceEvents'] as List;
        expect(events, hasLength(2), reason: 'C1：流路径 traceEvents 必须非空');
        expect(events.first['name'], 'RunTask');
        // 读到 eof 后必须 close 句柄（IO 流不泄漏）。
        final read = srv.firstOf('IO.read');
        expect(read, isNotNull);
        expect((read!['params'] as Map)['handle'], 'h-stream-1');
        final close = srv.firstOf('IO.close');
        expect(close, isNotNull, reason: '读完必须 IO.close 释放句柄');
        expect((close!['params'] as Map)['handle'], 'h-stream-1');
      } finally {
        await svc.dispose();
        await c?.close();
        await srv.stop();
      }
    });

    test('句柄确实未到达时仍标 streamLost（2s 窗语义不变）', () async {
      final srv = _FakeDevTools();
      srv.onMessage = (msg) => {'id': msg['id'], 'result': const {}};
      await srv.start();
      final svc = BrowserService(policy: _AllowAllPolicy());
      CdpClient? c;
      try {
        c = await CdpClient.connect(srv.httpUri);
        svc.attachCdpForTest(c);
        await svc.traceStart();
        final out = await svc.traceEnd();
        final parsed = jsonDecode(out) as Map<String, dynamic>;
        expect(parsed['traceEvents'], isEmpty);
        final meta = parsed['metadata'] as Map<String, dynamic>?;
        expect(meta, isNotNull);
        expect(meta!['streamLost'], isTrue, reason: '超时窗语义不变');
      } finally {
        await svc.dispose();
        await c?.close();
        await srv.stop();
      }
    });

    test('源码口径：tracingComplete 分支带 _tracingStreaming 门控', () {
      final src = _lib('browser/browser_service.dart');
      final fn = src.indexOf("method == 'Tracing.tracingComplete'");
      expect(fn, greaterThanOrEqualTo(0));
      final seg = src.substring(fn, fn + 700);
      expect(
        seg.contains('if (_traceStreaming)'),
        isTrue,
        reason: 'C1：非采集期的迟到 tracingComplete 不得结算等待者',
      );
      // traceEnd 字段保留到 inner 收流完成后才清（B4 拆 wrapper+inner 后，
      // 位置比较失效——wrapper 的 finally 文本在先、运行期在 inner 返回后
      // 才执行；改断言 wrapper/inner 结构与 finally 收敛语义）。
      final endFn = src.indexOf('Future<String> traceEnd(');
      expect(endFn, greaterThanOrEqualTo(0));
      final wrapper = src.substring(endFn, endFn + 900);
      expect(wrapper.contains('return await _traceEndInner();'), isTrue,
          reason: 'C1：wrapper 须委托 inner 收流（连接引用在 inner 内固定）');
      expect(wrapper.contains('finally {'), isTrue);
      expect(wrapper.contains('_traceStreamHandleReady = null;'), isTrue,
          reason: 'C1：finally 收敛流式等待字段');
      final innerFn = src.indexOf('Future<String> _traceEndInner(');
      expect(innerFn, greaterThan(endFn));
      final inner = src.substring(innerFn, innerFn + 6000);
      expect(inner.contains("send('Tracing.end'"), isTrue,
          reason: 'C1：Tracing.end 发送点在 inner（字段保留至其返回后由 finally 清）');
    });
  });

  group('C 批次回归：崩溃世代/typeFilter/不可寻址文案/via 与 PDF 口径', () {
    test('C1：崩溃复位续体世代校验——disposeChrome 前校验 _chrome 仍是崩溃会话',
        () async {
      // 行为：进程退出即 console 通知 + 清发现缓存（既有语义不回归）；
      // 源码口径断言异步复位续体在 _disposeChrome 前按
      // identical(_chrome, crashed) 世代校验——防 reset 期间并发认领
      // launch 的新 Chrome 被旧续体误杀（新 _cdp 仍可用）。
      final svc = BrowserService();
      try {
        svc.registerDiscoveredTargetForTest('t9', 'https://x.test/');
        svc.notifyChromeExitedForTest();
        expect(
          svc.console.entries.any((e) => e.message.contains('Chrome 进程已退出')),
          isTrue,
        );
        expect(
          svc.discoveredTargetsForTest().containsKey('t9'),
          isFalse,
          reason: '进程退出清发现缓存（D9 语义不回归）',
        );
        // 复位续体异步完成，不抛未处理错误。
        await Future<void>.delayed(const Duration(milliseconds: 30));
        final src = _lib('browser/browser_service_cdp_reconnect.dart');
        final idx = src.indexOf('void _onChromeExited(');
        expect(idx, greaterThanOrEqualTo(0));
        final body = src.substring(idx);
        final crashedIdx = body.indexOf('final crashed = session ?? _chrome;');
        expect(crashedIdx, greaterThanOrEqualTo(0),
            reason: 'C1：崩溃会话快照须在异步复位前捕获');
        final guardIdx = body.indexOf('identical(_chrome, crashed)', crashedIdx);
        final disposeIdx = body.indexOf('await _disposeChrome();', crashedIdx);
        expect(guardIdx, greaterThanOrEqualTo(0));
        expect(disposeIdx, greaterThan(guardIdx),
            reason: 'C1：世代校验须先于 disposeChrome 执行');
      } finally {
        await svc.dispose();
      }
    });

    test('C5：listTargets type=worker 查询不混入发现缓存的 page 条目',
        () async {
      final srv = _FakeDevTools();
      srv.targets = [
        {
          'id': 't1',
          'type': 'page',
          'url': 'https://a.test/',
          'webSocketDebuggerUrl': 'ws://127.0.0.1:0/devtools/page/t1',
        },
        {
          'id': 'w1',
          'type': 'worker',
          'url': 'https://worker.test/x.js',
          'webSocketDebuggerUrl': 'ws://127.0.0.1:0/devtools/worker/w1',
        },
      ];
      srv.onMessage = (msg) => {'id': msg['id'], 'result': const {}};
      await srv.start();
      final svc = BrowserService(policy: _AllowAllPolicy());
      try {
        await svc.attachExternal(endpoint: srv.httpUri.toString());
        svc.registerDiscoveredTargetForTest('tcache', 'https://cache.test/');
        final workers = await svc.listTargets(typeFilter: 'worker');
        expect(
          workers.map((t) => t['id']),
          ['w1'],
          reason: 'C5：type=worker 查询不得混入发现缓存的 page 条目',
        );
        // 默认（page 语义）查询仍合并发现缓存。
        final all = await svc.listTargets();
        expect(all.map((t) => t['id']), containsAll(['t1', 'tcache']));
      } finally {
        await svc.dispose();
        await srv.stop();
      }
    });

    test('C13：查不到的 contextId 报"不可寻址"（区分跨进程上下文）', () async {
      final srv = _FakeDevTools();
      srv.onMessage = (msg) => {'id': msg['id'], 'result': const {}};
      await srv.start();
      final svc = BrowserService(policy: _AllowAllPolicy());
      final c = await CdpClient.connect(srv.httpUri);
      svc.attachCdpForTest(c);
      try {
        await expectLater(
          svc.evaluate('1', contextId: 424242),
          throwsA(
            isA<StateError>()
                .having((e) => '$e', 'message', contains('不可寻址'))
                .having((e) => '$e', 'reason', contains('主会话')),
          ),
        );
      } finally {
        await svc.dispose();
        await c.close();
        await srv.stop();
      }
    });

    test('C10：reload CDP 分支成功同步 _lastVia=cdp（不残留 embedded）', () {
      final src = _lib('browser/browser_service_navigation.dart');
      final idx = src.indexOf('Future<bool> reload(');
      expect(idx, greaterThanOrEqualTo(0));
      final body = src.substring(idx, idx + 9000);
      final cdpIdx = body.indexOf('reloadAndWait(loaderId:');
      expect(cdpIdx, greaterThanOrEqualTo(0));
      final tail = body.substring(cdpIdx);
      final viaIdx = tail.indexOf("_lastVia = 'cdp'");
      expect(viaIdx, greaterThanOrEqualTo(0),
          reason: 'C10：CDP 分支须同步 via=cdp');
      final okGuard = tail.indexOf('if (ok) _lastVia');
      expect(okGuard, greaterThanOrEqualTo(0),
          reason: 'C10：成功（ok）才收敛 via，失败保留回滚语义');
      final clearIdx = tail.indexOf('if (ok) clearPageBuffers()');
      expect(clearIdx, greaterThan(viaIdx));
    });

    test('C14：printToPDF 超时/传输错直接抛，回落仅限不支持类错误', () {
      final src = _lib('browser/browser_service.dart');
      final idx = src.indexOf('Future<String> printToPdf(');
      expect(idx, greaterThanOrEqualTo(0));
      final body = src.substring(idx, idx + 6000);
      final catchIdx = body.indexOf('} catch (e) {', body.indexOf('transferMode'));
      expect(catchIdx, greaterThanOrEqualTo(0));
      final seg = body.substring(catchIdx, catchIdx + 900);
      expect(
        seg.contains('rethrow'),
        isTrue,
        reason: 'C14：超时/传输错路径必须直接抛（不二次生成整份 PDF）',
      );
      expect(
        seg.contains('TimeoutException'),
        isTrue,
        reason: 'C14：超时须显式区分于"方法/参数不支持"',
      );
      expect(
        seg.contains('unsupported'),
        isTrue,
        reason: 'C14：仅不支持类错误回落 base64 口径',
      );
    });
  });
}
