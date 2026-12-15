// C 组（lib/browser）缺陷修复回归·门禁与归因批：
// C1：子会话 enable 批次总预算——忙渲染器单条无响应时不再占死全局串行
//     enable 队列（超预算即弃该会话采集并记 warn，队列交还后续会话）；
// C7：clearPageBuffers 补清 _downloadFileNames——切页后旧页迟到下载完成
//     事件不再按旧文件名拼绝对路径归因新页；
// C10：emulateNetworkConditions 负 kbps/负延迟显式报参数错（不再被
//     chrome_cdp_emulate 的 <0 判定静默变成"不节流"）；
// C12：重定向链删 chain.add(cur) 分支——链形如 [A,B,C]（旧口径每跳插
//     一个原始 URL 副本，链退化为 [A,B,A,C,A…]）；
// C13：_sessionUrls 128 条上限淘汰记 warn——存活会话被淘汰后事件回退
//     当前页归因不再完全静默。
// 行为测试走本机回环 fake DevTools（不起真实 Chrome）；判定点位于私有
// 字段/私有发送循环的用源码口径锚定（与既有 browser_*_test 系列同惯例）。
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

Future<void> _waitFor(bool Function() cond, {int timeoutMs = 4000}) async {
  for (var i = 0; i < timeoutMs && !cond(); i += 10) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  group('C1：子会话 enable 批次总预算', () {
    test('enable 超预算的会话被弃且队列交还后续会话', () async {
      final rig = await _Rig().start();
      try {
        // 忙渲染器：s-busy 会话的 Runtime.enable 永不应答（send 等到批次
        // 预算耗尽超时），其余请求正常回包。
        rig.srv.onMessage = (msg) {
          if (msg['sessionId'] == 's-busy' &&
              msg['method'] == 'Runtime.enable') {
            return null;
          }
          return {'id': msg['id'], 'result': const {}};
        };
        // 单会话批次预算注入 400ms（生产默认 20s，测短值免久等）。
        rig.svc.attachedToTargetForTest({
          'sessionId': 's-busy',
          'targetInfo': {'targetId': 't-busy', 'url': 'https://busy.test/'},
        }, enableBudget: const Duration(milliseconds: 400));
        // 紧随其后的健康会话：若队列被单会话占死，它的 enable 会延迟秒级。
        rig.svc.attachedToTargetForTest({
          'sessionId': 's-ok',
          'targetInfo': {'targetId': 't-ok', 'url': 'https://ok.test/'},
        });
        await _waitFor(() => rig.srv.sentTo('Runtime.enable', 's-ok'));
        expect(
          rig.srv.sentTo('Runtime.enable', 's-ok'),
          isTrue,
          reason: '批次预算耗尽后串行队列必须恢复，后续会话 enable 立即可发',
        );
        // 被弃会话的其余域 enable 不得再发（预算内只发到超时那条）。
        expect(
          rig.srv.sentTo('Network.enable', 's-busy'),
          isFalse,
          reason: '超预算即弃该会话采集，不得继续占队列发余下域',
        );
        expect(rig.srv.sentTo('Page.enable', 's-busy'), isFalse);
        // 留痕：一条 warn 说明该会话被放弃。
        await _waitFor(
          () => rig.svc.console.entries.any(
            (e) => e.message.contains('enable 批次超预算'),
          ),
        );
        expect(
          rig.svc.console.entries.any(
            (e) =>
                e.message.contains('enable 批次超预算') &&
                e.message.contains('s-busy'),
          ),
          isTrue,
          reason: '放弃会话采集须记日志，否则采集缺失无排查线索',
        );
      } finally {
        await rig.stop();
      }
    });

    test('健康会话的 6 条 enable 不受其它会话拖累（对照）', () async {
      final rig = await _Rig().start();
      try {
        rig.svc.attachedToTargetForTest({
          'sessionId': 's-plain',
          'targetInfo': {'targetId': 't-plain', 'url': 'https://plain.test/'},
        });
        await _waitFor(() => rig.srv.sentTo('Page.enable', 's-plain'));
        for (final m in const [
          'Runtime.enable',
          'Network.enable',
          'Log.enable',
          'Debugger.enable',
          'Audits.enable',
          'Page.enable',
        ]) {
          expect(
            rig.srv.sentTo(m, 's-plain'),
            isTrue,
            reason: '健康会话 enable 批次数目不变（回归保护）',
          );
        }
      } finally {
        await rig.stop();
      }
    });
  });

  group('C7：切页清缓冲覆盖下载文件名归因表', () {
    test('切页后旧页迟到的下载完成事件不按旧文件名拼路径', () async {
      final rig = await _Rig().start();
      try {
        rig.svc.downloadEventForTest('Browser.downloadWillBegin', {
          'url': 'https://a.test/file.bin',
          'guid': 'g-old',
          'suggestedFilename': 'old-page.bin',
        });
        expect(
          rig.svc.downloadFileNamesForTest()['g-old'],
          'old-page.bin',
          reason: 'willBegin 先登记 suggestedFilename（既有口径）',
        );
        rig.svc.clearPageBuffers();
        expect(
          rig.svc.downloadFileNamesForTest().containsKey('g-old'),
          isFalse,
          reason: 'clearPageBuffers 必须清 _downloadFileNames（C7 修复点）',
        );
        // 旧页迟到的完成事件：不得再按旧名+旧目录拼出绝对路径归因新页。
        rig.svc.downloadEventForTest('Browser.downloadProgress', {
          'guid': 'g-old',
          'state': 'completed',
        });
        final done = rig.svc.console.entries
            .where((e) => e.message.contains('下载完成'))
            .toList();
        expect(done, isNotEmpty, reason: '完成事件仍须记账（退化为 guid）');
        expect(
          done.last.message.contains('old-page.bin'),
          isFalse,
          reason: '旧文件名不得出现在新页归因的完成条目里',
        );
        expect(done.last.message.contains('g-old'), isTrue);
      } finally {
        await rig.stop();
      }
    });
  });

  group('C10：网络节流负值参数显式拒绝', () {
    test('负 kbps / 负延迟抛参数错（不再静默变不节流）', () async {
      final rig = await _Rig().start();
      try {
        expect(
          () => rig.svc.emulateNetworkConditions(downloadKbps: -1),
          throwsA(
            isA<StateError>().having(
              (e) => '$e',
              'msg',
              contains('downloadKbps 不能为负'),
            ),
          ),
        );
        expect(
          () => rig.svc.emulateNetworkConditions(uploadKbps: -100),
          throwsA(
            isA<StateError>().having(
              (e) => '$e',
              'msg',
              contains('uploadKbps 不能为负'),
            ),
          ),
        );
        expect(
          () => rig.svc.emulateNetworkConditions(latencyMs: -5),
          throwsA(
            isA<StateError>().having(
              (e) => '$e',
              'msg',
              contains('latencyMs 不能为负'),
            ),
          ),
        );
        // 负值不得触达 CDP（发送列表里没有节流命令）。
        expect(
          rig.srv.sent.any(
            (m) => m['method'] == 'Network.overrideNetworkState',
          ),
          isFalse,
        );
        expect(
          rig.srv.sent.any(
            (m) => m['method'] == 'Network.emulateNetworkConditions',
          ),
          isFalse,
        );
      } finally {
        await rig.stop();
      }
    });
  });

  group('C12：重定向链不再插入原始 URL 副本', () {
    test('链形如 [A,B,C]（四跳 willBeSent 同 requestId）', () async {
      final rig = await _Rig().start();
      try {
        void willBeSent(String url, {String? redirectRespUrl}) {
          rig.srv.pushEvent({
            'method': 'Network.requestWillBeSent',
            'params': {
              'requestId': 'r-chain',
              'request': {'url': url, 'method': 'GET'},
              'documentURL': 'https://a.test/',
              'frameId': 'main-frame',
              'loaderId': 'loader-1',
              if (redirectRespUrl != null)
                'redirectResponse': {'url': redirectRespUrl},
            },
          });
        }

        willBeSent('https://a.test/A');
        await _waitFor(() => rig.svc.hasRequestUrlForTest('r-chain'));
        willBeSent('https://a.test/B', redirectRespUrl: 'https://a.test/A');
        await _waitFor(
          () => rig.svc.redirectChainForTest('r-chain').length == 1,
        );
        willBeSent('https://a.test/C', redirectRespUrl: 'https://a.test/B');
        willBeSent('https://a.test/D', redirectRespUrl: 'https://a.test/C');
        await _waitFor(
          () => rig.svc.redirectChainForTest('r-chain').length == 3,
        );
        expect(
          rig.svc.redirectChainForTest('r-chain'),
          ['https://a.test/A', 'https://a.test/B', 'https://a.test/C'],
          reason: '链=初址+各跳中转址，不得出现 [A,B,A,C,A] 形态的副本',
        );
        expect(
          rig.svc.redirectChainHeadForTest('r-chain'),
          'https://a.test/A',
          reason: '链头仍是原始 URL（loadingFailed 归因口径不变）',
        );

        // Puppeteer #15644：内部 HTTPS 升级中转跳可以不产生 requestPaused；
        // 最终 200 必须直接来自最终 response，不得被中转 301/307 覆盖。
        rig.srv.pushEvent({
          'method': 'Network.responseReceived',
          'params': {
            'requestId': 'r-chain',
            'frameId': 'main-frame',
            'loaderId': 'loader-1',
            'type': 'Document',
            'response': {'url': 'https://a.test/D', 'status': 200},
          },
        });
        await _waitFor(
          () => rig.svc.requests.items.any(
            (r) => r.requestId == 'r-chain' && r.statusCode == 200,
          ),
        );
        final record = rig.svc.requests.items.singleWhere(
          (r) => r.requestId == 'r-chain',
        );
        expect(record.url, 'https://a.test/A');
        expect(record.statusCode, 200);
        expect(record.frameId, 'main-frame');
      } finally {
        await rig.stop();
      }
    });
  });

  group('C13：子会话 URL 归因表淘汰留痕', () {
    test('128 条上限淘汰存活会话时记一条 warn', () async {
      final rig = await _Rig().start();
      try {
        // 第6轮-C6：上限 50→128（慢页多 OOPIF 场景频繁误淘汰），
        // 第 129 条才触发淘汰。
        for (var i = 1; i <= 128; i++) {
          rig.svc.registerSessionForTest('sid-$i', 'https://c$i.test/');
        }
        await _waitFor(() => rig.svc.hasSessionUrlForTest('sid-128'));
        // 第 129 条触发淘汰：旧口径静默 remove，之后事件静默回退当前页。
        rig.svc.registerSessionForTest('sid-new', 'https://new.test/');
        await _waitFor(
          () => rig.svc.console.entries.any(
            (e) => e.message.contains('子会话 URL 归因表已满'),
          ),
        );
        final warn = rig.svc.console.entries.firstWhere(
          (e) => e.message.contains('子会话 URL 归因表已满'),
        );
        expect(
          warn.message.contains('sid-1'),
          isTrue,
          reason: 'warn 须点名被淘汰的会话，排查归因回退有据可查',
        );
        expect(rig.svc.hasSessionUrlForTest('sid-1'), isFalse);
        expect(rig.svc.hasSessionUrlForTest('sid-new'), isTrue);
      } finally {
        await rig.stop();
      }
    });
  });
}
