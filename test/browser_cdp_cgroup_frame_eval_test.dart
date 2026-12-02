// C 组（lib/browser）缺陷修复回归·帧通道与预算批：
// C2：waitForNetworkEvent 的 waiter 在 _ensureCdp 之前创建——ensure 抛错
//     时 waiter 必须即释放（订阅+超时 Timer），否则超时到点 completeError
//     无监听者成 unhandled error（本文件测底层释放语义 + 异常即抛）。
// C6：evaluateInFrame 入口 8000 js 闸 + serializationOptions 限深 + 结果
//     _clip（主路径 8000 双闸此前漏此路径）。
// C8：clickInFrame/fillInFrame selector/text 长度校验（主链路 500/4000 口径）。
// C9：readFrameText maxChars 负值钳制（不再 RangeError）。
// C14：fillSlowly 逐字符发送总预算——超预算抛可读错误而非干等不可中断。
// 行为测试走本机回环 fake DevTools（不起真实 Chrome）。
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

  bool sentTo(String method, String sessionId) => sent.any(
        (m) => m['method'] == method && m['sessionId'] == sessionId,
      );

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

/// 挂一个 flatten 子会话（带 frameId，帧寻址可达）。
Future<void> _attachFrame(_Rig rig, String sid, String frameId) async {
  rig.srv.pushEvent({
    'method': 'Target.attachedToTarget',
    'params': {
      'sessionId': sid,
      'targetInfo': {'targetId': 't-$sid', 'url': 'https://oopif.test/'},
      'frameId': frameId,
    },
  });
  await _waitFor(() => rig.svc.hasSessionFrameForTest(sid));
}

void main() {
  group('C2：网络事件 waiter 未消费时即释放（无悬挂 Timer/unhandled）', () {
    test('dispose 后超时 Timer 不再结算错误 future（修复依赖的释放语义）', () async {
      final src = _FakeEventSource();
      final errors = <Object>[];
      await runZonedGuarded(
        () async {
          final waiter = NetworkEventWaiter(
            src,
            timeout: const Duration(milliseconds: 200),
            mode: 'request',
            matches: (_) => true,
          );
          // 模拟 ensure 抛错后的 catch 路径：不 await future 直接释放。
          waiter.dispose();
          await Future<void>.delayed(const Duration(milliseconds: 700));
        },
        (e, st) => errors.add(e),
      );
      expect(
        errors,
        isEmpty,
        reason: 'dispose 已消费 completer future，超时不得再产生无监听错误',
      );
    });

    test('对照：不释放的 waiter 到点即产生未处理错误（缺陷特征固化）', () async {
      final src = _FakeEventSource();
      final errors = <Object>[];
      await runZonedGuarded(
        () async {
          NetworkEventWaiter(
            src,
            timeout: const Duration(milliseconds: 200),
            mode: 'request',
            matches: (_) => true,
          );
          await Future<void>.delayed(const Duration(milliseconds: 700));
        },
        (e, st) => errors.add(e),
      );
      expect(
        errors,
        isNotEmpty,
        reason: '无人消费又不释放的 waiter 到点 completeError 即成 unhandled '
            'error——这正是 C2 要求 ensure 失败即 dispose 的原因',
      );
    });

    test('建连失败即抛错且不产生悬挂 waiter（waiter 先消费+即释放）', () async {
      final rig = await _Rig().start();
      final unhandled = <Object>[];
      Object? caught;
      final done = Completer<void>();
      try {
        await rig.srv.stop();
        await runZonedGuarded(
          () async {
            try {
              await rig.svc.waitForNetworkEvent(
                mode: 'request',
                timeout: const Duration(milliseconds: 300),
              );
            } catch (e) {
              caught = e;
            }
            done.complete();
          },
          (e, st) => unhandled.add(e),
        );
        await done.future;
        expect(caught, isNotNull,
            reason: 'ensure 建连失败必须透出，不得悬挂到 waiter 超时');
        expect(
          unhandled,
          isEmpty,
          reason: '连接在 ensure 期间断开：waiter 的 onDone 先行结算错误 future，'
              '必须已有吞错消费（C2 修复点），否则 unhandled error',
        );
      } finally {
        await rig.svc.dispose();
      }
    });
  });

  group('C6/C8/C9：帧内求值与帧内动作门禁', () {
    test('C6：超长 js 被拒，大结果被截断', () async {
      final rig = await _Rig().start();
      try {
        await _attachFrame(rig, 's-oopif', 'frame-oopif');
        expect(
          rig.svc.evaluateInFrame('x' * 9000, frameId: 'frame-oopif'),
          throwsA(isA<StateError>().having(
            (e) => '$e',
            'msg',
            contains('js 过长（>8000）'),
          )),
          reason: '帧内路径同样须有 8000 js 闸（主路径双闸漏此路径）',
        );
        expect(
          rig.svc.evaluateInFrame('   ', frameId: 'frame-oopif'),
          throwsA(isA<StateError>().having(
            (e) => '$e',
            'msg',
            contains('js 不能为空'),
          )),
        );
        // 大结果：fake 回 50k 字符串 → 回包须被截到 20k 内并带截断标记。
        rig.srv.onMessage = (msg) {
          if (msg['method'] == 'Runtime.evaluate') {
            return {
              'id': msg['id'],
              'result': {
                'result': {'type': 'string', 'value': 'A' * 50000},
              },
            };
          }
          return {'id': msg['id'], 'result': const {}};
        };
        final out = await rig.svc.evaluateInFrame(
          'document.title',
          frameId: 'frame-oopif',
        );
        expect(
          out.length,
          lessThanOrEqualTo(20010),
          reason: '结果必须 _clip 到 20000 内（与主路径同口径）',
        );
        expect(out.contains('（已截断）'), isTrue);
      } finally {
        await rig.stop();
      }
    });

    test('C8：clickInFrame/fillInFrame 超长 selector/text 被拒', () async {
      final rig = await _Rig().start();
      try {
        await _attachFrame(rig, 's-oopif', 'frame-oopif');
        expect(
          rig.svc.clickInFrame('a' * 501, frameId: 'frame-oopif'),
          throwsA(isA<StateError>().having(
            (e) => '$e',
            'msg',
            contains('selector 过长（>500）'),
          )),
        );
        expect(
          rig.svc.fillInFrame(
            '#ok',
            'b' * 4001,
            frameId: 'frame-oopif',
          ),
          throwsA(isA<StateError>().having(
            (e) => '$e',
            'msg',
            contains('输入过长（>4000）'),
          )),
        );
        expect(
          rig.svc.clickInFrame('  ', frameId: 'frame-oopif'),
          throwsA(isA<StateError>().having(
            (e) => '$e',
            'msg',
            contains('selector 不能为空'),
          )),
        );
        // 拒绝发生在发送前：事件流里没有帧内 Runtime.evaluate。
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(
          rig.srv.sentTo('Runtime.evaluate', 's-oopif'),
          isFalse,
          reason: '超长参数不得触达 CDP 信封',
        );
      } finally {
        await rig.stop();
      }
    });

    test('C9：readFrameText 负 maxChars 安全（钳制到下限）', () async {
      final rig = await _Rig().start();
      try {
        await _attachFrame(rig, 's-oopif', 'frame-oopif');
        rig.srv.onMessage = (msg) {
          if (msg['method'] == 'Runtime.evaluate') {
            return {
              'id': msg['id'],
              'result': {
                'result': {'type': 'string', 'value': 'C' * 2000},
              },
            };
          }
          return {'id': msg['id'], 'result': const {}};
        };
        // 负值旧口径直传 substring → RangeError；现钳制为 500 并截断。
        final text = await rig.svc.readFrameText(
          frameId: 'frame-oopif',
          maxChars: -1,
        );
        expect(text.contains('（已截断'), isTrue);
        expect(text.length, lessThanOrEqualTo(520));
      } finally {
        await rig.stop();
      }
    });
  });

  group('C14：fillSlowly 逐字符发送总预算', () {
    test('超预算抛可读错误（页面保留已键入内容）', () async {
      final rig = await _Rig().start();
      final prev = BrowserService.slowlyFillBudget;
      BrowserService.slowlyFillBudget = const Duration(milliseconds: 300);
      try {
        // 全程应答的 fake：预等待/可编辑校验/点击点/遮挡检查均通过，
        // 逐字符阶段受总预算约束。
        rig.srv.onMessage = (msg) {
          final method = '${msg['method']}';
          final params = (msg['params'] as Map?) ?? const {};
          if (method == 'Runtime.evaluate') {
            final expr = '${params['expression'] ?? ''}';
            if (expr.contains('__idePierceLoaded')) {
              // waitForSelector 查询：命中。
              return {
                'id': msg['id'],
                'result': {'result': {'value': 'yes'}},
              };
            }
            if (expr.contains('sameBox')) {
              // 遮挡检查：通过。
              return {
                'id': msg['id'],
                'result': {'result': {'value': 'HIT:main:BODY>INPUT'}},
              };
            }
            if (expr.contains('innerText')) {
              // 回读（超预算不会走到，兜底）。
              return {
                'id': msg['id'],
                'result': {'result': {'value': ''}},
              };
            }
            if (expr.contains('__pierceQuery')) {
              return {
                'id': msg['id'],
                'result': {'result': {'value': 'editable INPUT'}},
              };
            }
            return {'id': msg['id'], 'result': {'result': {'value': ''}}};
          }
          if (method == 'DOM.getDocument') {
            return {
              'id': msg['id'],
              'result': {'root': {'nodeId': 1}},
            };
          }
          if (method == 'DOM.querySelector') {
            return {'id': msg['id'], 'result': {'nodeId': 2}};
          }
          if (method == 'DOM.getContentQuads') {
            return {
              'id': msg['id'],
              'result': {
                'quads': [
                  [10, 20, 110, 20, 110, 60, 10, 60],
                ],
              },
            };
          }
          return {'id': msg['id'], 'result': const {}};
        };
        await expectLater(
          rig.svc.fillSlowly('#in', 'A' * 4000),
          throwsA(isA<StateError>().having(
            (e) => '$e',
            'msg',
            allOf(contains('逐字符输入超预算'), contains('#in')),
          )),
          reason: '12000 次串行 send 必须受整体 deadline 约束并可读报错',
        );
      } finally {
        BrowserService.slowlyFillBudget = prev;
        await rig.stop();
      }
    });
  });
}

/// 假 CDP 事件源（waiter 释放语义单测用）。
class _FakeEventSource implements LoadEventSource {
  final _ctrl = StreamController<Map<String, dynamic>>.broadcast();
  void emit(String method, Map<String, dynamic> params) {
    _ctrl.add({'method': method, 'params': params});
  }

  @override
  Stream<Map<String, dynamic>> get events => _ctrl.stream;
}