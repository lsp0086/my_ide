// B1/B4/B5/B7 自研浏览器 CDP 硬化的源码口径回归：
// B1：重连对账只同步 URL 不过门禁不清缓冲——外部 attach 后页面被切到
//     file:///私网页时，旧页 console/network 证据串归因到新 URL 且绕过
//     门禁。修复后对账同步 URL 前先过 gateUrl，命中即置 _urlBlocked 并
//     清当页缓冲（与 _handleMainNavUrl 同口径）。
// B4：长 await 后裸 `_cdp!` 解引用无换连复检——并发 reset/崩溃时抛
//     Null check operator 不可读裸异常。修复后前置 null 复检走"连接已
//     复位，请重试"约定；traceEnd 路径 finally 清 _traceStreaming 挂起态。
// B5：Fetch 全域暂停下 pause 回应失败被 catch(_){} 静默吞——页面请求
//     永久 paused 挂死且零痕迹。修复后失败留痕（console + AppLogger）。
// B7：漏订阅 Page.interstitialShown / Network.eventSourceMessageReceived
//     ——Chrome 拦截页/SSE 错误无痕迹，_lastLoaded 误判"已加载"。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 读取 lib 源码：主文件 + 同名 `_` 前缀 part 拼接（库拆分后按整库断言）。
Future<String> readLibSource(String relPath) async {
  final base = File('lib/$relPath');
  var out = await base.readAsString();
  final stem = relPath.split('/').last.replaceAll('.dart', '');
  final parts = base.parent
      .listSync()
      .whereType<File>()
      .where((f) {
        final name = f.uri.pathSegments.last;
        return name.startsWith('${stem}_') && name.endsWith('.dart');
      })
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  for (final f in parts) {
    out += await f.readAsString();
  }
  return out;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('B1 重连对账门禁与清缓冲', () {
    test('_reconcileReconnectedPage 同步 URL 前过 gate 且命中即置 _urlBlocked', () async {
      final src = await readLibSource(
        'browser/browser_service_cdp_reconnect.dart',
      );
      // 对账函数存在且持 gate 判定。
      expect(src.contains('Future<void> _reconcileReconnectedPage'), isTrue);
      final start = src.indexOf('Future<void> _reconcileReconnectedPage');
      final seg = src.substring(start, start + 3000);
      expect(seg.contains('final gate = await gateUrl(actual);'), isTrue,
          reason: 'B1：同步 URL 前必须过 gateUrl 门禁');
      expect(seg.contains('_urlBlocked = true;'), isTrue,
          reason: 'B1：命中非 http(s)/私网判定须置 _urlBlocked');
      expect(seg.contains('_urlBlocked = false;'), isTrue);
      // 命中门禁须清当页缓冲（旧页 console/network 证据不得串归因新 URL）。
      expect(seg.contains('_clearPageBuffersKeepFrom'), isTrue,
          reason: 'B1：门禁命中须清当页缓冲（与 _handleMainNavUrl 同口径）');
    });
  });

  group('B4 长 await 换连复检', () {
    test('click/fileChooser 前置 null 复检走可读约定', () async {
      final src = await readLibSource('browser/browser_service_input.dart');
      expect(src.contains("if (_cdp == null) throw StateError('浏览器连接已复位，请重试');"),
          isTrue,
          reason: 'B4：长 await 后不得裸 _cdp! 崩溃');
    });

    test('堆快照/traceEnd/idbInspect 长 await 后有 null 防护且 traceEnd finally 清挂起态',
        () async {
      final heap = await readLibSource('browser/browser_service_heapprofile.dart');
      expect(heap.contains('连接已复位'), isTrue,
          reason: 'B4：堆快照长 await 后须走"连接已复位"约定');
      final device = await readLibSource('browser/browser_service_device.dart');
      expect(device.contains('连接已复位'), isTrue,
          reason: 'B4：traceEnd/idbInspect 长 await 后须走"连接已复位"约定');
      final src = await readLibSource('browser/browser_service_device.dart');
      expect(RegExp(r'finally\s*\{[^}]*_traceStreaming\s*=\s*false').hasMatch(src),
          isTrue,
          reason: 'B4：traceEnd 异常路径 finally 必须清 _traceStreaming 挂起态');
    });
  });

  group('B5 Fetch pause 回应失败留痕', () {
    test('sendViaCdp catch 分支不再静默（console/日志双留痕）', () async {
      final src = await readLibSource('browser/browser_service_network.dart');
      final start = src.indexOf('void sendViaCdp');
      expect(start, greaterThan(0));
      final seg = src.substring(start, start + 1200);
      // 此前外层 catch(_){} 静默吞错；修复后外层绑定错误对象并双留痕。
      expect(RegExp(r'catch \(e\) \{').hasMatch(seg), isTrue,
          reason: 'B5：pause 回应失败须绑定错误对象（不得再 catch(_) 静默）');
      expect(seg.contains('AppLogger.instance.error'), isTrue,
          reason: 'B5：失败须写日志');
      expect(seg.contains('console.pushText'), isTrue,
          reason: 'B5：失败须在 console 留痕（页面侧可观测）');
      expect(seg.contains('保持 paused'), isTrue);
    });
  });

  group('B7 拦截页/SSE 错误订阅', () {
    test('Page.interstitialShown 与 Network.eventSourceMessageReceived 有处理分支',
        () async {
      final src = await readLibSource('browser/browser_service_cdp_handler.dart');
      expect(src.contains("method == 'Page.interstitialShown'"), isTrue);
      expect(src.contains("method == 'Network.eventSourceMessageReceived'"), isTrue);
      // 拦截页分支须影响加载判定（不得留 _lastLoaded=true 的"已加载"误判）。
      final i = src.indexOf("method == 'Page.interstitialShown'");
      final seg = src.substring(i, i + 1500);
      expect(seg.contains('_lastLoaded'), isTrue,
          reason: 'B7：拦截页须修正加载判定');
      expect(seg.contains('_urlBlocked') || seg.contains('urlBlocked'), isTrue,
          reason: 'B7：拦截页须置门禁/拒绝态');
    });
  });
}