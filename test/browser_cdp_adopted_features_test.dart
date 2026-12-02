// 自研浏览器 CDP 新采纳能力回归（H1 Accessibility AX 语义树 / H2 Emulation
// 颜色方案与自动深色 / H3 Input 手势滚动）。
// 全部走本机回环 fake DevTools 端点（记录 sent 命令并按域回包），不启动真实 Chrome。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_browser_tools.dart';
import 'package:my_ide/ai/url_fetch_policy.dart';
import 'package:my_ide/browser/browser_service.dart';
import 'package:my_ide/browser/chrome_cdp.dart';

/// 门禁恒放行（不触真实 DNS，与 browser_cdp_regression_test 同口径）。
class _AllowAllPolicy extends UrlFetchPolicy {
  @override
  Future<String?> rejectResolved(Uri uri) async => null;

  @override
  Future<List<InternetAddress>?> lookupChecked(String host) async => null;
}

/// 按域回包（可注入 [overrides] 覆盖特定命令，如 -32601 / AX 树节点）。
Map<String, dynamic>? _respond(
  Map<String, dynamic> msg,
  Map<String, dynamic>? Function(String method) overrides,
) {
  final method = '${msg['method'] ?? ''}';
  final over = overrides(method);
  if (over != null) return {'id': msg['id'], ...over};
  switch (method) {
    case 'Runtime.evaluate':
      final expr = '${(msg['params'] as Map?)?['expression'] ?? ''}';
      // waitForSelector 等待门命中（vis() 返回 'yes'，含 getBoundingClientRect）。
      if (expr.contains('getBoundingClientRect')) {
        return {
          'id': msg['id'],
          'result': {
            'result': {'type': 'string', 'value': 'yes'},
          },
        };
      }
      // 健康 ping 等其余 evaluate 兜底。
      return {
        'id': msg['id'],
        'result': {
          'result': {'type': 'number', 'value': 1},
        },
      };
    case 'DOM.getDocument':
      return {
        'id': msg['id'],
        'result': {
          'root': {'nodeId': 1},
        },
      };
    case 'DOM.querySelector':
      return {'id': msg['id'], 'result': {'nodeId': 7}};
    case 'DOM.getContentQuads':
      return {
        'id': msg['id'],
        'result': {
          'quads': [
            [0, 0, 10, 0, 10, 10, 0, 10],
          ],
        },
      };
    case 'Page.getLayoutMetrics':
      return {
        'id': msg['id'],
        'result': {
          'cssVisualViewport': {'clientWidth': 1200, 'clientHeight': 800},
        },
      };
    default:
      return {'id': msg['id'], 'result': const {}};
  }
}

/// 本机回环假 DevTools：/json/list 单 page target；ws 带id请求记录进
/// [sent] 并按 _respond 回包。
class _FakeDevTools {
  late HttpServer server;
  WebSocket? sock;
  final List<Map<String, dynamic>> sent = [];
  Map<String, dynamic>? Function(String method) overrides = (_) => null;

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
          final resp = _respond(msg, overrides);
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

  int countOf(String method) =>
      sent.where((m) => m['method'] == method).length;

  Map<String, dynamic> firstOf(String method) =>
      sent.firstWhere((m) => m['method'] == method);

  Map<String, dynamic> lastOf(String method) =>
      sent.lastWhere((m) => m['method'] == method);

  Future<void> stop() async {
    try {
      await sock?.close();
    } catch (_) {}
    await server.close(force: true);
  }
}

/// 装配：注入 CDP 连接（不起真 Chrome）+ 主导航事件落 currentUrl 基线
/// （工具层未开页守卫用），与 browser_cdp_regression_test 同口径。
class _Rig {
  late _FakeDevTools srv;
  late BrowserService svc;
  late AgentBrowserTools tools;

  Future<_Rig> start([
    Map<String, dynamic>? Function(String method)? overrides,
  ]) async {
    srv = _FakeDevTools();
    if (overrides != null) srv.overrides = overrides;
    await srv.start();
    final c = await CdpClient.connect(srv.httpUri);
    svc = BrowserService(policy: _AllowAllPolicy());
    svc.attachCdpForTest(c);
    svc.handleMainNavEventForTest('Page.frameNavigated', {
      'frame': {'id': 'main', 'url': 'https://a.test/'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));
    tools = AgentBrowserTools(service: svc);
    return this;
  }

  Future<void> stop() async {
    await tools.dispose();
    await svc.dispose();
    await srv.stop();
  }
}

/// H1 fixture：root→generic(无名占位)→button，另含 ignored 节点。
Map<String, dynamic> axNodesFixture() => {
      'nodes': [
        {
          'nodeId': '1',
          'ignored': false,
          'role': {'value': 'rootWebArea'},
          'name': {'value': '测试页'},
        },
        {
          'nodeId': '2',
          'ignored': false,
          'role': {'value': 'generic'},
          'parentId': '1',
        },
        {
          'nodeId': '3',
          'ignored': false,
          'role': {'value': 'button'},
          'name': {'value': '提交'},
          'value': {'value': '暂无'},
          'parentId': '2',
        },
        {
          'nodeId': '4',
          'ignored': true,
          'role': {'value': 'ignored'},
          'name': {'value': 'secret-mark'},
          'parentId': '2',
        },
      ],
    };

void main() {
  group('H1 Accessibility 语义树（browser_read view=ax）', () {
    test('enable+getFullAXTree：输出含 role/name/value，ignored 与无名 generic 剔除，enable 幂等', () async {
      final rig = await _Rig().start((m) {
        if (m == 'Accessibility.getFullAXTree') {
          return {'result': axNodesFixture()};
        }
        return null;
      });
      try {
        final r = await rig.tools.execute('browser_read', {'view': 'ax'});
        expect(r.ok, isTrue);
        // untrusted 围栏与现有读通道同口径。
        expect(r.untrusted, isTrue);
        expect(r.output, contains('rootWebArea'));
        expect(r.output, contains('button "提交"'));
        expect(r.output, contains('= 暂无'));
        // ignored 节点与无名 generic 占位不进输出。
        expect(r.output.contains('secret-mark'), isFalse);
        expect(r.output.contains('generic'), isFalse);
        // CDP 命令：Accessibility.enable + Accessibility.getFullAXTree。
        expect(rig.srv.countOf('Accessibility.enable'), 1);
        expect(rig.srv.countOf('Accessibility.getFullAXTree'), 1);
        // 二次调用：enable 幂等不重发，整树重取。
        final r2 = await rig.tools.execute('browser_read', {'view': 'ax'});
        expect(r2.ok, isTrue);
        expect(rig.srv.countOf('Accessibility.enable'), 1, reason: 'enable 幂等');
        expect(rig.srv.countOf('Accessibility.getFullAXTree'), 2);
      } finally {
        await rig.stop();
      }
    });

    test('输出有界：字符预算截断并注明（节点上限+maxChars 预算）', () async {
      final rig = await _Rig().start((m) {
        if (m == 'Accessibility.getFullAXTree') {
          return {
            'result': {
              'nodes': [
                for (var i = 0; i < 40; i++)
                  {
                    'nodeId': '$i',
                    'ignored': false,
                    'role': {'value': 'button'},
                    'name': {'value': '很长的按钮名称字段$i 内容'},
                    'parentId': '0',
                  },
              ],
            },
          };
        }
        return null;
      });
      try {
        final r = await rig.tools.execute(
          'browser_read',
          {'view': 'ax', 'maxChars': 500},
        );
        expect(r.ok, isTrue);
        expect(r.output, contains('已截断'));
        expect(r.output, contains('button'));
      } finally {
        await rig.stop();
      }
    });

    test('view 非法拒绝（不碰 CDP）', () async {
      final rig = await _Rig().start();
      try {
        final r = await rig.tools.execute('browser_read', {'view': 'bogus'});
        expect(r.ok, isFalse);
        expect(r.output, contains('view 非法'));
        expect(rig.srv.countOf('Accessibility.enable'), 0);
      } finally {
        await rig.stop();
      }
    });
  });

  group('H2 Emulation 补齐（colorScheme/autoDark/locale）', () {
    test('kind=colorScheme：setEmulatedMedia features 通道，clear 复原，非法值拒绝', () async {
      final rig = await _Rig().start();
      try {
        final r = await rig.tools.execute('browser_emulate', {
          'kind': 'colorScheme',
          'colorScheme': 'dark',
        });
        expect(r.ok, isTrue);
        final media = rig.srv.firstOf('Emulation.setEmulatedMedia');
        expect(media['params'], {
          'features': [
            {'name': 'prefers-color-scheme', 'value': 'dark'},
          ],
        });
        // clear=true 复原：value 空串（恢复真实值）。
        await rig.tools.execute('browser_emulate', {
          'kind': 'colorScheme',
          'clear': true,
        });
        final cleared = (rig.srv.lastOf('Emulation.setEmulatedMedia')['params']
            as Map)['features'] as List;
        expect(cleared.single['name'], 'prefers-color-scheme');
        expect(cleared.single['value'], '');
        // 非法值拒绝不发 CDP。
        final before = rig.srv.countOf('Emulation.setEmulatedMedia');
        final bad = await rig.tools.execute('browser_emulate', {
          'kind': 'colorScheme',
          'colorScheme': 'neon',
        });
        expect(bad.ok, isFalse);
        expect(bad.output, contains('colorScheme 非法'));
        expect(rig.srv.countOf('Emulation.setEmulatedMedia'), before);
      } finally {
        await rig.stop();
      }
    });

    test('kind=autoDark：setAutoDarkModeOverride 开启，clear=false 关闭复原', () async {
      final rig = await _Rig().start();
      try {
        final on = await rig.tools.execute('browser_emulate', {
          'kind': 'autoDark',
          'autoDark': true,
        });
        expect(on.ok, isTrue);
        expect(
          rig.srv.firstOf('Emulation.setAutoDarkModeOverride')['params'],
          {'enabled': true},
        );
        await rig.tools.execute('browser_emulate', {
          'kind': 'autoDark',
          'clear': true,
        });
        expect(
          rig.srv.lastOf('Emulation.setAutoDarkModeOverride')['params'],
          {'enabled': false},
        );
      } finally {
        await rig.stop();
      }
    });

    test('kind=locale（存量链路回归）：setLocaleOverride，空=清除复原', () async {
      final rig = await _Rig().start();
      try {
        final r = await rig.tools.execute('browser_emulate', {
          'kind': 'locale',
          'locale': 'zh-CN',
        });
        expect(r.ok, isTrue);
        expect(rig.srv.firstOf('Emulation.setLocaleOverride')['params'], {
          'locale': 'zh-CN',
        });
        // 空参=清除复原（发空串 override）。
        await rig.tools.execute('browser_emulate', {'kind': 'locale'});
        expect(rig.srv.lastOf('Emulation.setLocaleOverride')['params'], {
          'locale': '',
        });
      } finally {
        await rig.stop();
      }
    });
  });

  group('H3 Input 手势滚动（browser_scroll gesture）', () {
    test('gesture=true：synthesizeScrollGesture 参数（起点/方向/速度/来源）', () async {
      final rig = await _Rig().start();
      try {
        final r = await rig.tools.execute('browser_scroll', {
          'selector': '#btn',
          'gesture': true,
          'speed': 500,
          'gestureSourceType': 'touch',
        });
        expect(r.ok, isTrue);
        expect(r.untrusted, isTrue);
        expect(r.output, contains('手势滚动'));
        final g = rig.srv.firstOf('Input.synthesizeScrollGesture');
        final p = g['params'] as Map;
        // 元素 quad(0,0,10,0,10,10,0,10) 中心 (5,5)；视口 1200x800 中心
        // (600,400)。A3-2：CDP synthesizeScrollGesture 正值=向左/上滚，
        // 手势路径取反传 CDP（-dx/-dy）：dx=-595/dy=-395 → +595/+395
        //（向右/下滚，元素向视口中心滚入）。
        expect(p['x'], 5.0);
        expect(p['y'], 5.0);
        expect(p['xDistance'], 595.0);
        expect(p['yDistance'], 395.0);
        expect(p['speed'], 500);
        expect(p['gestureSourceType'], 'touch');
        // 手势成功不触发 wheel 兜底。
        expect(rig.srv.sent.any((m) => m['method'] == 'Input.dispatchMouseEvent'),
            isFalse);
      } finally {
        await rig.stop();
      }
    });

    test('-32601 优雅降级：回退 Input.dispatchMouseEvent wheel 并注明', () async {
      final rig = await _Rig().start((m) {
        if (m == 'Input.synthesizeScrollGesture') {
          return {
            'error': {
              'code': -32601,
              'message': "'Input.synthesizeScrollGesture' wasn't found",
            },
          };
        }
        return null;
      });
      try {
        final r = await rig.tools.execute('browser_scroll', {
          'selector': '#btn',
          'gesture': true,
        });
        expect(r.ok, isTrue, reason: '降级不是失败');
        expect(r.output, contains('手势滚动不支持，已回退滚轮'));
        final wheel = rig.srv.firstOf('Input.dispatchMouseEvent');
        final p = wheel['params'] as Map;
        expect(p['type'], 'mouseWheel');
        expect(p['x'], 5.0);
        expect(p['y'], 5.0);
        expect(p['deltaX'], -595.0);
        expect(p['deltaY'], -395.0);
      } finally {
        await rig.stop();
      }
    });

    test('默认不传 gesture：既有 scrollIntoView 行为不变，不发手势', () async {
      final rig = await _Rig().start();
      try {
        final r = await rig.tools.execute('browser_scroll', {'selector': '#btn'});
        expect(r.ok, isTrue);
        expect(r.output, contains('scrolled to #btn'));
        expect(rig.srv.countOf('DOM.scrollIntoViewIfNeeded'), 1);
        expect(
          rig.srv.sent
              .any((m) => m['method'] == 'Input.synthesizeScrollGesture'),
          isFalse,
        );
      } finally {
        await rig.stop();
      }
    });

    test('gestureSourceType 非法 / speed 越界拒绝（不碰 CDP）', () async {
      final rig = await _Rig().start();
      try {
        final badSrc = await rig.tools.execute('browser_scroll', {
          'selector': '#btn',
          'gesture': true,
          'gestureSourceType': 'pen',
        });
        expect(badSrc.ok, isFalse);
        expect(badSrc.output, contains('gestureSourceType 非法'));
        final badSpeed = await rig.tools.execute('browser_scroll', {
          'selector': '#btn',
          'gesture': true,
          'speed': 0,
        });
        expect(badSpeed.ok, isFalse);
        expect(badSpeed.output, contains('speed 越界'));
        expect(rig.srv.countOf('Input.synthesizeScrollGesture'), 0);
      } finally {
        await rig.stop();
      }
    });
  });
}
