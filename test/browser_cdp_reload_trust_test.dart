// 自研 CDP 导航等待缺陷回归：reload 占位信任判定（C1）、DCL 降级守卫口径
// （C6）、断连错误单源匹配（C14）。
// 全部走本机回环 fake DevTools / _FakeCdp 事件桩，不启动真实 Chrome。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/browser/chrome_cdp.dart';

/// 读取 lib 源码：主文件与同名 `_` 前缀的 part 文件（库拆分后按整库断言）。
Future<String> readLibSource(String relPath) async {
  final base = File('lib/$relPath');
  var out = await base.readAsString();
  final stem = relPath.split('/').last.replaceAll('.dart', '');
  final parts = base.parent
      .listSync()
      .whereType<File>()
      .where((f) {
        final name = f.uri.pathSegments.last;
        return name.startsWith('${stem}_') && name.endsWith('.dart');
      })
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  for (final f in parts) {
    out += await f.readAsString();
  }
  return out;
}

class _FakeCdp implements LoadEventSource {
  final _ctrl = StreamController<Map<String, dynamic>>.broadcast();

  void emit(String method, Map<String, dynamic> params) {
    _ctrl.add({'method': method, 'params': params});
  }

  @override
  Stream<Map<String, dynamic>> get events => _ctrl.stream;
}

/// 本机回环假 DevTools：/json/list + ws 按 [onMessage] 回包；
/// [pushEvent] 可向活动连接注入 CDP 事件。
class _FakeDevTools {
  late HttpServer server;
  WebSocket? sock;
  final List<Map<String, dynamic>> sent = [];
  Map<String, dynamic>? Function(Map<String, dynamic> msg) onMessage = (_) =>
      null;

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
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

  void pushEvent(Map<String, dynamic> event) {
    final s = sock;
    if (s == null) return;
    try {
      s.add(jsonEncode(event));
    } catch (_) {}
  }

  int countOf(String method) =>
      sent.where((m) => m['method'] == method).length;

  Uri get httpUri => Uri.parse('http://127.0.0.1:${server.port}');

  Future<void> stop() async {
    try {
      await sock?.close();
    } catch (_) {}
    await server.close(force: true);
  }
}

void main() {
  group('C1 reload 占位信任判定', () {
    test('纯函数：旧代 loaderId/无归属信息不采信，新代采信', () async {
      // 旧页在途 lifecycle load（loaderId=旧代）：不采信。
      final c1 = _FakeCdp();
      final w1 = LoadWaiter(c1, timeout: const Duration(seconds: 5));
      c1.emit('Page.lifecycleEvent', {
        'name': 'load',
        'frameId': 'main',
        'loaderId': 'L-old',
      });
      expect(await w1.future, isTrue);
      expect(CdpClient.reloadFinishTrustedForTest(w1, 'L-old'), isFalse,
          reason: 'finishEvent loaderId 等于旧代=旧页在途 load');
      expect(CdpClient.reloadFinishTrustedForTest(w1, 'L-prev'), isTrue,
          reason: 'loaderId 已换代=新页收敛');
      // 新代 frameNavigated（带新 loaderId）：采信。
      final c2 = _FakeCdp();
      final w2 = LoadWaiter(c2, timeout: const Duration(seconds: 5));
      c2.emit('Page.frameNavigated', {
        'frame': {'id': 'main', 'loaderId': 'L-new', 'url': 'https://a.test/'},
      });
      expect(await w2.future, isTrue);
      expect(CdpClient.reloadFinishTrustedForTest(w2, 'L-old'), isTrue);
      // 裸 loadEventFired（无归属信息）且旧代已知：不采信（严格口径）。
      final c3 = _FakeCdp();
      final w3 = LoadWaiter(c3, timeout: const Duration(seconds: 5));
      c3.emit('Page.loadEventFired', {'timestamp': 1});
      expect(await w3.future, isTrue);
      expect(CdpClient.reloadFinishTrustedForTest(w3, 'L-old'), isFalse);
      // 旧代未知（建连后未见主帧 frameNavigated）：保持旧行为采信。
      expect(CdpClient.reloadFinishTrustedForTest(w3, ''), isTrue);
      // 超时收敛（无 finishEvent）：不采信。
      final c4 = _FakeCdp();
      final w4 = LoadWaiter(c4, timeout: const Duration(milliseconds: 30));
      expect(await w4.future, isFalse);
      expect(CdpClient.reloadFinishTrustedForTest(w4, ''), isFalse);
    });

    test('行为：旧页在途 load 先到不得误判已刷新（新代 load 未到应等满超时）',
        () async {
      // 复现：navigate A 后 A 的 load 未落即 reload——A 的 lifecycle load
      // 先到，此前无信任判定即误判已刷新（调用方随即清当页缓冲丢证据）。
      final srv = _FakeDevTools();
      srv.onMessage = (msg) {
        if (msg['method'] == 'Page.reload') {
          // reload 发起窗口内旧页在途 load 先到（旧代 loaderId）。
          srv.pushEvent({
            'method': 'Page.lifecycleEvent',
            'params': {'name': 'load', 'frameId': 'main', 'loaderId': 'L-old'},
          });
        }
        return {'id': msg['id'], 'result': const {}};
      };
      await srv.start();
      final c = await CdpClient.connect(srv.httpUri);
      // 生产路径 BrowserService 建连必启用 lifecycle/Network 订阅
      //（enableLogAndNetwork）；裸 CdpClient 不启用时等待器走降级窗口径
      //（R1-15），与本用例验证的信任判定路径不同，须对齐生产启用。
      await c.enableLogAndNetwork();
      addTearDown(() async {
        await c.close();
        await srv.stop();
      });
      // 预置旧代 loaderId（真实路径由主帧 frameNavigated 登记）。
      srv.pushEvent({
        'method': 'Page.frameNavigated',
        'params': {
          'frame': {'id': 'main', 'loaderId': 'L-old', 'url': 'https://a.test/'},
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 30));
      final sw = Stopwatch()..start();
      final ok = await c.reloadAndWait(timeout: const Duration(milliseconds: 900));
      sw.stop();
      expect(ok, isFalse,
          reason: '旧代 load 不采信，新代 load 未到须如实报超时');
      expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(500),
          reason: '不得在旧页 load 到达时（~200ms 静默窗）提前返回');
      expect(srv.countOf('Page.reload'), 1);
    });

    test('行为：新代导航到达即采信收敛，不因信任判定白等满超时', () async {
      final srv = _FakeDevTools();
      srv.onMessage = (msg) {
        if (msg['method'] == 'Page.reload') {
          // 先旧页在途 load（不采信），随后 reload 新代 frameNavigated。
          srv.pushEvent({
            'method': 'Page.lifecycleEvent',
            'params': {'name': 'load', 'frameId': 'main', 'loaderId': 'L-old'},
          });
          Future<void>.delayed(const Duration(milliseconds: 100)).then((_) {
            srv.pushEvent({
              'method': 'Page.frameNavigated',
              'params': {
                'frame': {
                  'id': 'main',
                  'loaderId': 'L-new',
                  'url': 'https://a.test/',
                },
              },
            });
          });
        }
        return {'id': msg['id'], 'result': const {}};
      };
      await srv.start();
      final c = await CdpClient.connect(srv.httpUri);
      // 同上：对齐生产订阅启用（否则等待器走 R1-15 降级窗口径）。
      await c.enableLogAndNetwork();
      addTearDown(() async {
        await c.close();
        await srv.stop();
      });
      srv.pushEvent({
        'method': 'Page.frameNavigated',
        'params': {
          'frame': {'id': 'main', 'loaderId': 'L-old', 'url': 'https://a.test/'},
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 30));
      final sw = Stopwatch()..start();
      final ok = await c.reloadAndWait(timeout: const Duration(seconds: 3));
      sw.stop();
      expect(ok, isTrue, reason: '新代收敛必须采信（换代续等不得吞掉收敛）');
      expect(sw.elapsedMilliseconds, lessThan(2500),
          reason: '新代到达即收敛，不等满超时');
      expect(srv.countOf('Page.reload'), 1);
    });
  });

  group('C6 DCL 降级守卫口径', () {
    test('navigateAndWait 仅 DCL 档显式置降级，load/commit 档走工厂默认', () async {
      // 复现：显式 degradeToDomContent: dclStage 覆盖工厂默认
      // `?? !lifecycleOk`——lifecycle 订阅失败且 waitUntil=load 时 SPA 导航
      // 等满超时。修后仅 dclStage=true 显式置 true，其余传 null 走守卫。
      final src = await readLibSource('browser/chrome_cdp.dart');
      expect(
        src.contains('degradeToDomContent: dclStage ? true : null'),
        isTrue,
        reason: '占位与精确代两处均须走条件化传参',
      );
      expect(src.contains('degradeToDomContent: dclStage,'), isFalse,
          reason: '无条件覆盖守卫的旧写法须移除');
      // loadWaiter 工厂默认保持 lifecycleOk 守卫。
      final endpoint = await _fakeEndpoint();
      final c = await CdpClient.connect(endpoint.uri);
      addTearDown(() async {
        await c.close();
        await endpoint.server.close(force: true);
      });
      // 未 enableLogAndNetwork → lifecycleOk=false：工厂默认降级窗生效。
      final w = c.loadWaiter(timeout: const Duration(seconds: 5));
      expect(w.degradeToDomContent, isTrue,
          reason: 'lifecycleOk=false 时默认降级窗不得被覆盖丢失');
    });
  });

  group('C2 navigate 占位信任判定：非 commit 档不采信提交期 frameNavigated', () {
    test('load 档占位被 frameNavigated 收敛：提交期证据不判可信', () async {
      // 复现：同进程/缓存快速导航时 Page.frameNavigated 先于 navigate 响应
      // 被处理（R2-B1 主帧导航门收敛占位），旧 placeholderTrusted 仅按
      // loaderId 相同判信任——提交期 frameNavigated 的 frame.loaderId 与
      // 响应一致即被误信，waitUntil=load 提前返回读半文档。现非 commit 档
      // 且非 DCL 降级档只认 load/DCL 类 finish 事件（与精确代口径对齐）。
      final cdp = _FakeCdp();
      final placeholder = LoadWaiter(cdp, timeout: const Duration(seconds: 5));
      cdp.emit('Page.frameNavigated', {
        'frame': {'id': 'f1', 'loaderId': 'L-new'},
      });
      expect(await placeholder.future, isTrue,
          reason: '前置：占位确实被主帧 frameNavigated 收敛');
      expect(
        CdpClient.placeholderTrustedForTest(placeholder, 'L-new', 'f1'),
        isFalse,
        reason: '提交期 frameNavigated 是 commit 证据，load 档不得采信',
      );
    });

    test('commit 档占位被 frameNavigated 收敛：commit 语义照常采信', () async {
      final cdp = _FakeCdp();
      final placeholder = LoadWaiter(
        cdp,
        timeout: const Duration(seconds: 5),
        commitOnly: true,
      );
      cdp.emit('Page.frameNavigated', {
        'frame': {'id': 'f1', 'loaderId': 'L-new'},
      });
      expect(await placeholder.future, isTrue);
      expect(
        CdpClient.placeholderTrustedForTest(placeholder, 'L-new', 'f1'),
        isTrue,
        reason: 'commit 档本就以 commit 证据收敛，不受影响',
      );
    });
  });

  group('C14 断连错误单源匹配', () {
    test('两种断连形态均命中，业务错误不误判', () {
      expect(CdpClient.isTransportClosedError(StateError('CDP 已关闭')), isTrue);
      expect(
        CdpClient.isTransportClosedError(StateError('CDP 发送失败：Socket closed')),
        isTrue,
        reason: 'socket.add 抛错形态此前被漏，waitForSelector 空轮询至超时',
      );
      expect(CdpClient.isTransportClosedError(StateError('页面 JS 异常')), isFalse);
      expect(CdpClient.isTransportClosedError(TimeoutException('t')), isFalse);
    });

    test('waitForSelector 断连早退接线（源码口径）', () async {
      final src = await readLibSource('browser/chrome_cdp.dart');
      expect(src.contains('isTransportClosedError(e)'), isTrue,
          reason: 'waitForSelector catch 须走单源判定');
      // 旧的手写单形态匹配（仅认"CDP 已关闭"）须移除。
      expect(src.contains("'CDP 已关闭')) return false;"), isFalse);
    });
  });
}

Future<({Uri uri, HttpServer server})> _fakeEndpoint() async {
  final server = await HttpServer.bind('127.0.0.1', 0);
  unawaited(() async {
    try {
      await for (final req in server) {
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
        } else if (req.uri.path == '/json/version') {
          req.response.headers.contentType = ContentType.json;
          req.response.write(
            jsonEncode({
              'webSocketDebuggerUrl':
                  'ws://127.0.0.1:${server.port}/devtools/page/t1',
            }),
          );
          await req.response.close();
        } else {
          final ws = await WebSocketTransformer.upgrade(req);
          ws.listen((_) {}, onError: (_) {}, onDone: () {});
        }
      }
    } catch (_) {}
  }());
  return (uri: Uri.parse('http://127.0.0.1:${server.port}'), server: server);
}
