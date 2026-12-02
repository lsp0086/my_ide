import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/browser/chrome_cdp.dart';

class _FakeSource implements LoadEventSource {
  final _ctrl = StreamController<Map<String, dynamic>>.broadcast();

  @override
  Stream<Map<String, dynamic>> get events => _ctrl.stream;

  void emit(String method, Map<String, dynamic> params) =>
      _ctrl.add({'method': method, 'params': params});
}

void main() {
  group('R1-C1 waitForNetworkIdle 订阅即武装静默窗', () {
    test('已静默页面（无事件）：500ms 静默窗即收敛，不等满超时', () async {
      final client = _FakeSource();
      final waiter = LoadWaiter(
        client,
        timeout: const Duration(seconds: 6),
        waitNetworkIdle: true,
        networkIdleArmImmediately: true,
      );
      final sw = Stopwatch()..start();
      final ok = await waiter.future;
      sw.stop();
      await waiter.cancel();
      expect(ok, isTrue);
      expect(sw.elapsed, lessThan(const Duration(seconds: 2)),
          reason: '静默页 500ms 窗即收敛，不恒等满超时');
    });

    test('窗内 lifecycle 活动（networkBusy）作废窗口，真实 networkIdle 后再收敛',
        () async {
      final client = _FakeSource();
      final waiter = LoadWaiter(
        client,
        timeout: const Duration(seconds: 6),
        waitNetworkIdle: true,
        networkIdleArmImmediately: true,
      );
      // 武装后 100ms 来 networkBusy：窗口作废，不得在 500ms 收敛。
      await Future<void>.delayed(const Duration(milliseconds: 100));
      client.emit('Page.lifecycleEvent', {'name': 'networkBusy'});
      var settled = false;
      unawaited(waiter.future.then((_) => settled = true));
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(settled, isFalse,
          reason: 'busy 活动作废即时武装窗，不得误收敛');
      client.emit('Page.lifecycleEvent', {'name': 'networkIdle'});
      final ok = await waiter.future;
      await waiter.cancel();
      expect(ok, isTrue);
    });

    test('默认档（未开即时武装）不受影响：无事件仍等满超时', () async {
      final client = _FakeSource();
      final waiter = LoadWaiter(
        client,
        timeout: const Duration(milliseconds: 400),
        waitNetworkIdle: true,
      );
      final sw = Stopwatch()..start();
      final ok = await waiter.future;
      sw.stop();
      await waiter.cancel();
      expect(ok, isFalse, reason: '无事件不收敛（旧行为保持）');
      expect(sw.elapsed, greaterThanOrEqualTo(const Duration(milliseconds: 380)));
    });
  });

  group('R1-C2/C3 screencast stop 竞态与跨代 ack 守卫（源码口径）', () {
    test('attach 各 await 点后复检 _screencastWanted', () {
      final src =
          File('lib/browser/browser_service_screencast.dart').readAsStringSync();
      // cancel await 后复检。
      expect(src.contains("await _screencastSub?.cancel();"), isTrue);
      final recheck1 =
          src.indexOf('R1-C2：stop 竞态复检');
      expect(recheck1, greaterThan(0));
      // start await 后复检 + 补停。
      expect(src.contains('R1-C2：start await 窗口的 stop 竞态复检'), isTrue);
      expect(
        src.indexOf('Page.stopScreencast', src.indexOf('R1-C2：start await')),
        greaterThan(0),
        reason: '复活帧流须立即补停',
      );
    });

    test('ack finally 带 identical 世代守卫', () {
      final src =
          File('lib/browser/browser_service_screencast.dart').readAsStringSync();
      expect(
        src.contains(
            'identical(_screencastClient, cdp) &&\n                    _screencastAckInFlight > 0'),
        isTrue,
        reason: '旧代晚到 ack 不得偷减新代在途计数',
      );
    });
  });

  group('R1-C4/C5 传输错不吞（源码口径）', () {
    test('waitForValue 断连即 rethrow（与 waitFor 同口径）', () {
      final src =
          File('lib/browser/browser_service_snapshot.dart').readAsStringSync();
      // waitFor 与 waitForValue 各一处断连 rethrow。
      final count = 'CDP 已关闭'.allMatches(src).length;
      expect(count, greaterThanOrEqualTo(2),
          reason: 'waitFor 与 waitForValue 都必须对断连 rethrow');
    });

    test('_nodeClickPoint 预定位传输错 rethrow 触发上层 reset', () {
      final src =
          File('lib/browser/browser_service_input.dart').readAsStringSync();
      final idx = src.indexOf('nodeId = await _cdp!.querySelectorNodeId(selector);');
      expect(idx, greaterThan(0));
      final region = src.substring(idx, idx + 400);
      expect(region.contains('_isTransportError(e)) rethrow'), isTrue,
          reason: '传输错吞成"元素未出现"会让半死连接残留');
    });
  });
}
