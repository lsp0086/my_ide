// 20g/20h/20j 工具接线 fake CDP 回归：
// - browser_touch：Input.dispatchTouchEvent 序列（tap=touchStart→touchEnd；
//   swipe=touchStart→steps 次 touchMove 插值→touchEnd，坐标为页面 CSS 像素）；
// - browser_window：Browser.getWindowForTarget（按 targetId 查询）/
//   Browser.setWindowBounds（先查 windowId 再下发，几何与 windowState）；
// - browser_pdf：printToPDF 补全参数透传（displayHeaderFooter/headerTemplate/
//   footerTemplate/margin*/preferCSSPageSize）；
// - browser_wait waitMode=request/response：事件驱动收敛（fake 端点推
//   Network.requestWillBeSent/responseReceived）。
// 每个能力至少 1 正例 1 非法参数反例。全部走本机回环 fake DevTools 端点，
// 不启动真实 Chrome（参考 browser_cdp_regression_test.dart /
// browser_tools_fake_endpoint_test.dart 装配口径）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_browser_tools.dart';
import 'package:my_ide/ai/url_fetch_policy.dart';
import 'package:my_ide/browser/browser_service.dart';
import 'package:my_ide/browser/chrome_cdp.dart';

/// 门禁恒放行策略（不触真实 DNS）。
class _AllowAllPolicy extends UrlFetchPolicy {
  @override
  Future<String?> rejectResolved(Uri uri) async => null;

  @override
  Future<List<InternetAddress>?> lookupChecked(String host) async => null;
}

/// fake CDP 响应器：按域回包（触屏/窗口/健康 ping 默认空回包；
/// window 给固定 windowId=9 与 bounds；printToPDF 走流式口径）。
Map<String, dynamic>? _fakeCdpRespond(Map<String, dynamic> msg) {
  final method = '${msg['method'] ?? ''}';
  switch (method) {
    case 'Runtime.evaluate':
      return {
        'id': msg['id'],
        'result': {
          'result': {'value': 1},
        },
      };
    case 'Browser.getWindowForTarget':
      return {
        'id': msg['id'],
        'result': {
          'windowId': 9,
          'bounds': {
            'left': 10,
            'top': 20,
            'width': 1280,
            'height': 800,
            'windowState': 'normal',
          },
        },
      };
    case 'Page.printToPDF':
      // 流式口径：ReturnAsStream → stream 句柄，IO.read 一次给全量并 eof。
      return {
        'id': msg['id'],
        'result': {'stream': 'pdf-stream-1'},
      };
    case 'IO.read':
      return {
        'id': msg['id'],
        'result': {
          'data': base64Encode(utf8.encode('%PDF-fake-20g')),
          'eof': true,
        },
      };
    default:
      return {'id': msg['id'], 'result': const {}};
  }
}

/// 本机回环 fake DevTools：/json/list 单 page target + ws 信令桩，
/// 全部命令记录到 [sent] 并按 [_fakeCdpRespond] 回包。
class _FakeDevTools {
  late HttpServer server;
  WebSocket? sock;
  final List<Map<String, dynamic>> sent = [];
  Map<String, dynamic>? Function(Map<String, dynamic> msg) onMessage = (_) =>
      null;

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

  Uri get httpUri => Uri.parse('http://127.0.0.1:${server.port}');

  /// 注入 CDP 事件（网络等待器订阅 client 事件流，broadcast 无回放）。
  void pushEvent(Map<String, dynamic> event) => sock!.add(jsonEncode(event));

  Future<void> stop() async {
    try {
      await sock?.close();
    } catch (_) {}
    await server.close(force: true);
  }
}

/// 测试装配：fake 端点建连 + attachCdpForTest 注入（不起真实 Chrome）+
/// 主导航事件落 currentUrl 基线（工具层"未开页"守卫用）+ AgentBrowserTools。
class _Rig {
  late _FakeDevTools srv;
  late CdpClient cdp;
  late BrowserService svc;
  late AgentBrowserTools tools;

  Future<_Rig> start() async {
    srv = _FakeDevTools();
    srv.onMessage = _fakeCdpRespond;
    await srv.start();
    cdp = await CdpClient.connect(srv.httpUri);
    svc = BrowserService(policy: _AllowAllPolicy());
    svc.attachCdpForTest(cdp);
    // currentUrl 基线（主导航事件同口径落盘，等门禁异步校验落地）。
    svc.handleMainNavEventForTest('Page.frameNavigated', {
      'frame': {'id': 'main', 'url': 'https://a.test/'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 50));
    tools = AgentBrowserTools(service: svc);
    return this;
  }

  Future<void> stop() async {
    await tools.dispose();
    await cdp.close();
    await srv.stop();
  }

  List<Map<String, dynamic>> of(String method) =>
      srv.sent.where((m) => '${m['method']}' == method).toList();
}

/// 有界等待（防御性：等待用例自带 timeout 上限，此处不再叠加）。

void main() {
  group('20h browser_touch：Input.dispatchTouchEvent 命令序列', () {
    test('tap 正例：touchStart(单点)→touchEnd，坐标为页面 CSS 像素', () async {
      final rig = await _Rig().start();
      try {
        final r = await rig.tools
            .execute('browser_touch', {'action': 'tap', 'x': 120, 'y': 80});
        expect(r.ok, isTrue, reason: r.output);
        final touches = rig.of('Input.dispatchTouchEvent');
        expect(touches.length, 2);
        final start = touches[0]['params'] as Map;
        expect(start['type'], 'touchStart');
        expect(start['touchPoints'], [
          {'x': 120, 'y': 80},
        ]);
        final end = touches[1]['params'] as Map;
        expect(end['type'], 'touchEnd');
        expect(end['touchPoints'], isEmpty);
        // 派发前确保触屏模拟开启（幂等 ensure 先于首个触摸命令）。
        final methods = rig.srv.sent.map((m) => '${m['method']}').toList();
        expect(
          methods.indexOf('Emulation.setTouchEmulationEnabled'),
          lessThan(methods.indexOf('Input.dispatchTouchEvent')),
        );
      } finally {
        await rig.stop();
      }
    });

    test('swipe 正例：touchStart→steps 次 touchMove 插值→touchEnd', () async {
      final rig = await _Rig().start();
      try {
        final r = await rig.tools.execute('browser_touch', {
          'action': 'swipe',
          'fromX': 10,
          'fromY': 20,
          'toX': 90,
          'toY': 120,
          'steps': 4,
        });
        expect(r.ok, isTrue, reason: r.output);
        final touches = rig.of('Input.dispatchTouchEvent');
        // 1 start + 4 move + 1 end。
        expect(touches.length, 6);
        expect(
          touches.map((m) => '${(m['params'] as Map)['type']}').toList(),
          ['touchStart', 'touchMove', 'touchMove', 'touchMove', 'touchMove', 'touchEnd'],
        );
        // start 与各 move 均为单触点（touchEnd 触点表为空，不取 single）。
        final pts = touches
            .take(5)
            .map((m) => ((m['params'] as Map)['touchPoints'] as List).single)
            .toList();
        expect(pts[0], {'x': 10, 'y': 20});
        // 插值 t=i/n：0.25/0.5/0.75/1.0（二进制精确，无浮点噪声）。
        expect(pts[1], {'x': 30, 'y': 45});
        expect(pts[2], {'x': 50, 'y': 70});
        expect(pts[3], {'x': 70, 'y': 95});
        expect(pts[4], {'x': 90, 'y': 120});
        expect((touches.last['params'] as Map)['type'], 'touchEnd');
      } finally {
        await rig.stop();
      }
    });

    test('swipe 缺省 steps：默认 8 次插值', () async {
      final rig = await _Rig().start();
      try {
        final r = await rig.tools.execute('browser_touch', {
          'action': 'swipe',
          'fromX': 0,
          'fromY': 0,
          'toX': 80,
          'toY': 0,
        });
        expect(r.ok, isTrue, reason: r.output);
        final touches = rig.of('Input.dispatchTouchEvent');
        expect(touches.length, 10); // 1 start + 8 move + 1 end
        final moves = touches
            .where(
              (m) => '${(m['params'] as Map)['type']}' == 'touchMove',
            )
            .toList();
        expect(moves.length, 8);
        expect(r.output, contains('8 步插值'));
      } finally {
        await rig.stop();
      }
    });

    test('反例：未知 action/tap 缺 x/y/负坐标/swipe 缺 toY/steps 越界', () async {
      final rig = await _Rig().start();
      try {
        var r = await rig.tools
            .execute('browser_touch', {'action': 'drag', 'x': 1, 'y': 1});
        expect(r.ok, isFalse);
        expect(r.output, contains('action 非法'));
        r = await rig.tools.execute('browser_touch', {'action': 'tap'});
        expect(r.ok, isFalse);
        expect(r.output, contains('tap 需要 x/y'));
        r = await rig.tools
            .execute('browser_touch', {'action': 'tap', 'x': -5, 'y': 10});
        expect(r.ok, isFalse);
        expect(r.output, contains('坐标越界'));
        r = await rig.tools.execute('browser_touch', {
          'action': 'swipe',
          'fromX': 0,
          'fromY': 0,
          'toX': 10,
        });
        expect(r.ok, isFalse);
        expect(r.output, contains('swipe 需要 fromX/fromY/toX/toY'));
        r = await rig.tools.execute('browser_touch', {
          'action': 'swipe',
          'fromX': 0,
          'fromY': 0,
          'toX': 10,
          'toY': 10,
          'steps': 1,
        });
        expect(r.ok, isFalse);
        expect(r.output, contains('steps 非法'));
        r = await rig.tools.execute('browser_touch', {
          'action': 'swipe',
          'fromX': 0,
          'fromY': 0,
          'toX': 10,
          'toY': 10,
          'steps': 'abc',
        });
        expect(r.ok, isFalse);
        expect(r.output, contains('steps 非法'));
        // 全部拒绝：未派发任何触摸事件。
        expect(rig.of('Input.dispatchTouchEvent'), isEmpty);
      } finally {
        await rig.stop();
      }
    });
  });

  group('20j browser_window：Browser.getWindowForTarget/setWindowBounds', () {
    test('查询正例：无参数返回 windowId+bounds，按 targetId 定位', () async {
      final rig = await _Rig().start();
      try {
        final r = await rig.tools.execute('browser_window', {});
        expect(r.ok, isTrue, reason: r.output);
        final queries = rig.of('Browser.getWindowForTarget');
        expect(queries.length, 1);
        expect(
          (queries.single['params'] as Map)['targetId'],
          rig.cdp.targetId,
        );
        expect(r.output, contains('windowId=9'));
        expect(r.output, contains('left=10'));
        expect(r.output, contains('top=20'));
        expect(r.output, contains('width=1280'));
        expect(r.output, contains('height=800'));
        expect(r.output, contains('windowState=normal'));
        expect(rig.of('Browser.setWindowBounds'), isEmpty);
      } finally {
        await rig.stop();
      }
    });

    test('设置几何正例：先查 windowId 再 setWindowBounds（left/top/width/height）', () async {
      final rig = await _Rig().start();
      try {
        final r = await rig.tools.execute('browser_window', {
          'x': 15,
          'y': 25,
          'width': 1024,
          'height': 768,
        });
        expect(r.ok, isTrue, reason: r.output);
        final sets = rig.of('Browser.setWindowBounds');
        expect(sets.length, 1);
        final params = sets.single['params'] as Map;
        expect(params['windowId'], 9);
        expect(params['bounds'], {
          'left': 15,
          'top': 25,
          'width': 1024,
          'height': 768,
        });
        // 先查后设（CDP 要求 windowId 寻址）。
        final methods = rig.srv.sent.map((m) => '${m['method']}').toList();
        expect(
          methods.indexOf('Browser.getWindowForTarget'),
          lessThan(methods.indexOf('Browser.setWindowBounds')),
        );
      } finally {
        await rig.stop();
      }
    });

    test('设置状态正例：windowState=maximized 单独下发', () async {
      final rig = await _Rig().start();
      try {
        final r = await rig.tools
            .execute('browser_window', {'windowState': 'maximized'});
        expect(r.ok, isTrue, reason: r.output);
        final sets = rig.of('Browser.setWindowBounds');
        expect(sets.length, 1);
        final params = sets.single['params'] as Map;
        expect(params['windowId'], 9);
        expect(params['bounds'], {'windowState': 'maximized'});
      } finally {
        await rig.stop();
      }
    });

    test('反例：windowState 未知值/尺寸非正整数（0/负数/小数/非数字）', () async {
      final rig = await _Rig().start();
      try {
        var r = await rig.tools
            .execute('browser_window', {'windowState': 'bogus'});
        expect(r.ok, isFalse);
        expect(r.output, contains('windowState 非法'));
        r = await rig.tools.execute('browser_window', {'width': 0});
        expect(r.ok, isFalse);
        expect(r.output, contains('width 非法'));
        r = await rig.tools.execute('browser_window', {'height': -3});
        expect(r.ok, isFalse);
        expect(r.output, contains('height 非法'));
        r = await rig.tools.execute('browser_window', {'x': 10.5});
        expect(r.ok, isFalse);
        expect(r.output, contains('x 非法'));
        r = await rig.tools.execute('browser_window', {'y': 'abc'});
        expect(r.ok, isFalse);
        expect(r.output, contains('y 非法'));
        expect(rig.of('Browser.setWindowBounds'), isEmpty);
      } finally {
        await rig.stop();
      }
    });
  });

  group('20g browser_pdf：printToPDF 补全参数透传', () {
    test(
      '正例：displayHeaderFooter/headerTemplate/footerTemplate/margin/preferCSSPageSize 进 CDP',
      () async {
        final rig = await _Rig().start();
        try {
          final r = await rig.tools.execute('browser_pdf', {
            'pageRanges': '1-2',
            'landscape': true,
            'displayHeaderFooter': true,
            'headerTemplate': '<span class=hdr>h</span>',
            'footerTemplate': '<span class=ftr>f</span>',
            'marginTop': 0.4,
            'marginBottom': 0.5,
            'marginLeft': 0.25,
            'marginRight': 1.5,
            'preferCSSPageSize': true,
          });
          expect(r.ok, isTrue, reason: r.output);
          final calls = rig.of('Page.printToPDF');
          expect(calls.length, 1);
          final p = calls.single['params'] as Map;
          // 20g 新参数透传。
          expect(p['displayHeaderFooter'], true);
          expect(p['headerTemplate'], '<span class=hdr>h</span>');
          expect(p['footerTemplate'], '<span class=ftr>f</span>');
          expect(p['marginTop'], 0.4);
          expect(p['marginBottom'], 0.5);
          expect(p['marginLeft'], 0.25);
          expect(p['marginRight'], 1.5);
          expect(p['preferCSSPageSize'], true);
          // 既有参数与流式口径不回归。
          expect(p['pageRanges'], '1-2');
          expect(p['landscape'], true);
          expect(p['printBackground'], true);
          expect(p['transferMode'], 'ReturnAsStream');
          // 落盘产物清理（无工作区退回系统临时目录）。
          final m = RegExp('PDF 已保存：(.+)').firstMatch(r.output);
          expect(m, isNotNull);
          final path = m!.group(1)!;
          expect(File(path).existsSync(), isTrue);
          try {
            File(path).deleteSync();
          } catch (_) {}
        } finally {
          await rig.stop();
        }
      },
    );

    test('缺省参数不透传（Chrome 默认值生效）', () async {
      final rig = await _Rig().start();
      try {
        final r = await rig.tools.execute('browser_pdf', {});
        expect(r.ok, isTrue, reason: r.output);
        final p = rig.of('Page.printToPDF').single['params'] as Map;
        expect(p.containsKey('displayHeaderFooter'), isFalse);
        expect(p.containsKey('headerTemplate'), isFalse);
        expect(p.containsKey('footerTemplate'), isFalse);
        expect(p.containsKey('marginTop'), isFalse);
        expect(p.containsKey('marginBottom'), isFalse);
        expect(p.containsKey('marginLeft'), isFalse);
        expect(p.containsKey('marginRight'), isFalse);
        expect(p.containsKey('preferCSSPageSize'), isFalse);
        final m = RegExp('PDF 已保存：(.+)').firstMatch(r.output);
        if (m != null) {
          try {
            File(m.group(1)!).deleteSync();
          } catch (_) {}
        }
      } finally {
        await rig.stop();
      }
    });

    test(
      '反例：模板缺 displayHeaderFooter 开关/模板非字符串/margin 越界（>2 与负数）/margin 非数值',
      () async {
        final rig = await _Rig().start();
        try {
          var r = await rig.tools.execute('browser_pdf', {
            'headerTemplate': '<span>x</span>',
          });
          expect(r.ok, isFalse);
          expect(r.output, contains('displayHeaderFooter=true'));
          r = await rig.tools.execute('browser_pdf', {
            'displayHeaderFooter': true,
            'headerTemplate': 123,
          });
          expect(r.ok, isFalse);
          expect(r.output, contains('headerTemplate 必须为字符串'));
          r = await rig.tools.execute('browser_pdf', {'marginTop': 2.5});
          expect(r.ok, isFalse);
          expect(r.output, contains('marginTop 非法'));
          r = await rig.tools.execute('browser_pdf', {'marginLeft': -0.1});
          expect(r.ok, isFalse);
          expect(r.output, contains('marginLeft 非法'));
          r = await rig.tools.execute('browser_pdf', {'marginBottom': 'wide'});
          expect(r.ok, isFalse);
          expect(r.output, contains('marginBottom 非法'));
          // 全部拒绝：未发起任何 printToPDF。
          expect(rig.of('Page.printToPDF'), isEmpty);
        } finally {
          await rig.stop();
        }
      },
    );
  });

  group('20b browser_wait waitMode：网络事件驱动收敛', () {
    test('request 正例：fake 推 requestWillBeSent 即收敛并带出 url', () async {
      final rig = await _Rig().start();
      try {
        final pending = rig.tools.execute('browser_wait', {
          'waitMode': 'request',
          'urlPattern': 'https://api.test/*',
          'timeout': 5,
        });
        // 等待器订阅 client 事件流（broadcast 无回放）——循环推事件直至结算
        // （首个命中即收敛，迟到的推送被等待器 isDone 丢弃），规避订阅就绪时序。
        final pusher = Timer.periodic(const Duration(milliseconds: 40), (_) {
          rig.srv.pushEvent({
            'method': 'Network.requestWillBeSent',
            'params': {
              'requestId': 'r1',
              'request': {'url': 'https://api.test/data'},
            },
          });
        });
        try {
          final r = await pending.timeout(const Duration(seconds: 5));
          expect(r.ok, isTrue, reason: r.output);
          expect(r.output, contains('模式=request'));
          expect(r.output, contains('https://api.test/data'));
        } finally {
          pusher.cancel();
        }
      } finally {
        await rig.stop();
      }
    });

    test('response 正例：willBeSent→responseReceived 收敛带 status', () async {
      final rig = await _Rig().start();
      try {
        final pending = rig.tools.execute('browser_wait', {
          'waitMode': 'response',
          'urlPattern': 'https://api.test/*',
          'timeout': 5,
        });
        final pusher = Timer.periodic(const Duration(milliseconds: 40), (_) {
          rig.srv.pushEvent({
            'method': 'Network.requestWillBeSent',
            'params': {
              'requestId': 'r2',
              'request': {'url': 'https://api.test/data'},
            },
          });
          rig.srv.pushEvent({
            'method': 'Network.responseReceived',
            'params': {
              'requestId': 'r2',
              'response': {'url': 'https://api.test/data', 'status': 200},
            },
          });
        });
        try {
          final r = await pending.timeout(const Duration(seconds: 5));
          expect(r.ok, isTrue, reason: r.output);
          expect(r.output, contains('模式=response'));
          expect(r.output, contains('https://api.test/data'));
          expect(r.output, contains('status=200'));
        } finally {
          pusher.cancel();
        }
      } finally {
        await rig.stop();
      }
    });

    test('反例：waitMode 非法 / 与 selector 组合', () async {
      final rig = await _Rig().start();
      try {
        var r = await rig.tools
            .execute('browser_wait', {'waitMode': 'idle'});
        expect(r.ok, isFalse);
        expect(r.output, contains('waitMode 非法'));
        r = await rig.tools.execute('browser_wait', {
          'waitMode': 'request',
          'selector': '#x',
        });
        expect(r.ok, isFalse);
        expect(r.output, contains('不与 selector/text/waitValue/condition 组合'));
      } finally {
        await rig.stop();
      }
    });
  });
}
