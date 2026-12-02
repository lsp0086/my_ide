import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/mobile_bridge/mobile_bridge_api.dart';
import 'package:my_ide/ai/mobile_bridge/mobile_bridge_server.dart';

/// A2 回归：MobileBridge start/stop 竞态防护。
/// 并发 start 单飞不空断言；stop 后重启 isRunning 恢复；
/// stop 期间仅关入口快照，不误关交错 start 的新实例。

class _Read implements MobileReadSource {
  @override
  Future<Map<String, dynamic>> bootstrap(String sessionToken) async => {
    'projects': [],
    'models': [],
  };

  @override
  Future<Map<String, dynamic>?> session(String id) async => null;

  @override
  Future<Map<String, dynamic>> models() async => {'models': []};
}

class _Write implements MobileWriteSink {
  @override
  Future<void> send(String sessionId, String text,
      {List<Map<String, dynamic>> attachments = const []}) async {}

  @override
  Future<String> newChat(String projectRoot,
      {String? model, String? text}) async =>
      'n1';

  @override
  Future<void> resolveApproval(String approvalId, bool approve) async {}

  @override
  Future<void> stop(String sessionId) async {}
}

void main() {
  test('并发 start 单飞：不抛空断言且两次返回同一端口', () async {
    final bridge = MobileBridge(read: _Read(), write: _Write());
    try {
      final results = await Future.wait([
        bridge.start(0),
        bridge.start(0),
        bridge.start(0),
      ]);
      expect(results[0].port, results[1].port);
      expect(results[1].port, results[2].port);
      expect(bridge.isRunning, isTrue);
    } finally {
      await bridge.stop();
    }
  });

  test('stop→start 交错：重启后 isRunning 为 true 且可再次停机', () async {
    final bridge = MobileBridge(read: _Read(), write: _Write());
    final first = await bridge.start(0);
    expect(bridge.isRunning, isTrue);
    // stop 不等待完成；让一拍事件循环使 stop 先完成摘牌（_closed=true、
    // _server 摘字段），再 start（模拟面板快速关-开的真实交错）。
    final stopping = bridge.stop();
    await Future<void>.delayed(Duration.zero);
    final restarted = await bridge.start(0);
    expect(bridge.isRunning, isTrue);
    await stopping;
    expect(first.port, isNot(restarted.port));
    // 修复前：stop 末尾读字段会把新 server 关掉并置空，此处为 false。
    expect(bridge.isRunning, isTrue);
    await bridge.stop();
    expect(bridge.isRunning, isFalse);
  });

  test('stop 后 isRunning 为 false 且可重新 start', () async {
    final bridge = MobileBridge(read: _Read(), write: _Write());
    await bridge.start(0);
    await bridge.stop();
    expect(bridge.isRunning, isFalse);
    final again = await bridge.start(0);
    expect(bridge.isRunning, isTrue);
    expect(again.port, greaterThan(0));
    await bridge.stop();
  });
}
