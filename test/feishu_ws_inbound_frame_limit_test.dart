// E3 回归：WS 入站帧无大小上限——await for (final data in ws) 后
// Uint8List.fromList(data) 全量进内存，decodeFrame 内 d.sublist 再复制一份
// （双倍放大），异常 endpoint 下发巨型帧可撑爆内存（_fragmentMaxEntries 只
// 限分片条目数）。修复：帧长超 16MB 直接断连并走既有退避重连通道。
// 单测用小阈值触发同一路径，避免真分配 16MB 帧。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:my_ide/ai/feishu_ws_client.dart';

/// 测试桩：endpoint 申请直接下发本地 WS 地址。
class _EndpointFakeHttp implements http.Client {
  _EndpointFakeHttp(this.endpointUrl);

  final String endpointUrl;

  @override
  Future<http.Response> post(
    Uri url, {
    Map<String, String>? headers,
    Object? body,
    Encoding? encoding,
  }) async {
    return http.Response(
      jsonEncode({
        'code': 0,
        'msg': 'ok',
        'data': {'URL': endpointUrl, 'service_id': 1},
      }),
      200,
      headers: const {'content-type': 'application/json'},
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('测试桩未实现：${invocation.memberName}');
}

void main() {
  final sockets = <WebSocket>[];

  tearDown(() {
    FeishuWsClient.inboundFrameLimitForTest = null;
    for (final s in sockets) {
      s.close().ignore();
    }
    sockets.clear();
  });

  test('E3 巨型入站帧：断连并自动重连，后续正常帧仍派发', () async {
    FeishuWsClient.inboundFrameLimitForTest = 4096;
    var connections = 0;
    final events = <Map<String, dynamic>>[];
    final states = <FeishuWsState>[];
    final server = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      final sock = await WebSocketTransformer.upgrade(req);
      sockets.add(sock);
      connections++;
      if (connections == 1) {
        // 首个连接下发超大帧（payload 64KB > 4KB 阈值）。
        final giant = FeishuWsFrame()
          ..seqId = 1
          ..logId = 1
          ..service = 1
          ..method = 1
          ..headers = [
            FeishuWsHeader('type', 'event'),
            FeishuWsHeader('message_id', 'giant-1'),
            FeishuWsHeader('sum', '1'),
          ]
          ..payload = Uint8List(64 * 1024);
        sock.add(encodeFrame(giant));
        return;
      }
      // 重连后的连接下发一帧正常事件：证明重连通道恢复且小帧不受影响。
      final normal = FeishuWsFrame()
        ..seqId = 2
        ..logId = 1
        ..service = 1
        ..method = 1
        ..headers = [
          FeishuWsHeader('type', 'event'),
          FeishuWsHeader('message_id', 'normal-2'),
          FeishuWsHeader('sum', '1'),
        ]
        ..payload = Uint8List.fromList(
            utf8.encode('{"schema":"2.0","header":{},"event":{"ok":true}}'));
      sock.add(encodeFrame(normal));
    });

    final c = FeishuWsClient(
      appId: 'a',
      appSecret: 'b',
      onEvent: events.add,
      onState: (s, _) => states.add(s),
      httpClient: _EndpointFakeHttp('ws://127.0.0.1:${server.port}'),
    );
    addTearDown(c.dispose);
    await c.start();

    // 巨型帧 → 断连 → 退避 2s 后重连 → 正常帧派发。
    final deadline = DateTime.now().add(const Duration(seconds: 12));
    while (events.isEmpty && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(connections, greaterThanOrEqualTo(1),
        reason: '前置条件：首个连接必须已建立');
    expect(
      connections,
      greaterThanOrEqualTo(2),
      reason: 'E3：超大帧必须断连并自动重连（重连通道生效）',
    );
    expect(events, hasLength(1),
        reason: 'E3：巨型帧不得派发，重连后的正常帧才派发');
    expect((events.first['event'] as Map)['ok'], true);
    // 断连重连必须经过 disconnected 状态（既有重连通道，而非静默丢弃）。
    expect(states, contains(FeishuWsState.disconnected));
  });
}