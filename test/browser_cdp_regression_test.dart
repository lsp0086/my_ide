// 自研浏览器/computer-use/ACP 缺陷回归（门禁晚到覆盖、新开页不导航、
// 右键静默左键、cookie 会话值明文、子会话上下文混写、trace 收尾、
// open 回滚残留、ACP id:null、SSRF、auth 子会话、重复 insight、
// waitForValue 穿透、崩溃清理）。
// 全部走本机回环 fake DevTools / recorder / 测试钩子，不启动真实 Chrome。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/acp/acp_agent_server.dart';
import 'package:my_ide/ai/acp/acp_jsonrpc.dart';
import 'package:my_ide/ai/agent_browser_tools.dart';
import 'package:my_ide/ai/agent_computer_tools.dart';
import 'package:my_ide/ai/url_fetch_policy.dart';
import 'package:my_ide/browser/browser_console.dart';
import 'package:my_ide/browser/browser_service.dart';
import 'package:my_ide/browser/chrome_cdp.dart';
import 'package:my_ide/diagnostics/app_logger.dart';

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

/// 门禁恒放行策略（不触真实 DNS）。
class _AllowAllPolicy extends UrlFetchPolicy {
  @override
  Future<String?> rejectResolved(Uri uri) async => null;

  @override
  Future<List<InternetAddress>?> lookupChecked(String host) async => null;
}

/// 可控门禁：a.test 的 DNS 校验挂起至 [gate] 结算（C2 慢拒绝晚到场景）。
class _HangingGatePolicy extends _AllowAllPolicy {
  _HangingGatePolicy(this.gate);
  final Completer<String?> gate;

  @override
  Future<String?> rejectResolved(Uri uri) async {
    if (uri.host == 'a.test') return gate.future;
    return null;
  }
}

/// 内嵌视图桩：onConsole 流可编程注入 nav 事件（C2 内嵌监听同型场景）。
class _FakeEmbedded implements EmbeddedView {
  final _ctrl = StreamController<BrowserConsoleEntry>.broadcast();

  void emitNav(String url) => _ctrl.add(
    BrowserConsoleEntry(type: 'nav', message: 'nav', url: url),
  );

  @override
  Future<void> open(String url) async {}

  @override
  Future<String> eval(String js) async => '';

  @override
  Future<String> renderedText(int maxChars) async => 'page text';

  @override
  Stream<BrowserConsoleEntry> get onConsole => _ctrl.stream;

  @override
  Future<void> dispose() async {
    try {
      await _ctrl.close();
    } catch (_) {}
  }
}

/// 本机回环假 DevTools：/json/version + /json/list + ws 信令桩。
/// 全部带 id 请求记录到 [sent] 并按 [onMessage] 回包；[pushEvent] 可向
/// 全部活动连接注入 CDP 事件（经真实 client 事件流进 handleCdpEvent）。
class _FakeDevTools {
  late HttpServer server;
  final List<WebSocket> _socks = [];
  final List<Map<String, dynamic>> sent = [];
  // 收到的 HTTP 请求条数（C10：探活须在门禁复核之后）。
  int httpRequests = 0;
  Map<String, dynamic>? Function(Map<String, dynamic> msg) onMessage = (_) =>
      null;
  // /json/list 动态条目（createTarget 后模拟真实列表出现新页）。
  List<Map<String, dynamic>> targets = [
    {
      'id': 't1',
      'type': 'page',
      'url': 'https://a.test/',
      'webSocketDebuggerUrl': '',
    },
  ];

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    final wsBase = 'ws://127.0.0.1:${server.port}';
    for (final t in targets) {
      t['webSocketDebuggerUrl'] = '$wsBase/devtools/page/${t['id']}';
    }
    server.listen((req) async {
      httpRequests++;
      if (req.uri.path == '/json/version') {
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({
            'webSocketDebuggerUrl': '$wsBase/devtools/page/t1',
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

  int countOf(String method) => sent.where((m) => m['method'] == method)
      .length;

  Map<String, dynamic>? firstOf(String method) {
    for (final m in sent) {
      if (m['method'] == method) return m;
    }
    return null;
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

/// 外部端点装配：attachExternal 让 _buildCdpLocked 走 external 分支建连
/// （事件订阅经真实 client 激活），不起本地 Chrome。
class _ExternalRig {
  late _FakeDevTools srv;
  late BrowserService svc;
  late AgentBrowserTools tools;

  Future<_ExternalRig> start({_AllowAllPolicy? policy}) async {
    srv = _FakeDevTools();
    srv.onMessage = (msg) => {'id': msg['id'], 'result': const {}};
    await srv.start();
    svc = BrowserService(policy: policy ?? _AllowAllPolicy());
    await svc.attachExternal(endpoint: srv.httpUri.toString());
    // 预热：attachExternal 只设端点不建连，首次读路径才 _buildCdpLocked
    // 挂事件订阅——先触发一次，事件注入（pushEvent）才有活连接可达。
    await svc.evaluate('1');
    // currentUrl 非空基线（工具层未开页守卫用），经主导航事件同口径落盘。
    svc.handleMainNavEventForTest('Page.frameNavigated', {
      'frame': {'id': 'main', 'url': 'https://a.test/'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));
    tools = AgentBrowserTools(service: svc);
    return this;
  }

  Future<void> stop() async {
    await tools.dispose();
    await srv.stop();
  }
}

Future<void> _pump([int ms = 30]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

/// 有界等待条件成立（ws 事件/enable 队列在负载下投递延迟的确定性收敛）。
Future<void> _waitFor(bool Function() cond, {int timeoutMs = 3000}) async {
  for (var i = 0; i < timeoutMs && !cond(); i += 20) {
    await _pump(20);
  }
}

void main() {
  group('导航门禁与多标签', () {
    test('主导航门禁拒绝晚到不覆盖新页真址与拦截标记', () async {
      // 复现：A(seq1) 过门禁挂起（慢 DNS），B(seq2) 先落地，A 拒绝后到——
      // 此前拒绝分支无 seq 守卫，_currentUrl/_urlBlocked 被写回 A。
      final gate = Completer<String?>();
      final srv = _FakeDevTools();
      await srv.start();
      final svc = BrowserService(policy: _HangingGatePolicy(gate));
      try {
        svc.handleMainNavEventForTest('Page.frameNavigated', {
          'frame': {'id': 'main', 'url': 'https://a.test/'},
        });
        await _pump();
        svc.handleMainNavEventForTest('Page.frameNavigated', {
          'frame': {'id': 'main', 'url': 'https://b.test/'},
        });
        await _pump();
        expect(svc.currentUrl, 'https://b.test/', reason: 'B 先落地');
        gate.complete('拒绝私网地址：10.0.0.5');
        await _pump();
        expect(svc.currentUrl, 'https://b.test/', reason: '拒绝晚到不得覆盖新页真址');
        expect(svc.urlBlocked, isFalse, reason: '拦截标记不得被晚到拒绝写回');
        expect(
          svc.console.entries.any((e) => e.message.contains('被门禁拒绝')),
          isTrue,
          reason: '拒绝证据仍须可查（url 归因本导航）',
        );
      } finally {
        await svc.dispose();
        await srv.stop();
      }
    });

    test('内嵌导航门禁拒绝晚到不覆盖新页真址', () async {
      final gate = Completer<String?>();
      final srv = _FakeDevTools();
      await srv.start();
      final embedded = _FakeEmbedded();
      final svc = BrowserService(
        embedded: embedded,
        policy: _HangingGatePolicy(gate),
      );
      // 内嵌 nav 监听须经 attachEmbedded 订阅（lib 内构造器不自动挂）。
      svc.attachEmbedded(embedded);
      try {
        embedded.emitNav('https://a.test/');
        await _pump();
        embedded.emitNav('https://b.test/');
        await _pump();
        expect(svc.currentUrl, 'https://b.test/');
        gate.complete('拒绝私网地址：10.0.0.5');
        await _pump();
        expect(svc.currentUrl, 'https://b.test/', reason: '内嵌拒绝晚到同口径');
        expect(svc.urlBlocked, isFalse);
      } finally {
        await svc.dispose();
        await srv.stop();
      }
    });

    test('新开标签页对建成 target 下发 Page.navigate 且切页后真址一致', () async {
      final rig = await _ExternalRig().start();
      try {
        // createTarget 到达时把带真址的 t2 挂进 /json/list（模拟真实列表）。
        rig.srv.onMessage = (msg) {
          if (msg['method'] == 'Target.createTarget') {
            rig.srv.targets.add({
              'id': 't2',
              'type': 'page',
              'url': 'https://b.test/page',
              'webSocketDebuggerUrl':
                  'ws://127.0.0.1:${rig.srv.server.port}/devtools/page/t2',
            });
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
        // 建成后必须显式导航：attach→navigate（子会话信封）→detach。
        expect(rig.srv.countOf('Target.attachToTarget'), 1);
        final nav = rig.srv.firstOf('Page.navigate');
        expect(nav, isNotNull, reason: '新开标签页须对该 target 下发 Page.navigate');
        expect(nav!['sessionId'], 'sid-2', reason: 'flatten 子会话信封路由');
        expect((nav['params'] as Map)['url'], 'https://b.test/page');
        expect(rig.srv.countOf('Target.detachFromTarget'), 1, reason: '用完即 detach');
        // 预填缓存仅在已导航时成立。
        expect(
          rig.svc.discoveredTargetsForTest()['t2']?['url'],
          'https://b.test/page',
        );
        // 切入新页：live 条目已是真址，免导航分支按 URL 一致收敛。
        final outcome = await rig.svc.switchTarget('t2');
        expect(outcome.name, 'switched');
        expect(rig.svc.currentUrl, 'https://b.test/page');
      } finally {
        await rig.stop();
      }
    });

    test('C9：createTarget 失败回收已建独立浏览器上下文', () async {
      // 复现：createBrowserContext 成功后 createTarget 抛错——上下文归属
      // 记入 _contextByTarget 的时机在 target 建成后，target 未建成无人
      // 回收，必须显式 disposeBrowserContext。
      final rig = await _ExternalRig().start();
      try {
        rig.srv.onMessage = (msg) {
          if (msg['method'] == 'Target.createBrowserContext') {
            return {
              'id': msg['id'],
              'result': {'browserContextId': 'ctx-9'},
            };
          }
          if (msg['method'] == 'Target.createTarget') {
            return {
              'id': msg['id'],
              'error': {'code': -32000, 'message': 'boom'},
            };
          }
          return {'id': msg['id'], 'result': const {}};
        };
        await expectLater(
          rig.svc.openInNewTab('https://b.test/', newContext: true),
          throwsA(isA<StateError>()),
        );
        await _waitFor(
          () => rig.srv.sent
              .any((m) => m['method'] == 'Target.disposeBrowserContext'),
        );
        final disposes = rig.srv.sent
            .where((m) => m['method'] == 'Target.disposeBrowserContext')
            .toList();
        expect(disposes, hasLength(1));
        expect(
          (disposes.single['params'] as Map)['browserContextId'],
          'ctx-9',
          reason: 'C9：createTarget 失败路径必须回收独立上下文',
        );
      } finally {
        await rig.stop();
      }
    });

    test('C11：closeTarget 无返回值 success 判定死代码已删（源码口径）', () async {
      // closeTarget 失败走 send 抛错（error 响应），r['success'] 永不为
      // false——该判定与其配套的'拒绝关闭' catch 特例均为死代码。
      final src = _lib('browser/browser_service.dart');
      expect(src.contains("r['success'] == false"), isFalse);
      expect(src.contains('拒绝关闭 target'), isFalse);
    });

    test('C15 对照：CDP 通道 open 输出仍标注已注入凭据', () async {
      final rig = await _ExternalRig().start();
      AgentBrowserTools? tools;
      try {
        rig.srv.onMessage = (msg) {
          if (msg['method'] == 'Page.navigate') {
            // commit 档等待器凭主帧 frameNavigated 收敛。
            rig.srv.pushEvent({
              'method': 'Page.frameNavigated',
              'params': {
                'frame': {'id': 'main', 'url': 'https://a.test/'},
              },
            });
          }
          return {'id': msg['id'], 'result': const {}};
        };
        tools = AgentBrowserTools(service: rig.svc);
        final r = await tools.execute('browser_open', {
          'url': 'https://a.test/',
          'waitUntil': 'commit',
          'basicAuthUser': 'u',
          'basicAuthPassword': 'p',
        });
        expect(r.ok, isTrue);
        // 外部 attach 传输的 via 带 (external) 后缀（G-B12 口径，status 同源）；
        // 断言只锁 CDP 通道本体与注入语义，不锁后缀。
        expect(r.output, contains('（通道：cdp'));
        expect(
          r.output,
          contains('（已按 origin 注入 Basic 认证凭据）'),
          reason: 'C15：CDP 通道注入语义不回归',
        );
      } finally {
        await tools?.dispose();
        await rig.stop();
      }
    });

    test('C5：switchTarget readyState 探测失败保持 loaded 语义不误标 half', () async {
      // 复现：免导航分支的 readyState 探测一失败即判未完成——目标页实际
      // 完好（只是 evaluate 受传输/执行抖动影响），status 误报 half，
      // 后续读页全部走半成品口径。
      final srv = _FakeDevTools();
      srv.onMessage = (msg) {
        if (msg['method'] == 'Runtime.evaluate') {
          final expr = '${(msg['params'] as Map?)?['expression'] ?? ''}';
          if (expr.contains('readyState')) {
            // 协议错误 → CdpClient.send 抛错 → 探测失败（非 'loading'）。
            return {
              'id': msg['id'],
              'error': {'code': -32000, 'message': 'probe boom'},
            };
          }
          return {
            'id': msg['id'],
            'result': {'result': {'type': 'number', 'value': 1}},
          };
        }
        return {'id': msg['id'], 'result': const {}};
      };
      await srv.start();
      // 内嵌通道先打开：_lastLoaded 基线 = true（renderedText 稳定非空）。
      final svc = BrowserService(embedded: _FakeEmbedded(), policy: _AllowAllPolicy());
      try {
        await svc.open('https://a.test/');
        expect(svc.status()['half'], isFalse, reason: '基线：内嵌页已加载');
        // 切到 external CDP 端点：t1 的 url 与当前页一致 → 免导航探测分支。
        await svc.attachExternal(endpoint: srv.httpUri.toString());
        await svc.evaluate('1');
        final outcome = await svc.switchTarget('t1');
        expect(outcome.name, 'switched');
        expect(
          svc.status()['half'],
          isFalse,
          reason: 'C5：探测失败保持切换前 loaded 语义，不得假阴性误标 half',
        );
      } finally {
        await svc.dispose();
        await srv.stop();
      }
    });

    test('C5 语义保留：readyState=loading 仍如实标 half', () async {
      // 探测本身成功且页面确实在加载：仍须如实标 half（修复不得把
      // "失败保持" 扩大成 "永不标 half"）。
      final srv = _FakeDevTools();
      srv.onMessage = (msg) {
        if (msg['method'] == 'Runtime.evaluate') {
          final expr = '${(msg['params'] as Map?)?['expression'] ?? ''}';
          if (expr.contains('readyState')) {
            return {
              'id': msg['id'],
              'result': {
                'result': {'type': 'string', 'value': 'loading'},
              },
            };
          }
          return {
            'id': msg['id'],
            'result': {'result': {'type': 'number', 'value': 1}},
          };
        }
        return {'id': msg['id'], 'result': const {}};
      };
      await srv.start();
      final svc = BrowserService(embedded: _FakeEmbedded(), policy: _AllowAllPolicy());
      try {
        await svc.open('https://a.test/');
        await svc.attachExternal(endpoint: srv.httpUri.toString());
        await svc.evaluate('1');
        await svc.switchTarget('t1');
        expect(
          svc.status()['half'],
          isTrue,
          reason: 'C5：readyState=loading 是真实半成品，须如实透出',
        );
      } finally {
        await svc.dispose();
        await srv.stop();
      }
    });
  });

  group('computer 点击动词', () {
    test('右键/中键/默认点击映射 cliclick 对应动词', () async {
      // cliclick 动词：left→c: right→rc: middle→mc:。此前恒 c:，
      // right/middle 在 cliclick 可用时静默执行左键。
      expect(
        AgentComputerTools.cliclickClickVerbForTest('right'),
        'rc',
      );
      expect(
        AgentComputerTools.cliclickClickVerbForTest('middle'),
        'mc',
      );
      expect(AgentComputerTools.cliclickClickVerbForTest('left'), 'c');
      expect(AgentComputerTools.cliclickClickVerbForTest(''), 'c');
      if (!Platform.isMacOS) return; // recorder 断言仅 macOS 分支可跑。
      // 第8轮-A3：本用例专测 cliclick 动词映射（calls.last 口径），
      // 关闭动作后自动截图以免 screencapture 进入调用序列。
      final tools = AgentComputerTools()..autoShotAfterAction = false;
      final calls = <(String, List<String>)>[];
      tools.runOverrideForTest = (exe, args, {timeout = const Duration(seconds: 15)}) async {
        calls.add((exe, args));
        return (exitCode: 0, out: '', err: '');
      };
      try {
        await tools.execute('computer_click', {'x': 300, 'y': 400, 'button': 'right'});
        expect(calls.last.$1, 'cliclick');
        expect(calls.last.$2, ['rc:300,400'], reason: '右键须 rc:');
        await tools.execute('computer_click', {'x': 300, 'y': 400, 'button': 'middle'});
        expect(calls.last.$2, ['mc:300,400'], reason: '中键须 mc:');
        await tools.execute('computer_click', {'x': 300, 'y': 400});
        expect(calls.last.$2, ['c:300,400'], reason: '默认左键 c:');
      } finally {
        tools.runOverrideForTest = null;
      }
    });
  });

  group('cookie 会话值脱敏', () {
    test('browser_cookies get 输出统一掩码不回显会话明文', () async {
      final srv = _FakeDevTools();
      srv.onMessage = (msg) {
        // GB6：cookie 读已迁 Storage.getCookies（Network.getCookies 弃用）。
        if (msg['method'] == 'Storage.getCookies') {
          return {
            'id': msg['id'],
            'result': {
              'cookies': [
                {
                  'name': 'sessionid',
                  'value': 'S3cr3tValue',
                  'domain': '.a.test',
                  'path': '/',
                  'session': true,
                },
                {
                  'name': 'JSESSIONID',
                  'value': 'abc123defghijk',
                  'domain': '.a.test',
                  'path': '/',
                },
                {
                  'name': 'tiny',
                  'value': 'ab',
                  'domain': '.a.test',
                  'path': '/',
                },
              ],
            },
          };
        }
        return {'id': msg['id'], 'result': const {}};
      };
      await srv.start();
      final svc = BrowserService(policy: _AllowAllPolicy());
      final c = await CdpClient.connect(srv.httpUri);
      svc.attachCdpForTest(c);
      final tools = AgentBrowserTools(service: svc);
      try {
        final r = await tools.execute('browser_cookies', {
          'action': 'get',
          'url': 'https://a.test/',
        });
        expect(r.ok, isTrue);
        expect(r.output, isNot(contains('S3cr3tValue')), reason: '会话值明文不得回显');
        expect(r.output, contains('sessionid=S3cr***11'), reason: '前4字符+***+原长');
        expect(r.output, isNot(contains('abc123defghijk')));
        expect(r.output, contains('JSESSIONID=abc1***14'));
        expect(r.output, isNot(contains('tiny=ab;')), reason: '短值全掩码');
        expect(r.output, contains('tiny=***2'));
      } finally {
        await tools.dispose();
        await c.close();
        await srv.stop();
      }
    });

    test('日志脱敏清单覆盖会话系键', () {
      // app_logger 引号形态键清单补 sessionid/JSESSIONID/PHPSESSID/
      // connect.sid——浏览器链路 JSON 回显带会话键值此前原样落盘。
      final a = AppLogger.redactSensitiveText('{"sessionid":"S3cr3tValue"}');
      expect(a, isNot(contains('S3cr3tValue')));
      final b = AppLogger.redactSensitiveText('{"JSESSIONID":"abc123def"}');
      expect(b, isNot(contains('abc123def')));
      final c = AppLogger.redactSensitiveText('{"PHPSESSID":"xyzsecret99"}');
      expect(c, isNot(contains('xyzsecret99')));
      final d = AppLogger.redactSensitiveText('{"connect.sid":"s%3Aabc12345"}');
      expect(d, isNot(contains('s%3Aabc12345')));
      // 既有键不回归。
      final e = AppLogger.redactSensitiveText('{"refresh_token":"rt-123456"}');
      expect(e, isNot(contains('rt-123456')));
    });
  });

  group('子会话上下文与 eval 域', () {
    test('子会话同号 contextId 不入主表且 eval 仍走主会话上下文', () async {
      final rig = await _ExternalRig().start();
      try {
        // 子会话（OOPIF）attach + 同号 ctx '1'：不得混写主表。
        rig.srv.pushEvent({
          'method': 'Target.attachedToTarget',
          'params': {
            'sessionId': 's1',
            'targetInfo': {'url': 'https://oo.test/frame'},
          },
        });
        await _pump();
        // 子会话同号 ctx '1'：不得混写主表；主会话同号 ctx '1'：正常入表。
        rig.srv.pushEvent({
          'method': 'Runtime.executionContextCreated',
          'sessionId': 's1',
          'params': {
            'context': {
              'id': 1,
              'uniqueContextId': 'u-child',
              'origin': 'https://oo.test/',
              'auxData': {'frameId': 'f-child'},
            },
          },
        });
        rig.srv.pushEvent({
          'method': 'Runtime.executionContextCreated',
          'params': {
            'context': {
              'id': 1,
              'uniqueContextId': 'u-main',
              'origin': 'https://a.test/',
              'auxData': {'frameId': 'f-main'},
            },
          },
        });
        await _waitFor(() => rig.svc.contextUrlsForTest()['1'] != null);
        final ctxs = rig.svc.contextUrlsForTest();
        expect(
          ctxs['1'],
          'https://a.test/',
          reason: '子会话同号 ctx 不得覆盖主会话登记',
        );
        // eval(contextId:1) 走主连接（无 sessionId 信封），凭主会话
        // uniqueContextId 定域。
        await rig.svc.evaluate('1+1', contextId: 1);
        final evals = rig.srv.sent
            .where((m) => m['method'] == 'Runtime.evaluate')
            .where((m) => (m['params'] as Map)['expression'] == '1+1')
            .toList();
        expect(evals, hasLength(1));
        expect(evals.single.containsKey('sessionId'), isFalse,
            reason: 'eval 须走主会话连接');
        expect((evals.single['params'] as Map)['contextId'], 1);
        expect(
          (evals.single['params'] as Map)['uniqueContextId'],
          'u-main',
          reason: '不得用子会话 uniqueContextId 错域执行',
        );
      } finally {
        await rig.stop();
      }
    });
  });

  group('trace 采集收尾', () {
    test('mixed 模式 traceEnd 停采并关闭流句柄', () async {
      // 复现：stream 起采 + dataCollected 也有累积（老内核混合形态）——
      // 此前 Tracing.end 不发、tracingComplete 的 stream 句柄永不关闭。
      final rig = await _ExternalRig().start();
      try {
        await rig.svc.traceStart();
        rig.srv.pushEvent({
          'method': 'Tracing.dataCollected',
          'params': {
            'value': [
              {'name': 'RunTask', 'cat': 'devtools.timeline', 'ts': 1000, 'dur': 60000},
            ],
          },
        });
        await _pump();
        rig.svc.tracingCompleteForTest({'stream': 'h1'});
        final out = await rig.svc.traceEnd();
        expect(rig.srv.countOf('Tracing.end'), greaterThanOrEqualTo(1),
            reason: 'mixed 分支须停采');
        final close = rig.srv.firstOf('IO.close');
        expect(close, isNotNull, reason: 'stream 句柄须 IO.close 释放');
        expect((close!['params'] as Map)['handle'], 'h1');
        final parsed = jsonDecode(out) as Map<String, dynamic>;
        expect((parsed['traceEvents'] as List), hasLength(1),
            reason: '累积事件为数据源，不受流路径影响');
      } finally {
        await rig.stop();
      }
    });

    test('流式句柄未到达时 trace 输出标注 streamLost', () async {
      final rig = await _ExternalRig().start();
      try {
        await rig.svc.traceStart();
        // 不灌事件、不发 tracingComplete：2s 窗错过句柄即整条流数据不可得。
        final out = await rig.svc.traceEnd();
        final parsed = jsonDecode(out) as Map<String, dynamic>;
        expect(parsed['traceEvents'], isEmpty);
        final meta = parsed['metadata'] as Map<String, dynamic>?;
        expect(meta, isNotNull, reason: '须带降级标注供区分"无事件"与"丢失"');
        expect(meta!['streamLost'], isTrue);
      } finally {
        await rig.stop();
      }
    });

    test('C1 回归：tracingComplete 在 Tracing.end 之后异步到达（真实事件路径）',
        () async {
      // 复现：纯流模式下 traceEnd 曾在 Tracing.end 之前把
      // _traceStreamHandleReady 置 null，真实 Chrome 的 tracingComplete
      // 必然后到——handler 侧找不到等待者，流路径恒 2s 超时判丢。
      final rig = await _ExternalRig().start();
      try {
        // IO.read 回一段带 2 条事件的 trace 原文（eof 收束）。
        rig.srv.onMessage = (msg) {
          if (msg['method'] == 'IO.read') {
            final traceJson = jsonEncode({
              'traceEvents': [
                {'name': 'RunTask', 'ph': 'X', 'ts': 100, 'dur': 50},
                {'name': 'Paint', 'ph': 'X', 'ts': 160, 'dur': 10},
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
        await rig.svc.traceStart();
        // traceEnd 先发 Tracing.end，事件后到（pushEvent 异步投递）。
        final fut = rig.svc.traceEnd();
        for (var i = 0; i < 200 && rig.srv.countOf('Tracing.end') == 0; i++) {
          await _pump(10);
        }
        rig.srv.pushEvent({
          'method': 'Tracing.tracingComplete',
          'params': {'stream': 'h-late'},
        });
        final out = await fut;
        final parsed = jsonDecode(out) as Map<String, dynamic>;
        expect(
          parsed['metadata'],
          isNull,
          reason: 'C1：句柄后到也必须收到流数据，不得标 streamLost',
        );
        expect(
          (parsed['traceEvents'] as List),
          hasLength(2),
          reason: 'C1：流路径 traceEvents 非空',
        );
        // 读完 eof 后 IO.close 释放句柄（不泄漏）。
        final close = rig.srv.firstOf('IO.close');
        expect(close, isNotNull, reason: '读完必须 IO.close 释放句柄');
        expect((close!['params'] as Map)['handle'], 'h-late');
      } finally {
        await rig.stop();
      }
    });

    test('C5 回归：tracingComplete 晚于 2s 等待窗到达，晚到路径补 IO.close',
        () async {
      // 复现：流式 trace 的 tracingComplete 晚于 traceEnd 的 2s 等待窗——
      // 等待者已置空（_traceStreaming=false）后事件到达不再结算，IO 流
      // 句柄永不 IO.close 即泄漏。
      final rig = await _ExternalRig().start();
      try {
        await rig.svc.traceStart();
        // 不灌事件、不发 tracingComplete：2s 窗错过句柄 → streamLost。
        final out = await rig.svc.traceEnd();
        final parsed = jsonDecode(out) as Map<String, dynamic>;
        expect(((parsed['metadata'] as Map?) ?? const {})['streamLost'], isTrue);
        final before = rig.srv.countOf('IO.close');
        // 等待窗已过（等待者已置空）后 tracingComplete 才到：晚到路径补关。
        rig.srv.pushEvent({
          'method': 'Tracing.tracingComplete',
          'params': {'stream': 'h-after-window'},
        });
        await _waitFor(() => rig.srv.countOf('IO.close') > before);
        final close = rig.srv.sent
            .where((m) => m['method'] == 'IO.close')
            .toList()
            .last;
        expect(
          (close['params'] as Map)['handle'],
          'h-after-window',
          reason: 'C5：晚到 tracingComplete 的流句柄也须 IO.close（幂等）',
        );
      } finally {
        await rig.stop();
      }
    });
  });

  group('open 失败回滚与进程退出清理', () {
    test('open 失败回滚清空失败窗口内的在途与归因表', () async {
      // 复现：open 发起即清 4 张归因表，失败窗口内新导航写入的条目此前
      // 在回滚后残留，以旧页身份错误归因（迟到 loadingFailed 回查命中）。
      final srv = _FakeDevTools();
      late BrowserService svc;
      srv.onMessage = (msg) {
        if (msg['method'] == 'Page.navigate') {
          // 模拟失败导航窗口内的 requestWillBeSent（清缓冲后写入在途表）。
          svc.registerInflightForTest('r2', 'https://b.test/x');
          return {
            'id': msg['id'],
            'result': {'errorText': 'net::ERR_NAME_NOT_RESOLVED'},
          };
        }
        return {'id': msg['id'], 'result': const {}};
      };
      await srv.start();
      svc = BrowserService(policy: _AllowAllPolicy());
      final c = await CdpClient.connect(srv.httpUri);
      svc.attachCdpForTest(c);
      try {
        svc.registerInflightForTest('r1', 'https://a.test/old');
        svc.setExtraInfoForTest('r1', {'cors': {}});
        await expectLater(svc.open('https://b.test/'), throwsA(isA<StateError>()));
        expect(svc.currentUrl, isEmpty, reason: '失败回滚旧址');
        expect(
          svc.inflightUrlsForTest(),
          isEmpty,
          reason: '失败窗口写入的 r2 不得以旧页身份残留',
        );
        expect(svc.extraInfoForTest('r1'), isNull);
        // 源码口径：_restorePageBuffers 对齐 clearPageBuffers 清 4 表。
        final src = _lib('browser/browser_service.dart');
        final fn = src.indexOf('void _restorePageBuffers(');
        expect(fn, greaterThanOrEqualTo(0));
        final body = src.substring(fn, fn + 4000);
        for (final field in const [
          '_inflightRequests.clear()',
          '_extraInfoByReq.clear()',
          '_docUrlByReq.clear()',
          '_requestUrlTombs.clear()',
        ]) {
          expect(body.contains(field), isTrue, reason: '回滚须清 $field');
        }
      } finally {
        await svc.dispose();
        await c.close();
        await srv.stop();
      }
    });

    test('Chrome 进程退出清空上下文归属与下载目录', () async {
      final srv = _FakeDevTools();
      srv.onMessage = (msg) => {'id': msg['id'], 'result': const {}};
      await srv.start();
      final svc = BrowserService(policy: _AllowAllPolicy());
      final c = await CdpClient.connect(srv.httpUri);
      svc.attachCdpForTest(c);
      try {
        await svc.setDownloadDir('downloads');
        expect(svc.downloadDirForTest, 'downloads');
        svc.registerContextForTargetForTest('t2', 'ctx-9');
        expect(svc.browserContextIdForTarget('t2'), 'ctx-9');
        svc.notifyChromeExitedForTest();
        expect(svc.browserContextIdForTarget('t2'), isNull,
            reason: '死 ctx 映射须随进程退出清空');
        for (var i = 0;
            i < 100 && svc.downloadDirForTest.isNotEmpty;
            i++) {
          await _pump(20);
        }
        expect(svc.downloadDirForTest, isEmpty,
            reason: '复位后不得按旧目录拼下载路径');
      } finally {
        await svc.dispose();
        await c.close();
        await srv.stop();
      }
    });

    test('A6 拦截去重表随连接复位清空：重连同号请求照常受理', () async {
      // 复现：_pausedHandledRequestIds/_interceptionDeadRequestIds 键为
      // requestId，重连后 Chrome 侧重新自增可与旧页碰撞——已受理表残留
      // 使同号 requestPaused 被当"已受理"跳过，页面永久 paused 挂死。
      final srv = _FakeDevTools();
      srv.onMessage = (msg) => {'id': msg['id'], 'result': const {}};
      await srv.start();
      final svc = BrowserService(policy: _AllowAllPolicy());
      final c = await CdpClient.connect(srv.httpUri);
      svc.attachCdpForTest(c);
      try {
        // 同号 requestId '9'：受理后进已受理表。
        svc.handleRequestPausedForTest(const {
          'method': 'Fetch.requestPaused',
          'params': {
            'requestId': '9',
            'request': {'url': 'https://a.test/x'},
          },
        });
        expect(svc.pausedHandledRequestIdsForTest, contains('9'));
        // 迟到终态：进死亡表。
        svc.markInterceptionDeadForTest('7');
        expect(svc.interceptionDeadRequestIdsForTest, contains('7'));
        // 连接复位：两表随代清空。
        await svc.resetCdpForTest();
        expect(svc.pausedHandledRequestIdsForTest, isEmpty,
            reason: '已受理表必须随连接复位清空');
        expect(svc.interceptionDeadRequestIdsForTest, isEmpty,
            reason: '死亡表必须随连接复位清空');
        // 重连后同号请求 '9' 照常受理（不再被残留表跳过导致挂死）。
        final c2 = await CdpClient.connect(srv.httpUri);
        svc.attachCdpForTest(c2);
        try {
          svc.handleRequestPausedForTest(const {
            'method': 'Fetch.requestPaused',
            'params': {
              'requestId': '9',
              'request': {'url': 'https://a.test/x'},
            },
          });
          expect(svc.pausedHandledRequestIdsForTest, contains('9'),
              reason: 'reset 清空后同号请求必须重新受理');
        } finally {
          await c2.close();
        }
      } finally {
        await svc.dispose();
        await c.close();
        await srv.stop();
      }
    });

    test('A7 open 失败连接真址已在错误页：复位连接不按旧址归因', () async {
      // 复现：open 失败无条件回滚 _currentUrl，但导航可能已被 Chrome
      // 受理（错误在 load/commit 等待段），连接真址已在错误页——回滚后
      // 按旧址归因新页，status/读写全部串页。修复后比对连接真址：失配
      // 即 _resetCdp（对齐 switchTarget R20-C2）。
      final srv = _FakeDevTools();
      var navCount = 0;
      srv.onMessage = (msg) {
        if (msg['method'] == 'Page.navigate') {
          navCount++;
          if (navCount == 1) {
            // 首次导航成功：推主帧 frameNavigated A（commit 档收敛）。
            srv.pushEvent(const {
              'method': 'Page.frameNavigated',
              'params': {
                'frame': {'id': 'main', 'url': 'https://a.test/'},
              },
            });
            return {'id': msg['id'], 'result': const {}};
          }
          // 第二次导航：Chrome 已受理但页面是错误页——先推主帧真址变更
          // （client targetUrl 跟随），响应带 errorText 使等待段立即判败。
          srv.pushEvent(const {
            'method': 'Page.frameNavigated',
            'params': {
              'frame': {'id': 'main', 'url': 'chrome-error://chromewebdata/'},
            },
          });
          return {
            'id': msg['id'],
            'result': {'errorText': 'net::ERR_NAME_NOT_RESOLVED'},
          };
        }
        return {'id': msg['id'], 'result': const {}};
      };
      await srv.start();
      final svc = BrowserService(policy: _AllowAllPolicy());
      final c = await CdpClient.connect(srv.httpUri);
      svc.attachCdpForTest(c);
      try {
        await svc.open('https://a.test/', waitUntil: 'commit');
        expect(svc.currentUrl, 'https://a.test/');
        final seqBefore = svc.buildSeqForTest;
        await expectLater(
          svc.open('https://b.test/', waitUntil: 'commit'),
          throwsA(isA<StateError>()),
        );
        expect(svc.currentUrl, 'https://a.test/', reason: '旧址回滚保持');
        expect(svc.buildSeqForTest, greaterThan(seqBefore),
            reason: '真址在错误页（非旧址非目标址）必须复位连接，'
                '下次读路径按真址对账');
      } finally {
        await svc.dispose();
        await c.close();
        await srv.stop();
      }
    });

    test('A8 末帧缓存按信封 sessionId 归属：主连接帧写入，子会话帧不覆盖', () async {
      // 复现：screencastFrame 归属判定读 params.sessionId（screencast 会话
      // id，恒非空）→ 末帧缓存永不写入，截图超时兜底死代码。修复后读
      // 事件信封 sessionId：主连接帧（信封无 id）写入缓存，子会话帧不覆盖。
      final srv = _FakeDevTools();
      srv.onMessage = (msg) => {'id': msg['id'], 'result': const {}};
      await srv.start();
      final svc = BrowserService(policy: _AllowAllPolicy());
      final c = await CdpClient.connect(srv.httpUri);
      svc.attachCdpForTest(c);
      try {
        await svc.startScreencast();
        // 主连接帧：params.sessionId='42'（screencast 会话 id 恒非空），
        // 信封无 sessionId。
        srv.pushEvent(const {
          'method': 'Page.screencastFrame',
          'params': {'data': 'QUJD', 'sessionId': '42'},
        });
        await _pump();
        expect(svc.lastScreencastFrameForTest, 'QUJD',
            reason: 'A8：主连接帧（信封无 sessionId）必须写末帧缓存');
        // ack 必须回（CDP 口径，否则 Chrome 只推首帧）——ack 用 params
        // screencast 会话 id，不受 A8 归属修复影响。
        expect(srv.countOf('Page.screencastFrameAck'), greaterThanOrEqualTo(1),
            reason: '主连接帧仍须逐帧 ack');
        // flatten 子会话帧：信封带 sessionId='s1'——不得覆盖主页末帧缓存。
        srv.pushEvent(const {
          'method': 'Page.screencastFrame',
          'sessionId': 's1',
          'params': {'data': 'REVG', 'sessionId': '99'},
        });
        await _pump();
        expect(svc.lastScreencastFrameForTest, 'QUJD',
            reason: '子会话帧不得覆盖主连接页末帧缓存');
      } finally {
        await svc.dispose();
        await c.close();
        await srv.stop();
      }
    });

    test('A9 健康探测超时不下结论：连接未复位、归因表保留', () async {
      // 复现：_ensureCdp 健康探测 evaluate 超时此前一律整连接复位并清空
      // 归因表，与心跳"忙页不下结论"口径冲突——忙页只是 JS 挤不进去，
      // socket 仍健康，复位反而打断在途请求归因。修复后超时仅清健康节流
      // 缓存跳过，socket 级错误才复位。
      final prevTimeout = BrowserService.healthProbeTimeoutForTest;
      BrowserService.healthProbeTimeoutForTest =
          const Duration(milliseconds: 300);
      final srv = _FakeDevTools();
      srv.onMessage = (msg) {
        // Runtime.evaluate 探测挂起不回包（忙页语义：socket 健康，仅 JS 忙）。
        if (msg['method'] == 'Runtime.evaluate') return null;
        return {'id': msg['id'], 'result': const {}};
      };
      await srv.start();
      final svc = BrowserService(policy: _AllowAllPolicy());
      final c = await CdpClient.connect(srv.httpUri);
      svc.attachCdpForTest(c);
      try {
        svc.registerInflightForTest('r1', 'https://a.test/x');
        final seqBefore = svc.buildSeqForTest;
        // 入口走 startScreencast：_ensureCdp 健康探测超时 → 修复后不复位，
        // 后续 startScreencast 照常完成（连接仍健康）。
        await svc.startScreencast();
        expect(svc.buildSeqForTest, seqBefore,
            reason: '忙页 evaluate 超时不得整连接复位（对齐心跳忙页不下结论）');
        expect(svc.inflightUrlsForTest(), contains('https://a.test/x'),
            reason: '归因表不得随误复位被清空');
      } finally {
        BrowserService.healthProbeTimeoutForTest = prevTimeout;
        await svc.dispose();
        await c.close();
        await srv.stop();
      }
    });
  });

  group('attach 与 auth 拦截', () {
    test('白名单域名解析私网时 attachExternal 被拒且不探活', () async {
      final srv = _FakeDevTools();
      srv.onMessage = (msg) => {'id': msg['id'], 'result': const {}};
      await srv.start();
      final svc = BrowserService(policy: _LiteralPrivatePolicy());
      try {
        // 白名单私网字面量 IP：基础策略 rejectLiteral 即拒（不触 DNS），
        // 门禁复核先于 /json/version 探活——服务端不得收到任何 HTTP 请求。
        await expectLater(
          svc.attachExternal(endpoint: 'http://10.0.0.5:9222'),
          throwsA(
            isA<StateError>().having(
              (e) => '$e',
              'message',
              contains('被门禁拒绝'),
            ),
          ),
        );
        expect(srv.httpRequests, 0, reason: '探活须在门禁复核之后');
        // 白名单域名（可解析到私网的 rebinding 形态）：拒绝同样来自门禁
        // 而非连接失败（此前该域名可 attach）。
        final svc2 = BrowserService(policy: _PrivateResolvePolicy());
        try {
          await expectLater(
            svc2.attachExternal(
              endpoint: 'http://dev.test:${srv.server.port}',
            ),
            throwsA(
              isA<StateError>().having(
                (e) => '$e',
                'message',
                contains('拒绝私网地址：10.0.0.5'),
              ),
            ),
          );
          expect(srv.httpRequests, 0);
        } finally {
          await svc2.dispose();
        }
      } finally {
        await svc.dispose();
        await srv.stop();
      }
    });

    test('auth-only 拦截向已存在子会话同步 Fetch.enable', () async {
      final srv = _FakeDevTools();
      srv.onMessage = (msg) => {'id': msg['id'], 'result': const {}};
      await srv.start();
      final svc = BrowserService(policy: _AllowAllPolicy());
      final c = await CdpClient.connect(srv.httpUri);
      svc.attachCdpForTest(c);
      try {
        // 先注册子会话（OOPIF），再配置凭据并激活 auth 拦截。
        svc.attachedToTargetForTest({
          'sessionId': 's1',
          'targetInfo': {'url': 'https://a.test/frame'},
        });
        await _pump();
        svc.setBasicAuth(
          username: 'u',
          password: 'p',
          url: 'https://a.test/',
        );
        await svc.enableAuthInterceptionForTest('https://a.test/x');
        bool hasChildEnable() => srv.sent.any(
          (m) => m['method'] == 'Fetch.enable' && m['sessionId'] == 's1',
        );
        await _waitFor(hasChildEnable);
        expect(hasChildEnable(), isTrue,
            reason: 'auth-only 拦截须向已 attach 子会话补 Fetch.enable');
      } finally {
        await svc.dispose();
        await c.close();
        await srv.stop();
      }
    });

    test('C10：连接未就绪时 auth 拦截激活优雅返回不抛 Null check', () async {
      // 复现：open 在 _ensureCdp 与 cdpAtNav 复检之间调用
      // _enableAuthInterceptionIfNeeded，窗口内并发 reset 置空 _cdp 即
      // `_cdp!` 抛 Null check，被上层吞成"打开失败"。空判优雅返回。
      final svc = BrowserService(policy: _AllowAllPolicy());
      try {
        svc.setBasicAuth(username: 'u', password: 'p', url: 'https://a.test/');
        // _cdp 为空（未建连）：此前抛 Null check，现应优雅返回。
        await svc.enableAuthInterceptionForTest('https://a.test/x');
        expect(
          svc.console.entries.any(
            (e) => e.message.contains('Null check'),
          ),
          isFalse,
        );
      } finally {
        await svc.dispose();
      }
    });

    test('建连守卫不释放复用句柄且 external 分支直连（源码口径）', () {
      // 复用路径（_chrome 非空）命中 buildGen/buildSeq 守卫时 session 即
      // _chrome 本尊——仅 !reuseSession（本次新 launch）才允许 dispose。
      final src = _lib('browser/browser_service.dart');
      final start = src.indexOf('Future<void> _buildCdpLocked(');
      expect(start, greaterThanOrEqualTo(0));
      final seg = src.substring(start, start + 7000);
      final reuseIdx = seg.indexOf('final reuseSession =');
      final mountIdx = seg.indexOf('_chrome = session;');
      expect(reuseIdx, greaterThanOrEqualTo(0));
      expect(mountIdx, greaterThan(reuseIdx));
      final guardSeg = seg.substring(reuseIdx, mountIdx);
      expect(
        'if (!reuseSession) {'.allMatches(guardSeg).length,
        2,
        reason: '两个 launch 后守卫（buildGen/buildSeq）都须以 !reuseSession 限定释放',
      );
      // external 分支不再包 try/catch(rethrow)。
      final extStart = seg.indexOf('if (external != null) {');
      final elseStart = seg.indexOf('} else {', extStart);
      final extSeg = seg.substring(extStart, elseStart);
      expect(extSeg.contains('rethrow'), isFalse,
          reason: 'external 直连分支的 catch(rethrow) 死代码须移除');
    });

    test('性能洞察分支无重复死代码（源码口径）', () {
      final src = _lib('ai/agent_browser_tools.dart');
      expect(
        "args['insight'] == true".allMatches(src).length,
        1,
        reason: 'insight 分支此前整段重复（死代码），须归一为 1',
      );
    });

    test('waitForValue 求值走穿透查询并保留裸查询兜底（源码口径）', () {
      final src = _lib('browser/browser_service.dart');
      const anchor = 'function pick(el){';
      final i = src.indexOf(anchor);
      expect(i, greaterThanOrEqualTo(0));
      final seg = src.substring(i, i + 900);
      expect(seg.contains('__pierceQuery(a.s)'), isTrue,
          reason: '注入 pierceHelperJs 的 waitForValue 须实际使用穿透查询');
      expect(seg.contains('document.querySelector(a.s)'), isTrue,
          reason: '未命中须退回裸查询（主文档用例行为不变）');
    });
  });

  group('ACP 畸形帧', () {
    test('id 为 null 的请求与响应帧不抛异常并回协议错误', () async {
      const bridge = _NoopBridge();
      final server = AcpAgentServer(bridge);
      // 请求 id:null：此前 `as Object` 抛 TypeError 绕过坏帧兜底。
      final r1 = await server.handleLine(
        '{"jsonrpc":"2.0","method":"initialize","id":null,"params":{}}',
      );
      expect(r1, isNotNull);
      expect(r1!['error'], isA<Map>(),
          reason: '畸形请求须回错误响应而非抛异常');
      expect((r1['error'] as Map)['code'], -32700);
      // 响应 id:null：无法回填在途请求，同样按坏帧口径回 -32700。
      final r2 = await server.handleLine(
        '{"jsonrpc":"2.0","id":null,"result":{"allowed":true}}',
      );
      expect(r2, isNotNull);
      expect((r2!['error'] as Map)['code'], -32700);
      // 纯坏帧兜底不回归。
      final r3 = await server.handleLine('not-json');
      expect((r3!['error'] as Map)['code'], -32700);
      // 正常帧不回归。
      final r4 = await server.handleLine(
        '{"jsonrpc":"2.0","method":"initialize","id":1,"params":{}}',
      );
      expect(r4, isNotNull);
      expect(r4!.containsKey('result'), isTrue);
      expect(
        (r4['result'] as Map)['protocolVersion'],
        AcpAgentServer.protocolVersion,
      );
      // parseLine 判 null id 归一 _Invalid（不抛）。
      expect(
        AcpFrames.invalidReasonOfLine(
          '{"jsonrpc":"2.0","method":"x","id":null}',
        ),
        isNotNull,
      );
    });
  });

  group('C 批次回归：会话归因/主帧登记/崩溃分发/队列短路/等待注入', () {
    test('C4：子会话 console 不凭 executionContextId 回查主会话 iframe URL',
        () async {
      final rig = await _ExternalRig().start();
      try {
        // 主会话登记 ctx 7 → 同源 iframe URL（此前子会话事件的回查污染源）。
        rig.srv.pushEvent({
          'method': 'Runtime.executionContextCreated',
          'params': {
            'context': {
              'id': 7,
              'uniqueContextId': 'u7',
              'origin': 'https://a.test/',
              'auxData': {'frameId': 'f-ifr', 'frameUrl': 'https://ifr.test/x'},
            },
          },
        });
        await _waitFor(() => rig.svc.contextUrlsForTest()['7'] != null);
        // 子会话（OOPIF）console：同号 executionContextId=7 且无 stack——
        // 修复前回查主表误归因主会话 iframe URL。
        rig.srv.pushEvent({
          'method': 'Runtime.consoleAPICalled',
          'sessionId': 's-sub',
          'params': {
            'type': 'log',
            'executionContextId': 7,
            'args': [
              {'value': 'from-oopif'},
            ],
          },
        });
        await _pump();
        final sub = rig.svc.console.entries
            .where((e) => e.message.contains('from-oopif'))
            .toList();
        expect(sub, hasLength(1));
        expect(
          sub.single.url,
          isNull,
          reason: 'C4：子会话事件不得凭主会话 ctx 表误归因 iframe URL',
        );
        // 对照：主会话同 ctx 事件仍经 ctx 表归因 iframe URL（语义不回归）。
        rig.srv.pushEvent({
          'method': 'Runtime.consoleAPICalled',
          'params': {
            'type': 'log',
            'executionContextId': 7,
            'args': [
              {'value': 'from-main'},
            ],
          },
        });
        await _pump();
        final main = rig.svc.console.entries
            .where((e) => e.message.contains('from-main'))
            .toList();
        expect(main, hasLength(1));
        expect(
          main.single.url,
          'https://ifr.test/x',
          reason: '主会话 ctx 回查归因保留',
        );
      } finally {
        await rig.stop();
      }
    });

    test('C15：非导航期 Inspector.targetCrashed 触发复位与 console 通知',
        () async {
      final rig = await _ExternalRig().start();
      try {
        final seqBefore = rig.svc.buildSeqForTest;
        rig.srv.pushEvent({'method': 'Inspector.targetCrashed'});
        await _waitFor(() => rig.svc.buildSeqForTest > seqBefore);
        expect(
          rig.svc.console.entries.any(
            (e) => e.message.contains('渲染器已崩溃'),
          ),
          isTrue,
          reason: 'C15：渲染器崩溃须进 console 通知 UI',
        );
      } finally {
        await rig.stop();
      }
    });

    test('C6：主帧 frameId 登记后 iframe hash 不再污染主 URL', () async {
      final srv = _FakeDevTools();
      srv.onMessage = (msg) {
        if (msg['method'] == 'Page.getFrameTree') {
          return {
            'id': msg['id'],
            'result': {
              'frameTree': {
                'frame': {'id': 'F-main', 'url': 'https://a.test/'},
              },
            },
          };
        }
        return {'id': msg['id'], 'result': const {}};
      };
      await srv.start();
      final svc = BrowserService(policy: _AllowAllPolicy());
      try {
        await svc.attachExternal(endpoint: srv.httpUri.toString());
        // 预热建连：external 分支 _currentUrl 为空走主动登记路径
        //（Page.getFrameTree → registerMainFrameId('F-main')）。
        await svc.evaluate('1');
        svc.handleMainNavEventForTest('Page.frameNavigated', {
          'frame': {'id': 'F-main', 'url': 'https://a.test/'},
        });
        await _pump();
        expect(svc.currentUrl, 'https://a.test/');
        // 同源 iframe hash（只有 frameId 无 parentId）：主帧已登记即不归因。
        svc.handleMainNavEventForTest('Page.navigatedWithinDocument', {
          'frameId': 'F-ifr',
          'url': 'https://a.test/#from-iframe',
        });
        await _pump();
        expect(
          svc.currentUrl,
          'https://a.test/',
          reason: 'C6：iframe hash 不得改写主 URL（waitForSelector 世代/归因）',
        );
        // 主帧自身 hash：正常归因。
        svc.handleMainNavEventForTest('Page.navigatedWithinDocument', {
          'frameId': 'F-main',
          'url': 'https://a.test/#top',
        });
        await _pump();
        expect(svc.currentUrl, 'https://a.test/#top');
        // CdpClient 纯函数口径：已登记主帧后同文档导航按 frameId 严格比对。
        expect(
          CdpClient.mainFrameNavigatedUrl({
            'method': 'Page.navigatedWithinDocument',
            'params': {'frameId': 'F-ifr', 'url': 'https://a.test/#x'},
          }, mainFrameId: 'F-main'),
          isNull,
        );
      } finally {
        await svc.dispose();
        await srv.stop();
      }
    });

    test('C7：targetInfoChanged 兜底先判真导航——同 origin 不清当页证据', () async {
      // 复现：bfcache 恢复时 targetInfoChanged 先于 frameNavigated 到达，
      // 兜底恒按整页导航（bfcache=false）清缓冲——同页 console/network
      // 证据丢失。修后 origin 未变按同页恢复同步。
      final rig = await _ExternalRig().start();
      try {
        // 当页已有证据。
        rig.srv.pushEvent({
          'method': 'Runtime.consoleAPICalled',
          'params': {
            'type': 'log',
            'args': [
              {'value': 'evidence-c7'},
            ],
          },
        });
        await _pump();
        expect(
          rig.svc.console.entries.any((e) => e.message.contains('evidence-c7')),
          isTrue,
        );
        // 同 origin 的 targetInfoChanged 兜底（bfcache/历史回退先到形态）。
        rig.srv.pushEvent({
          'method': 'Target.targetInfoChanged',
          'params': {
            'targetInfo': {'targetId': 't1', 'url': 'https://a.test/back'},
          },
        });
        await _pump();
        expect(rig.svc.currentUrl, 'https://a.test/back');
        expect(
          rig.svc.console.entries.any((e) => e.message.contains('evidence-c7')),
          isTrue,
          reason: 'C7：同 origin 兜底按同页恢复处理，不清当页证据',
        );
        // 对照：跨 origin 的兜底仍按整页导航清缓冲（旧行为保留）。
        rig.srv.pushEvent({
          'method': 'Target.targetInfoChanged',
          'params': {
            'targetInfo': {'targetId': 't1', 'url': 'https://other.test/'},
          },
        });
        await _pump();
        expect(
          rig.svc.console.entries.any((e) => e.message.contains('evidence-c7')),
          isFalse,
          reason: '跨 origin 兜底按整页导航清缓冲',
        );
      } finally {
        await rig.stop();
      }
    });

    test('C13：console.log 普通对象按 preview 兜底序列化，不误报空参数', () async {
      final rig = await _ExternalRig().start();
      try {
        rig.srv.pushEvent({
          'method': 'Runtime.consoleAPICalled',
          'params': {
            'type': 'log',
            'args': [
              {
                'type': 'object',
                'className': 'Object',
                'preview': {
                  'type': 'Object',
                  'description': 'Object',
                  'properties': [
                    {'name': 'a', 'type': 'number', 'value': '1'},
                    {'name': 'b', 'type': 'string', 'value': 'x'},
                  ],
                },
              },
            ],
          },
        });
        await _pump();
        final entries = rig.svc.console.entries
            .where((e) => e.message.contains('a: 1'))
            .toList();
        expect(entries, hasLength(1));
        expect(entries.single.message, contains('{a: 1, b: x}'));
        expect(
          entries.single.message,
          isNot(contains('（空 console 参数）')),
          reason: 'C13：无 description 的普通对象按 preview 序列化',
        );
      } finally {
        await rig.stop();
      }
    });

    test('C12：detach 竞态摘除后子会话 enable 队列短路，不向死会话续发',
        () async {
      final rig = await _ExternalRig().start();
      try {
        // 子会话信封不回包：模拟 detach 竞态下死会话 enable 挂起（fail-fast
        // 由 detach 事件结算），队列项恢复后必须短路。
        rig.srv.onMessage = (msg) {
          if (msg['sessionId'] == 's-tmp') return null;
          return {'id': msg['id'], 'result': const {}};
        };
        rig.srv.pushEvent({
          'method': 'Target.attachedToTarget',
          'params': {
            'sessionId': 's-tmp',
            'targetInfo': {'url': 'about:blank'},
          },
        });
        await _waitFor(() => rig.srv.sent.any((m) =>
            m['method'] == 'Runtime.enable' && m['sessionId'] == 's-tmp'));
        rig.srv.pushEvent({
          'method': 'Target.detachedFromTarget',
          'params': {'sessionId': 's-tmp'},
        });
        await _pump(150);
        final enables = rig.srv.sent
            .where((m) => m['sessionId'] == 's-tmp')
            .map((m) => '${m['method']}')
            .toList();
        expect(enables, contains('Runtime.enable'),
            reason: '前置：竞态窗口内首条 enable 已入队发出');
        expect(enables, isNot(contains('Network.enable')),
            reason: 'C12：detach 摘除后余下 enable 不得继续发往死会话占队列');
        expect(enables, isNot(contains('Log.enable')));
        expect(enables, isNot(contains('Debugger.enable')));
        expect(enables, isNot(contains('Audits.enable')));
      } finally {
        await rig.stop();
      }
    });

    test('C22：waitForSelector helper 页内一次性注入，后续轮次不再重发前缀',
        () async {
      final srv = _FakeDevTools();
      final evals = <String>[];
      srv.onMessage = (msg) {
        if (msg['method'] == 'Runtime.evaluate') {
          evals.add('${(msg['params'] as Map?)?['expression'] ?? ''}');
          return {
            'id': msg['id'],
            'result': {
              'result': {'type': 'string', 'value': 'no'},
            },
          };
        }
        return {'id': msg['id'], 'result': const {}};
      };
      await srv.start();
      final svc = BrowserService(policy: _AllowAllPolicy());
      final c = await CdpClient.connect(srv.httpUri);
      svc.attachCdpForTest(c);
      try {
        await svc.waitFor(
          selector: '#never',
          timeout: const Duration(milliseconds: 700),
        );
      } catch (_) {}
      expect(evals, isNotEmpty);
      // 首条 evaluate 是 svc.waitFor 的就绪探测（表达式 '1'），selector
      // 表达式按内容定位首个含 helper 的条目（原断言假设 evals.first 即
      // selector 表达式，与就绪门先发的实际行为不符）。
      final fullIdx = evals.indexWhere((e) => e.contains('__pierceQuery'));
      expect(fullIdx, greaterThanOrEqualTo(0), reason: '应发出完整版表达式');
      final fullEval = evals[fullIdx];
      // 完整版：helper 前缀 + 页内标记守卫。
      expect(fullEval.contains('__pierceQuery'), isTrue);
      expect(fullEval.contains('__idePierceLoaded'), isTrue);
      // 后续轮轻量版：不再重复 ~4KB helper，仅三元守卫 + 'nohelper' 回退标记。
      final rest = evals.skip(fullIdx + 1).toList();
      expect(rest, isNotEmpty, reason: '未命中应至少轮询两次');
      for (final e in rest) {
        expect(e.contains('__pierceRootsOfDoc'), isFalse,
            reason: 'C22：后续轮不得重复注入 helper 前缀');
        expect(e.contains('nohelper'), isTrue);
      }
      await c.close();
      await srv.stop();
    });
  });
}

/// C10 测试策略 A：私网字面量 IP 显式入白名单（用户配置形态）——
/// 不覆盖任何判定，走基础 rejectResolved 的 rejectLiteral 私网拒绝。
class _LiteralPrivatePolicy extends UrlFetchPolicy {
  _LiteralPrivatePolicy() : super(allowedHosts: {'10.0.0.5'});
}

/// C10 测试策略 B：dev.test 在白名单，但 DNS 解析命中私网（模拟 rebinding）。
class _PrivateResolvePolicy extends UrlFetchPolicy {
  _PrivateResolvePolicy() : super(allowedHosts: {'dev.test'});

  @override
  Future<String?> rejectResolved(Uri uri) async {
    if (uri.host == 'dev.test') return '拒绝私网地址：10.0.0.5';
    return null;
  }

  @override
  Future<List<InternetAddress>?> lookupChecked(String host) async => null;
}

/// ACP 测试桩桥：所有方法 no-op。
class _NoopBridge implements AcpAgentBridge {
  const _NoopBridge();

  @override
  Future<String> newSession({required String cwd}) async => 's-1';

  @override
  Future<void> resumeSession({
    required String sessionId,
    required String cwd,
  }) async {}

  @override
  Future<void> submitPrompt({
    required String sessionId,
    required List<AcpContentBlock> prompt,
    required void Function(String sessionId, AcpAgentUpdate update) onUpdate,
  }) async {}

  @override
  Future<void> cancelPrompt(String sessionId) async {}

  @override
  Future<void> disposeSession(String sessionId) async {}

  @override
  Future<AcpPermissionOutcome> requestPermission(
    AcpPermissionRequest request,
  ) async =>
      const AcpPermissionOutcome.deny();
}
