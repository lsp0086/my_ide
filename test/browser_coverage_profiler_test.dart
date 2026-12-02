// G1 代码覆盖率（browser_coverage）：Profiler.startPreciseCoverage 未执行
// 函数清单（url+函数名+行区间）+ CSS.startStyleSheetUsage 未使用规则聚合。
// 全部走本机回环 fake DevTools 端点（记录 sent 命令并按域回包），不起真 Chrome。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_browser_tools.dart';
import 'package:my_ide/ai/agent_tool_schemas.dart';
import 'package:my_ide/ai/url_fetch_policy.dart';
import 'package:my_ide/browser/browser_service.dart';
import 'package:my_ide/browser/chrome_cdp.dart';

class _AllowAllPolicy extends UrlFetchPolicy {
  @override
  Future<String?> rejectResolved(Uri uri) async => null;

  @override
  Future<List<InternetAddress>?> lookupChecked(String host) async => null;
}

/// 本机回环假 DevTools：记录带 id 请求进 [sent]，按 [onMessage] 回包。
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
          if (resp != null) ws.add(jsonEncode(resp));
        },
        onError: (_) {},
        onDone: () {},
      );
    });
  }

  /// 服务端主动推事件（CSS.styleSheetAdded 等）。
  void send(Map<String, dynamic> msg) => sock!.add(jsonEncode(msg));

  Uri get httpUri => Uri.parse('http://127.0.0.1:${server.port}');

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

/// 装配：fake CDP 连接 + 主导航事件落 currentUrl（工具层未开页守卫用）。
class _Rig {
  late _FakeDevTools srv;
  late BrowserService svc;
  late AgentBrowserTools tools;

  Future<_Rig> start(
    Map<String, dynamic>? Function(Map<String, dynamic> msg) onMessage,
  ) async {
    srv = _FakeDevTools();
    srv.onMessage = onMessage;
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

/// G1 fixture：takePreciseCoverage 载荷——app.js 有已执行 usedFn 与
/// 未执行 unusedFn；other.js 只有未执行的顶层（匿名）函数。
Map<String, dynamic> coverageResult() => {
      'result': [
        {
          'scriptId': 's1',
          'url': 'https://a.test/app.js',
          'functions': [
            {
              'functionName': 'usedFn',
              'ranges': [
                {'startOffset': 0, 'endOffset': 20, 'count': 3},
              ],
            },
            {
              'functionName': 'unusedFn',
              'ranges': [
                {'startOffset': 22, 'endOffset': 46, 'count': 0},
              ],
            },
          ],
        },
        {
          'scriptId': 's2',
          'url': 'https://a.test/other.js',
          'functions': [
            {
              'functionName': '',
              'ranges': [
                {'startOffset': 0, 'endOffset': 30, 'count': 0},
              ],
            },
          ],
        },
      ],
    };

/// 每行 11 字节（10 字符+\n）：offset 22 → 0-based 行 2（L3），
/// offset 46 → 行 4（L5）。
const appJsSource = 'aaaaaaaaaa\nbbbbbbbbbb\ncccccccccc\ndddddddddd\neeeeeeeeee\n';

void main() {
  group('G1 browser_coverage 代码覆盖率', () {
    test('start 下发 Profiler 精确覆盖参数；stop 输出未执行函数与行区间', () async {
      final rig = await _Rig().start((msg) {
        final method = '${msg['method'] ?? ''}';
        if (method == 'Profiler.takePreciseCoverage') {
          return {'id': msg['id'], 'result': coverageResult()};
        }
        if (method == 'Debugger.getScriptSource') {
          final sid = '${(msg['params'] as Map)['scriptId']}';
          return {
            'id': msg['id'],
            'result': {'scriptSource': sid == 's1' ? appJsSource : null},
          };
        }
        return {'id': msg['id'], 'result': const {}};
      });
      try {
        final startR = await rig.tools.execute('browser_coverage', {
          'action': 'start',
        });
        expect(startR.ok, isTrue);
        expect(startR.output, contains('覆盖率采集中'));
        // 精确覆盖参数：callCount=true + detailed=true（任务书口径）。
        final precise = rig.srv.firstOf('Profiler.startPreciseCoverage');
        expect(precise, isNotNull);
        expect((precise!['params'] as Map)['callCount'], isTrue);
        expect((precise['params'] as Map)['detailed'], isTrue);
        expect(rig.srv.firstOf('CSS.startStyleSheetUsage'), isNotNull);

        final stopR = await rig.tools.execute('browser_coverage', {
          'action': 'stop',
        });
        expect(stopR.ok, isTrue);
        expect(stopR.output, contains('未执行函数 2 个'));
        expect(stopR.output, contains('https://a.test/app.js'));
        expect(stopR.output, contains('unusedFn'));
        // 行区间：offset 22/46 → L3-L5（1-based）。
        expect(stopR.output, contains('L3-L5'));
        // 已执行函数不出现（词边界匹配，防 unusedFn 子串自撞）。
        expect(stopR.output, isNot(matches(RegExp(r'\busedFn\b'))));
        // 取源失败的脚本退回 offset 口径（s2 源为 null）。
        expect(stopR.output, contains('other.js'));
        expect(stopR.output, contains('offset 0-30'));
        // 收尾命令下发。
        expect(rig.srv.firstOf('Profiler.stopPreciseCoverage'), isNotNull);
        expect(rig.srv.firstOf('Profiler.disable'), isNotNull);
      } finally {
        await rig.stop();
      }
    });

    test('stop 输出 CSS 未使用规则（styleSheetAdded 登记 URL 归因）', () async {
      final rig = await _Rig().start((msg) {
        final method = '${msg['method'] ?? ''}';
        if (method == 'Profiler.takePreciseCoverage') {
          return {
            'id': msg['id'],
            'result': {
              'result': [],
            },
          };
        }
        if (method == 'CSS.stopStyleSheetUsage') {
          return {
            'id': msg['id'],
            'result': {
              'ruleUsage': [
                {
                  'styleSheetId': 'css1',
                  'used': true,
                  'range': {'startLine': 0, 'startColumn': 0},
                },
                {
                  'styleSheetId': 'css1',
                  'used': false,
                  'range': {'startLine': 2, 'startColumn': 4},
                },
                {
                  'styleSheetId': 'css1',
                  'used': false,
                  'range': {'startLine': 8, 'startColumn': 0},
                },
              ],
            },
          };
        }
        return {'id': msg['id'], 'result': const {}};
      });
      try {
        await rig.tools.execute('browser_coverage', {'action': 'start'});
        // 采集期 styleSheetAdded 登记（测试钩子与事件分支同表）→ stop 归因
        // 输出 sourceURL。事件分支接线由下方源码口径断言覆盖。
        rig.svc.registerStyleSheetForTest('css1', 'https://a.test/app.css');
        final stopR = await rig.tools.execute('browser_coverage', {
          'action': 'stop',
        });
        expect(stopR.ok, isTrue);
        expect(stopR.output, contains('https://a.test/app.css'));
        expect(stopR.output, contains('未使用 2/3 条规则'));
        // 行号样例（0-based → 1-based）。
        expect(stopR.output, contains('L3C5'));
        expect(stopR.output, contains('L9C1'));
      } finally {
        await rig.stop();
      }
    });

    test('老内核不支持 CSS.startStyleSheetUsage：优雅降级提示，JS 报告不受影响', () async {
      final rig = await _Rig().start((msg) {
        final method = '${msg['method'] ?? ''}';
        if (method == 'Profiler.takePreciseCoverage') {
          return {'id': msg['id'], 'result': coverageResult()};
        }
        if (method == 'Debugger.getScriptSource') {
          return {
            'id': msg['id'],
            'result': {'scriptSource': appJsSource},
          };
        }
        if (method == 'CSS.startStyleSheetUsage') {
          return {
            'id': msg['id'],
            'error': {'code': -32601, 'message': "'CSS.startStyleSheetUsage' wasn't found"},
          };
        }
        return {'id': msg['id'], 'result': const {}};
      });
      try {
        final startR = await rig.tools.execute('browser_coverage', {
          'action': 'start',
        });
        // JS 采集照常开启，CSS 部分降级提示（任务书口径措辞）。
        expect(startR.ok, isTrue);
        expect(startR.output, contains('当前浏览器不支持 CSS 覆盖率'));
        expect(rig.srv.firstOf('Profiler.startPreciseCoverage'), isNotNull);

        final stopR = await rig.tools.execute('browser_coverage', {
          'action': 'stop',
        });
        expect(stopR.ok, isTrue);
        expect(stopR.output, contains('unusedFn'));
        // 降级提示：仅返回 JS 结果 + 内核缺失方法名供排查。
        expect(stopR.output, contains('仅返回 JS 结果'));
        expect(stopR.output, contains('CSS.startStyleSheetUsage'));
        expect(rig.srv.firstOf('CSS.stopStyleSheetUsage'), isNull);
      } finally {
        await rig.stop();
      }
    });

    test('offset→行号换算纯函数与 schema 注册口径', () async {
      // 换算边界：0/负/越界/换行计数。
      expect(BrowserServiceCoverage.coverageOffsetToLineForTest('a\nb\n', 0), 0);
      expect(BrowserServiceCoverage.coverageOffsetToLineForTest('a\nb\n', 2), 1);
      expect(BrowserServiceCoverage.coverageOffsetToLineForTest('a\nb\n', 4), 2);
      expect(BrowserServiceCoverage.coverageOffsetToLineForTest('a\nb\n', 99), 2);
      expect(BrowserServiceCoverage.coverageOffsetToLineForTest('a\nb\n', -5), 0);
      // schema 注册 + 只读标记口径（任务书：G1 只读）。
      final names = AgentToolSchemas.base()
          .map((t) => '${(t['function'] as Map)['name']}')
          .toSet();
      expect(names, contains('browser_coverage'));
      expect(AgentToolSchemas.isReadOnly('browser_coverage'), isTrue);
    });

    test('事件接线源码口径：ServiceWorker/CSS.styleSheetAdded/enable 挂接', () async {
      // 直灌钩子测行为；接线（handler 分支 + 建连 enable）按源码口径断言，
      // 与 browser_service_reconnect_test 同法。
      final handler = await File(
        'lib/browser/browser_service_cdp_handler.dart',
      ).readAsString();
      expect(handler, contains("method.startsWith('ServiceWorker.')"));
      expect(handler, contains('_onServiceWorkerEvent(method,'));
      expect(handler, contains("method == 'CSS.styleSheetAdded'"));
      expect(handler, contains('if (_coverageActive)'));
      final events = await File(
        'lib/browser/browser_service_cdp_events.dart',
      ).readAsString();
      expect(events, contains('workerRegistrationUpdated'));
      expect(events, contains('workerVersionUpdated'));
      expect(events, contains('workerErrorReported'));
      final cdp = await File(
        'lib/browser/browser_service_cdp.dart',
      ).readAsString();
      expect(cdp, contains("send('ServiceWorker.enable')"));
    });
  });
}
