// 外部端点接入（attachExternal）切换传输的状态清理回归（C20）：
// 切换时清空发现缓存与 target→context 归属——旧本地 Chrome 的死 target id
// 残留混入 listTargets，switchTarget 误选后白等 1.5s 才报"已关闭"。
// 走本机回环 fake DevTools，不启动真实 Chrome。
// C1：attachExternal SSRF TOCTOU——门禁后按 lookupChecked 解析的 IP 直连
//（/json/version 探活 + Host 头保留原域名），两次解析不一致拒绝；
// 端口门禁语义不变（白名单域名+任意端口可达，非标端口不再被 80/443 限死）。
// C2：钉扎表满 64 FIFO 逐出最旧。C7：_sessionFrames 两套清理清单。
// C8：NetworkEventWaiter.dispose 补消费 future。C12：帧流首帧补发先订阅。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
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

/// C1 测试桩：可注入 fake resolver（每次 lookupChecked 调用闭包取地址，
/// 空表=fail-closed 拒绝），门禁放行白名单域名 cdp.example.test。
class _FakeResolverPolicy extends UrlFetchPolicy {
  _FakeResolverPolicy(this._next)
      : super(allowedHosts: {'cdp.example.test'});

  final List<String> Function() _next;
  int calls = 0;

  @override
  Future<String?> rejectResolved(Uri uri) async => null;

  @override
  Future<List<InternetAddress>?> lookupChecked(String host) async {
    calls++;
    final addrs = _next();
    if (addrs.isEmpty) return null;
    return [for (final a in addrs) InternetAddress.tryParse(a)!];
  }
}

/// C2 测试桩：门禁放行 + 每次解析返回递增 IP。
class _GatePinPolicy extends UrlFetchPolicy {
  _GatePinPolicy() : super();

  @override
  Future<String?> rejectResolved(Uri uri) async => null;

  @override
  Future<List<InternetAddress>?> lookupChecked(String host) async {
    final last = _seq++;
    return [InternetAddress.tryParse('9.9.9.$last')!];
  }

  int _seq = 1;
}

/// C8 测试桩：广播事件源（LoadEventSource 最小实现）。
class _FakeLoadSource implements LoadEventSource {
  final controller = StreamController<Map<String, dynamic>>.broadcast();
  @override
  Stream<Map<String, dynamic>> get events => controller.stream;
}

void main() {
  test('C20：attachExternal 切换传输清空发现缓存与上下文归属', () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    final svc = BrowserService(policy: _AllowAllPolicy());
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
    });
    try {
      // 预置旧本地 Chrome 的残留：死 target 发现缓存 + 独立上下文归属。
      svc.registerDiscoveredTargetForTest('t-dead', 'https://dead.test/');
      svc.registerContextForTargetForTest('t-dead', 'ctx-9');
      expect(svc.discoveredTargetsForTest(), isNotEmpty);
      expect(svc.browserContextIdForTarget('t-dead'), 'ctx-9');
      await svc.attachExternal(endpoint: 'http://127.0.0.1:${server.port}');
      expect(
        svc.discoveredTargetsForTest(),
        isEmpty,
        reason: 'C20：切换传输即清发现缓存（死 target 不混入 listTargets）',
      );
      expect(
        svc.browserContextIdForTarget('t-dead'),
        isNull,
        reason: 'C20：上下文归属随传输切换清空',
      );
      // C1：回环端点不参与钉扎（无重绑风险），钉扎状态置空。
      expect(svc.externalPinnedAddrForTest, isNull);
      expect(svc.externalHostHeaderForTest, '');
    } finally {
      await svc.dispose();
      await server.close(force: true);
    }
  });

  group('C1 attachExternal SSRF DNS 钉扎', () {
    late HttpServer server;
    final hostsSeen = <String?>[];
    final pathsSeen = <String>[];
    setUp(() async {
      server = await HttpServer.bind('127.0.0.1', 0);
      hostsSeen.clear();
      pathsSeen.clear();
      server.listen((req) async {
        hostsSeen.add(req.headers.value('host'));
        pathsSeen.add(req.uri.path);
        req.response.headers.contentType = ContentType.json;
        if (req.uri.path == '/json/version') {
          // 服务端按收到的 Host 头回填 webSocketDebuggerUrl（真实口径）。
          req.response.write(
            jsonEncode({
              'webSocketDebuggerUrl':
                  'ws://${req.headers.value('host')}/devtools/page/t1',
            }),
          );
        } else {
          req.response.write(
            jsonEncode([
              {
                'id': 't1',
                'type': 'page',
                'url': 'https://a.test/',
                'webSocketDebuggerUrl':
                    'ws://${req.headers.value('host')}/devtools/page/t1',
              },
            ]),
          );
        }
        await req.response.close();
      });
    });

    tearDown(() async {
      await server.close(force: true);
    });

    test('白名单域名+非标端口按钉扎 IP 直连，Host 头保留原域名（端口门禁语义不变）',
        () async {
      final policy = _FakeResolverPolicy(() => ['127.0.0.1']);
      final svc = BrowserService(policy: policy);
      addTearDown(svc.dispose);
      // cdp.example.test 无真实 DNS——attach 成功本身即证明探活按钉扎 IP
      // （127.0.0.1）直连而非再解析域名；非标端口（server.port 随机高位）
      // 未被 80/443 端口白名单拒绝，端口门禁语义不变。
      await svc.attachExternal(
        endpoint: 'http://cdp.example.test:${server.port}',
      );
      expect(svc.externalPinnedAddrForTest?.address, '127.0.0.1');
      expect(svc.externalHostHeaderForTest,
          'cdp.example.test:${server.port}');
      expect(pathsSeen, ['/json/version'],
          reason: '探活仅打 /json/version（attach 不触发 /json/list）');
      expect(hostsSeen.first, 'cdp.example.test:${server.port}',
          reason: 'C1：钉扎直连场景 Host 头保留原域名（服务端按 Host 回填）');
      // 两次解析（首解析取钉 + 建连前复检），无探活后的第三次解析。
      expect(policy.calls, 2);
    });

    test('C3 钉扎时 WS 主机只认 回环/钉扎IP/原endpoint主机，不按白名单泛放行', () async {
      // 源码口径：wsHostOk 在钉扎分支必须与 pin/host 对齐，不能再落到
      // fetchPolicy.hostAllowed(wsHost) 泛白名单，否则校验端点与
      // connectWebSocketPinned 实际使用的 pin/Host 头不一致。
      final src = await File('lib/browser/browser_service_cdp.dart').readAsString();
      final i = src.indexOf('final wsHostOk');
      expect(i, greaterThanOrEqualTo(0), reason: 'ws 主机校验存在');
      final seg = src.substring(i, i + 400);
      expect(seg.contains('wsHost == pinned.address'), isTrue,
          reason: 'C3：钉扎 IP 放行');
      expect(seg.contains('wsHost == host'), isTrue,
          reason: 'C3：原 endpoint 主机放行');
      expect(
        seg.contains('fetchPolicy.hostAllowed(wsHost)'),
        isTrue,
        reason: 'C3：白名单只在未钉扎分支生效（同一表达式内 else 侧）',
      );
      // 钉扎时白名单不得作为独立的 || 分支直接放行。
      expect(
        seg.contains('|| fetchPolicy.hostAllowed(wsHost)'),
        isFalse,
        reason: 'C3：钉扎分支不得再 || 白名单泛放行',
      );
    });

    test('两次解析结果不一致拒绝（防门禁→建连窗口内 DNS 重绑）', () async {
      var call = 0;
      final svc = BrowserService(
        policy: _FakeResolverPolicy(() {
          call++;
          return call == 1 ? ['127.0.0.1'] : ['10.9.8.7'];
        }),
      );
      addTearDown(svc.dispose);
      await expectLater(
        svc.attachExternal(
          endpoint: 'http://cdp.example.test:${server.port}',
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('解析结果不一致'),
          ),
        ),
        reason: '复检解析换址即拒（首解析钉 127.0.0.1、复检 10.9.8.7）',
      );
    });

    test('解析被门禁拒绝/失败即 fail-closed，不触探活', () async {
      final policy = _FakeResolverPolicy(() => <String>[]);
      final svc = BrowserService(policy: policy);
      addTearDown(svc.dispose);
      await expectLater(
        svc.attachExternal(
          endpoint: 'http://cdp.example.test:${server.port}',
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('解析被门禁拒绝或失败'),
          ),
        ),
      );
      expect(policy.calls, 1);
      expect(pathsSeen, isEmpty, reason: '探活前拦截（不发 /json/version）');
    });
  });

  test('C2：钉扎表满 64 FIFO 逐出最旧一条（不再整表清空）', () async {
    final svc = BrowserService(policy: _GatePinPolicy());
    addTearDown(svc.dispose);
    for (var i = 0; i < 66; i++) {
      final gate = await svc.gateUrl('http://h$i.test/');
      expect(gate, isNull, reason: 'h$i.test 公网门禁应放行');
    }
    final pinned = svc.pinnedHostsForTest();
    expect(pinned.length, 64, reason: '上限 64（FIFO 后恰为容量）');
    expect(pinned.containsKey('h0.test'), isFalse,
        reason: '最旧两条按 FIFO 逐出（旧实现整表 clear 连活页钉扎一起丢）');
    expect(pinned.containsKey('h1.test'), isFalse);
    expect(pinned.containsKey('h2.test'), isTrue,
        reason: '第三旧条目保留（逐出只走最旧一条）');
    expect(pinned.containsKey('h65.test'), isTrue, reason: '最新条目在表');
  });

  group('C7 _sessionFrames 清理与 _sessionUrls 同步', () {
    void seed(BrowserService svc) {
      svc.registerSessionForTest('sid-1', 'https://a.test/');
      svc.registerSessionFrameForTest('sid-1', 'frame-1');
      expect(svc.hasSessionUrlForTest('sid-1'), isTrue);
      expect(svc.hasSessionFrameForTest('sid-1'), isTrue);
    }

    test('连接复位（_resetCdp）同清两表', () async {
      final svc = BrowserService(policy: _AllowAllPolicy());
      addTearDown(svc.dispose);
      seed(svc);
      await svc.resetCdpForTest();
      expect(svc.hasSessionUrlForTest('sid-1'), isFalse);
      expect(svc.hasSessionFrameForTest('sid-1'), isFalse,
          reason: '旧连接 sessionId 失效，frameId 映射残留会跨连接错帧路由');
    });

    test('切页清缓冲（clearPageBuffers）同清两表', () async {
      final svc = BrowserService(policy: _AllowAllPolicy());
      addTearDown(svc.dispose);
      seed(svc);
      svc.clearPageBuffers();
      expect(svc.hasSessionUrlForTest('sid-1'), isFalse);
      expect(svc.hasSessionFrameForTest('sid-1'), isFalse,
          reason: '旧页 OOPIF/worker 会话映射不得归因到新页');
    });
  });

  group('C8 NetworkEventWaiter.dispose', () {
    test('未消费 future 时 dispose 不产生 unhandled async error', () async {
      final src = _FakeLoadSource();
      final waiter = NetworkEventWaiter(
        src,
        timeout: const Duration(seconds: 30),
        mode: 'request',
        matches: (_) => false,
      );
      // 不 await waiter.future 直接取消——修复前 completer 以错误结算且
      // 无人监听，事件循环泵动后即 unhandled exception（测试框架判失败）。
      waiter.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(waiter.isDone, isTrue);
      await src.controller.close();
    });
  });

  group('C12 帧流首帧补发先订阅再读槽', () {
    test('订阅即补发槽帧，随后广播帧不丢、按序到达', () async {
      final svc = BrowserService(policy: _AllowAllPolicy());
      addTearDown(svc.dispose);
      svc.latestFrameSlotForTest = 'frame-A';
      final got = <String>[];
      final sub = svc.screencastFrames.listen(got.add);
      addTearDown(sub.cancel);
      // 订阅建立后到达帧：修复前读槽→挂订阅窗口内到达即整段丢失。
      svc.addScreencastFrameForTest('frame-B');
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while ((got.length < 2) && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(got, ['frame-A', 'frame-B'],
          reason: 'C11 首帧补发保持，且补发后到达帧不丢（旧实现读槽先于订阅）');
    });

    test('补发槽帧与流首帧同帧时去重（不双投递）', () async {
      final svc = BrowserService(policy: _AllowAllPolicy());
      addTearDown(svc.dispose);
      svc.latestFrameSlotForTest = 'frame-C';
      final got = <String>[];
      final sub = svc.screencastFrames.listen(got.add);
      addTearDown(sub.cancel);
      // 同帧已在槽内补发，广播再达同帧（单槽写入口先于补发的场景）只投一次。
      svc.addScreencastFrameForTest('frame-C');
      svc.addScreencastFrameForTest('frame-D');
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while ((got.length < 2) && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(got, ['frame-C', 'frame-D'], reason: '同帧去重后不双投递');
    });
  });
}
