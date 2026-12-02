// 浏览器 CDP 加固回归（重连导航与建连事件缓冲）：
// - 重连导航与 _ensureCdp 30s 预算解耦（导航挂载后异步执行，世代守卫防污染）；
// - 建连 earlyBuffer 按总量硬上限、超限按域计丢（Log/Runtime 风暴不再无界）。
// 行为测试走本机回环 fake DevTools，不启动真实 Chrome；重连导航接线为源码
// 口径（全新 launch 分支需真实 Chrome 进程，行为经 runReconnectNavForTest
// 同源闭包验证）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/url_fetch_policy.dart';
import 'package:my_ide/browser/browser_service.dart';
import 'package:my_ide/browser/chrome_cdp.dart';

/// 读取 lib 源码（主文件与 `_` 前缀 part 文件拼整库）。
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

/// 本机回环假 DevTools：/json/version + /json/list，ws 信令桩。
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

  Future<void> stop() async {
    try {
      await sock?.close();
    } catch (_) {}
    await server.close(force: true);
  }
}

Future<void> _pump([int ms = 30]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  group('重连导航与 ensure 30s 预算解耦', () {
    test('行为：导航 load 超时按降级标记收敛（不悬挂到 30s 建连总阀）', () async {
      final srv = _FakeDevTools();
      srv.onMessage = (msg) {
        if (msg['method'] == 'Page.navigate') {
          // 只回响应不发 load/frameNavigated：load 等待走超时降级。
          return {
            'id': msg['id'],
            'result': {'frameId': 'f1', 'loaderId': 'L1'},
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
        // 本地认知当前页为 slow.test（重连恢复场景）。
        svc.handleMainNavEventForTest('Page.frameNavigated', {
          'frame': {'id': 'main', 'url': 'https://slow.test/'},
        });
        await _pump();
        final sw = Stopwatch()..start();
        final ok = await svc.runReconnectNavForTest(
          c,
          'https://slow.test/',
          timeout: const Duration(milliseconds: 400),
        );
        sw.stop();
        expect(ok, isFalse, reason: 'load 超时返回 false');
        expect(sw.elapsed, lessThan(const Duration(seconds: 5)));
        expect(
          svc.console.entries.any(
            (e) => e.message.contains('重连后 load 超时，已降级为半成品：https://slow.test/'),
          ),
          isTrue,
        );
        final st = svc.status();
        expect(st['half'], isTrue, reason: '降级后 status 报 half');
        expect(st['loaded'], isFalse);
      } finally {
        await svc.dispose();
        try {
          await c?.close();
        } catch (_) {}
        await srv.stop();
      }
    });

    test('行为：导航期间被 reset/换代即放弃降级标记（旧连接结果不污染新连接）', () async {
      final srv = _FakeDevTools();
      srv.onMessage = (msg) {
        if (msg['method'] == 'Page.navigate') {
          return {
            'id': msg['id'],
            'result': {'frameId': 'f1', 'loaderId': 'L1'},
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
        final degradedBefore = svc.console.entries
            .where((e) => e.message.contains('已降级'))
            .length;
        // 不 await：导航在途时触发 reset（_buildSeq 递增即换代）。
        final nav = svc.runReconnectNavForTest(
          c,
          'https://slow.test/',
          timeout: const Duration(milliseconds: 800),
        );
        await _pump(30);
        await svc.resetCdpForTest();
        final ok = await nav;
        expect(ok, isFalse);
        final degradedAfter = svc.console.entries
            .where((e) => e.message.contains('已降级'))
            .length;
        expect(
          degradedAfter,
          degradedBefore,
          reason: '世代失效后旧导航不得对新连接状态落降级标记',
        );
      } finally {
        await svc.dispose();
        try {
          await c?.close();
        } catch (_) {}
        await srv.stop();
      }
    });

    test('行为：导航抛错按降级标记收敛（传输错不外抛阻断读路径）', () async {
      final srv = _FakeDevTools();
      srv.onMessage = (msg) {
        if (msg['method'] == 'Page.navigate') {
          return {
            'id': msg['id'],
            'error': {'code': -32000, 'message': 'navigation denied'},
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
        final ok = await svc.runReconnectNavForTest(c, 'https://x.test/');
        expect(ok, isFalse);
        expect(
          svc.console.entries
              .any((e) => e.message.contains('重连后导航失败，已降级：https://x.test/')),
          isTrue,
        );
      } finally {
        await svc.dispose();
        try {
          await c?.close();
        } catch (_) {}
        await srv.stop();
      }
    });

    test('源码口径：build 内导航异步挂载不 await，ensure/切页在 30s 预算外等待', () {
      final src = _lib('browser/browser_service.dart');
      // build：挂载即返回，不再内联 await navigateAndWait。
      final buildIdx = src.indexOf('Future<void> _buildCdpLocked(');
      expect(buildIdx, greaterThanOrEqualTo(0));
      final helperIdx = src.indexOf('Future<bool> _runReconnectNav(');
      expect(helperIdx, greaterThan(buildIdx));
      final buildCore = src.substring(buildIdx, helperIdx);
      expect(
        buildCore.contains('_reconnectNavFuture = _runReconnectNav('),
        isTrue,
        reason: '重连导航必须挂载为异步 future',
      );
      expect(
        buildCore.contains('await client.navigateAndWait'),
        isFalse,
        reason: 'build 主体不得再同步 await 重连导航（挤爆 ensure 30s 总阀）',
      );
      // ensure：30s 超时只包 inner；重连导航在超时段之后等待。
      final ensureIdx = src.indexOf('Future<void> _ensureCdp()');
      expect(ensureIdx, greaterThanOrEqualTo(0));
      final ensureBody = src.substring(ensureIdx, ensureIdx + 2200);
      final timeoutIdx = ensureBody.indexOf('_ensureCdpInner().timeout(');
      final navIdx = ensureBody.indexOf('final nav = _reconnectNavFuture;');
      expect(timeoutIdx, greaterThanOrEqualTo(0));
      expect(
        navIdx,
        greaterThan(timeoutIdx),
        reason: '重连导航等待必须在 30s 预算段之外',
      );
      // 切页：显式导航前先等在途重连导航收敛，防竞态串页。
      final switchIdx = src.indexOf('final next = _buildCdpLocked(targetId: id);');
      expect(switchIdx, greaterThanOrEqualTo(0));
      final switchBody = src.substring(switchIdx, switchIdx + 1600);
      final navAwait = switchBody.indexOf('await nav;');
      final nullCheck = switchBody.indexOf('if (_cdp == null) throw');
      expect(navAwait, greaterThanOrEqualTo(0));
      expect(nullCheck, greaterThan(navAwait), reason: '切页须先等重连导航落定');
    });
  });

  group('建连事件缓冲总量硬上限与按域计丢', () {
    test('Log/Runtime 风暴达上限后按域计数丢弃并留痕（不只 Network.*）', () async {
      final prevMax = BrowserService.earlyBufferMaxForTest;
      BrowserService.earlyBufferMaxForTest = 3;
      try {
        final srv = _FakeDevTools();
        // Log.enable 应答前灌 12 条混合域事件（模拟重放风暴）：缓冲收前
        // 3 条 Log，其后 9 条按域丢弃（Log×7 + Runtime×1 + Page×1）。
        srv.onMessage = (msg) {
          final method = '${msg['method'] ?? ''}';
          if (method == 'Log.enable') {
            for (var i = 0; i < 10; i++) {
              srv.sock?.add(jsonEncode({
                'method': 'Log.entryAdded',
                'params': {
                  'entry': {'level': 'info', 'text': 'storm-$i'},
                },
              }));
            }
            srv.sock?.add(jsonEncode({
              'method': 'Runtime.consoleAPICalled',
              'params': {'type': 'log'},
            }));
            srv.sock?.add(jsonEncode({
              'method': 'Page.frameNavigated',
              'params': {
                'frame': {'id': 'main', 'url': 'https://a.test/'},
              },
            }));
          }
          if (msg['method'] == 'Runtime.evaluate' &&
              '${(msg['params'] as Map)['expression']}'.trim() == '1') {
            return {
              'id': msg['id'],
              'result': {
                'result': {'type': 'number', 'value': 1},
              },
            };
          }
          return {'id': msg['id'], 'result': const {}};
        };
        await srv.start();
        final svc = BrowserService(policy: _AllowAllPolicy());
        try {
          await svc.attachExternal(endpoint: srv.httpUri.toString());
          await svc.evaluate('1');
          final warns = svc.console.entries
              .map((e) => e.message)
              .where((m) => m.contains('CDP 建连事件缓冲超限'))
              .toList();
          expect(
            warns,
            isNotEmpty,
            reason: 'Log 风暴此前无界堆积（只丢 Network.*），现必须触发总量上限',
          );
          expect(warns.first, contains('Log:'));
          expect(warns.first, contains('已丢弃'));
          // 非 Network 域必须出现在按域丢弃明细中。
          expect(
            warns.first.contains('Runtime:') || warns.first.contains('Page:'),
            isTrue,
            reason: '按域计丢须覆盖非 Network 域：${warns.first}',
          );
        } finally {
          await svc.dispose();
          await srv.stop();
        }
      } finally {
        BrowserService.earlyBufferMaxForTest = prevMax;
      }
    });
  });
}
