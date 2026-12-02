// A3 批次（浏览器 CDP）8 项修复回归：
// A3-1 enableLogAndNetwork 部分失败置 ok=false（行为：fake DevTools 注入单域错误体）；
// A3-2 waitFor/waitForValue 轮询断连判定统一 isTransportClosedError（源码口径）；
// A3-3 waitFor/waitForValue 轮询取局部 cdp 判 null（源码口径）；
// A3-4 click 快照降级（行为：fake 下点击成功+快照失败 → ok:true 附注记；附源码口径）；
// A3-5 新开标签页 Page.navigate 检查 errorText（源码口径）；
// A3-6 截图重试保留 fallback（源码口径）；
// A3-7 detach 摘 _sessionsFetchEnabled（源码口径）；
// A3-8 Console.messageAdded 无内层 sid/pageUrl 遮蔽声明（源码口径）。
// 行为测试走本机回环 fake DevTools，不启动真实 Chrome；源码口径用锚点+窗口
// （A3-2/3/5/6/7/8 的判定点在私有轮询循环/私有字段/去重集合上，无现成可注入
// 的行为通道，源码口径与既有 browser_*_test 系列同惯例）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_browser_tools.dart';
import 'package:my_ide/ai/url_fetch_policy.dart';
import 'package:my_ide/browser/browser_service.dart';
import 'package:my_ide/browser/chrome_cdp.dart';

/// 读取 lib 源码（本批判定点均为单文件 part，直读即可，无需拼整库）。
String _src(String libPath) => File('lib/$libPath').readAsStringSync();

/// 门禁恒放行策略（不触真实 DNS）。
class _AllowAllPolicy extends UrlFetchPolicy {
  @override
  Future<String?> rejectResolved(Uri uri) async => null;

  @override
  Future<List<InternetAddress>?> lookupChecked(String host) async => null;
}

/// 本机回环假 DevTools：/json/list 返回单一 page target，ws 信令桩。
/// 全部带 id 请求记录到 [sent] 并按 [onMessage] 回包；[pushEvent] 可向
/// 全部活动连接注入 CDP 事件（经真实 client 事件流分发）。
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

  void pushEvent(Map<String, dynamic> event) {
    for (final s in List.of(_socks)) {
      try {
        s.add(jsonEncode(event));
      } catch (_) {}
    }
  }

  Future<void> stop() async {
    for (final s in List.of(_socks)) {
      try {
        await s.close();
      } catch (_) {}
    }
    await server.close(force: true);
  }
}

Future<void> _pump([int ms = 30]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  group('A3-1 enableLogAndNetwork 部分失败置 ok=false', () {
    /// 单域 enable 回错误体（CdpClient.send 抛 'CDP $method 失败'，与
    /// 抛错形态走同一 catch(_) 置 false 路径），断言整体 ok=false。
    Future<void> expectDomainFailureMakesOkFalse(String domain) async {
      final srv = _FakeDevTools();
      srv.onMessage = (msg) {
        if (msg['method'] == domain) {
          return {
            'id': msg['id'],
            'error': {'code': -32000, 'message': 'deny $domain'},
          };
        }
        return {'id': msg['id'], 'result': const {}};
      };
      await srv.start();
      CdpClient? c;
      try {
        c = await CdpClient.connect(srv.httpUri);
        final ok = await c.enableLogAndNetwork();
        expect(ok, isFalse, reason: '$domain 失败须整体 ok=false');
      } finally {
        try {
          await c?.close();
        } catch (_) {}
        await srv.stop();
      }
    }

    test('A3-1 Console/Debugger/Audits 任一 enable 失败整体返回 false', () async {
      for (final domain in ['Console.enable', 'Debugger.enable', 'Audits.enable']) {
        await expectDomainFailureMakesOkFalse(domain);
      }
    });

    test('A3-1 全部 enable 成功仍返回 true（语义不回归）', () async {
      final srv = _FakeDevTools();
      srv.onMessage = (msg) => {'id': msg['id'], 'result': const {}};
      await srv.start();
      CdpClient? c;
      try {
        c = await CdpClient.connect(srv.httpUri);
        expect(await c.enableLogAndNetwork(), isTrue);
        expect(c.lifecycleOk, isTrue, reason: 'lifecycle 订阅成功仍须置位');
      } finally {
        try {
          await c?.close();
        } catch (_) {}
        await srv.stop();
      }
    });
  });

  group('A3-2/A3-3 waitFor 轮询断连与空引用防护（源码口径）', () {
    // 轮询循环里的断连分支需真实断连才能触发，fake 断连时序不确定（socket
    // onDone 与 send 竞速，'CDP 已关闭'/'CDP 发送失败' 两种形态随机），
    // 行为断言不稳定；与既有 browser 测试系列同惯例走源码口径。
    test('A3-2 轮询断连判定统一走 isTransportClosedError（源码口径）', () {
      // 单源判定纯函数口径：'CDP 已关闭' 与 'CDP 发送失败' 两种断连形态
      // 均归传输错（后者此前裸字符串匹配漏判，轮询空转到超时）。
      expect(CdpClient.isTransportClosedError(StateError('CDP 已关闭')), isTrue);
      expect(
        CdpClient.isTransportClosedError(StateError('CDP 发送失败：SocketException')),
        isTrue,
      );
      expect(CdpClient.isTransportClosedError(StateError('页面 JS 异常: x')), isFalse);
      final src = _src('browser/browser_service_snapshot.dart');
      for (final anchor in ['Future<String> waitForValue(', 'Future<String> waitFor(']) {
        final i = src.indexOf(anchor);
        expect(i, greaterThanOrEqualTo(0), reason: anchor);
        final win = src.substring(i);
        expect(
          win.contains('CdpClient.isTransportClosedError(e)'),
          isTrue,
          reason: '$anchor 轮询 catch 须走断连单源判定',
        );
        expect(
          win.contains("contains('CDP 已关闭')"),
          isFalse,
          reason: '$anchor 不得再对断连错误做裸字符串匹配（漏判 CDP 发送失败）',
        );
      }
    });

    test('A3-3 两处轮询先取局部 cdp 判 null，不裸解引用（源码口径）', () {
      final src = _src('browser/browser_service_snapshot.dart');
      for (final anchor in ['Future<String> waitForValue(', 'Future<String> waitFor(']) {
        final i = src.indexOf(anchor);
        expect(i, greaterThanOrEqualTo(0), reason: anchor);
        final win = src.substring(i);
        expect(
          win.contains('final cdp = _cdp;'),
          isTrue,
          reason: '$anchor 轮询每轮须先取局部 cdp',
        );
        expect(
          win.contains('if (cdp == null)'),
          isTrue,
          reason: '$anchor 局部 cdp 为 null 须显式判定',
        );
        expect(
          win.contains("StateError('CDP 已关闭（会话重连中）')"),
          isTrue,
          reason: '$anchor 空引用须抛可读错误（会话重连中），不抛 Null check',
        );
        expect(
          win.contains('_cdp!.evaluate(js'),
          isFalse,
          reason: '$anchor 轮询内不得裸解引用 _cdp!（await 间隙可被 reset 置 null）',
        );
      }
    });
  });

  group('A3-4 click 快照降级', () {
    test('A3-4 点击成功后 autoSnapshot 失败仅降级注记且结果仍 ok（行为）', () async {
      // 复现：点击已成功但动作后快照抛错时，整条返回 ok:false"点击失败"
      // 误导模型重试（二次点击副作用）。修后快照独立 try，失败仅注记。
      // fake 侧按表达式特征分流：健康探测 '1' 与 waitForSelector（b64 传参
      // 形态）回成功，快照 JS 回协议错误（非传输错，_withCdpRetry 不重试
      // 直接抛）。走 attachExternal（_buildCdpLocked external 分支建连并挂
      // 事件订阅；即便中途 reset 重建也回到 fake 端点，不触真 Chrome）。
      final srv = _FakeDevTools();
      srv.onMessage = (msg) {
        final method = '${msg['method']}';
        if (method == 'Runtime.evaluate') {
          final expr = '${(msg['params'] as Map?)?['expression'] ?? ''}';
          if (expr.contains("atob('")) {
            return {
              'id': msg['id'],
              'result': {
                'result': {'type': 'string', 'value': 'yes'},
              },
            };
          }
          if (expr.trim() == '1') {
            // 健康探测/预热：成功。
            return {
              'id': msg['id'],
              'result': {
                'result': {'type': 'number', 'value': 1},
              },
            };
          }
          return {
            'id': msg['id'],
            'error': {'code': -32000, 'message': 'snapshot boom'},
          };
        }
        if (method == 'DOM.getDocument') {
          return {'id': msg['id'], 'result': {'root': {'nodeId': 1}}};
        }
        if (method == 'DOM.querySelector') {
          return {'id': msg['id'], 'result': {'nodeId': 5}};
        }
        if (method == 'DOM.getContentQuads') {
          return {
            'id': msg['id'],
            'result': {
              'quads': [
                [0, 0, 100, 0, 100, 50, 0, 50],
              ],
            },
          };
        }
        if (method == 'Input.dispatchMouseEvent') {
          // load 事件让点击后 waiter 快速收敛（否则 3s 超时降级，同样 ok）。
          srv.pushEvent({'method': 'Page.loadEventFired'});
          return {'id': msg['id'], 'result': const {}};
        }
        return {'id': msg['id'], 'result': const {}};
      };
      await srv.start();
      final svc = BrowserService(policy: _AllowAllPolicy());
      final tools = AgentBrowserTools(service: svc);
      try {
        // 预热建连（external 分支挂事件订阅与健康节流基线）。
        await svc.attachExternal(endpoint: srv.httpUri.toString());
        await svc.evaluate('1');
        // currentUrl 非空基线（工具层未开页守卫用），与主导航事件同口径。
        svc.handleMainNavEventForTest('Page.frameNavigated', {
          'frame': {'id': 'main', 'url': 'https://a.test/'},
        });
        await _pump();
        final r = await tools.execute('browser_click', {
          'selector': '#btn',
          'force': true,
          'autoSnapshot': true,
        });
        expect(r.ok, isTrue, reason: '点击已成功，快照失败不得整条 ok:false');
        expect(r.output, contains('clicked at'));
        expect(
          r.output,
          contains('动作后快照失败（点击本身已成功）'),
          reason: '快照失败须降级为输出注记',
        );
      } finally {
        await tools.dispose();
        await srv.stop();
      }
    });

    test('A3-4 快照调用在独立 try、catch 只追加注记不改 ok（源码口径）', () {
      final src = _src('ai/agent_browser_tools_interact.dart');
      final i = src.indexOf('Future<AgentToolResult> _click(');
      expect(i, greaterThanOrEqualTo(0));
      final end = src.indexOf('Future<AgentToolResult> _fill(', i);
      expect(end, greaterThan(i));
      final win = src.substring(i, end);
      // 点击本身独立 try：失败维持原口径 ok:false。
      final clickTry = win.indexOf('out = await service.click(');
      expect(clickTry, greaterThan(0));
      expect(
        win.contains("output: '点击失败："),
        isTrue,
        reason: '点击失败路径须保留 ok:false 原口径',
      );
      // autoSnapshot 块内：快照独立 try/catch，catch 不改 ok 只追加注记。
      final snapTry = win.indexOf("args['autoSnapshot'] == true", clickTry);
      expect(snapTry, greaterThan(clickTry));
      final snapWin = win.substring(snapTry, snapTry + 800);
      expect(
        snapWin.contains('await service.snapshot(maxNodes: 40)'),
        isTrue,
        reason: '快照调用须在 autoSnapshot 块内独立 try 中',
      );
      expect(
        snapWin.contains('动作后快照失败（点击本身已成功）'),
        isTrue,
        reason: '快照 catch 须降级为输出注记',
      );
      expect(
        snapWin.contains('ok: false'),
        isFalse,
        reason: '快照 catch 不得改 ok 值（点击结果保持成功）',
      );
    });
  });

  test('A3-5 新开标签页 Page.navigate 检查 errorText（源码口径）', () {
    // Page.navigate 对 DNS/连接类失败不抛错，错误在 result.errorText——
    // 无检查时错误页也置 navigated 并预填真址（缓存 URL 失真）。
    final src = _src('browser/browser_service_navigation.dart');
    final navIdx = src.indexOf("'Page.navigate'");
    expect(navIdx, greaterThanOrEqualTo(0));
    final win = src.substring(navIdx, navIdx + 600);
    final condIdx = win.indexOf("nav['errorText'] ?? ''");
    expect(condIdx, greaterThanOrEqualTo(0), reason: '须检查 result.errorText');
    final cond = win.substring(condIdx, condIdx + 120);
    expect(
      cond.contains('.trim().isEmpty'),
      isTrue,
      reason: 'errorText 非空即视为未导航',
    );
    expect(
      cond.contains('navigated = true'),
      isTrue,
      reason: '仅 errorText 为空才置 navigated（不预填真址）',
    );
  });

  test('A3-6 截图重试刷新快照保留 fallback 末帧兜底标记（源码口径）', () {
    // 重试路径需真实传输错 + 重连，fake 下时序不确定；源码口径断言重试
    // 重建 ShotSnapshot 处保留 once() 已写入的 fallback（webp 校验与
    // 降级标注依赖该标记）。
    final src = _src('browser/browser_service_eval_media.dart');
    final i = src.indexOf('final retried = await once();');
    expect(i, greaterThanOrEqualTo(0));
    final win = src.substring(i, i + 600);
    expect(
      win.contains('fallback: snap.fallback'),
      isTrue,
      reason: '重试重建 ShotSnapshot 须保留 fallback 标记',
    );
  });

  test('A3-7 detach 处理摘除 _sessionsFetchEnabled（源码口径）', () {
    // 去重集为私有字段且无只读钩子，行为不可直读；源码口径断言 detach
    // 分支同步摘除（worker/OOPIF 密集长会话该 Set 无界增长）。
    final src = _src('browser/browser_service_nav_events.dart');
    final i = src.indexOf('void _onDetachedFromTarget(');
    expect(i, greaterThanOrEqualTo(0));
    final win = src.substring(i, i + 800);
    expect(
      win.contains('_sessionsEnabled.remove(sid)'),
      isTrue,
      reason: '既有 enable 去重集摘除不回归',
    );
    expect(
      win.contains('_sessionsFetchEnabled.remove(sid)'),
      isTrue,
      reason: 'A3-7：detach 须同步摘除 Fetch enable 去重集',
    );
  });

  test('A3-8 Console.messageAdded 处理器无内层 sid/pageUrl 遮蔽声明（源码口径）', () {
    // 遮蔽声明与外层同源推导，行为等价难区分（防的是随改动漂移两处口径），
    // 源码口径直接锁定：分支窗口内不得再次声明 sid/pageUrl。
    final src = _src('browser/browser_service_cdp_handler.dart');
    final i = src.indexOf("method == 'Console.messageAdded'");
    expect(i, greaterThanOrEqualTo(0));
    final end = src.indexOf("method == 'Log.entryAdded'", i);
    expect(end, greaterThan(i));
    final win = src.substring(i, end);
    expect(
      win.contains('final sid'),
      isFalse,
      reason: '内层重复声明 sid 会遮蔽方法入口统一解析（Fix-N4 会话归因）',
    );
    expect(
      win.contains('final pageUrl'),
      isFalse,
      reason: '内层重复声明 pageUrl 会遮蔽外层会话归因回退',
    );
  });
}
