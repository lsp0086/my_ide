// A4-5 回归：飞书 WS 分片帧 message_id 缺省（trim 后空串）时，不同事件
// 的分片此前共用空串键的同一组包 buffer 互相覆盖，凑满 sum 即把不相干
// 分片拼成垃圾 payload 派发。修复后空 msgId 分片直接丢弃（ack + warn），
// 不进组包 map。harness 复制 feishu_ws_frame_test 的假 WS server 模式。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:my_ide/ai/feishu_ws_client.dart';

/// C3 测试桩：endpoint 申请直接下发本地 WS 地址（取自 feishu_ws_frame_test）。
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
  test('A4-5 msgId 缺省分片丢弃：不共用空串 buffer 拼垃圾 payload', () async {
    final ackPayloads = <String>[];
    final events = <Map<String, dynamic>>[];
    final server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((req) async {
      final sock = await WebSocketTransformer.upgrade(req);
      sock.listen((d) {
        try {
          final f = decodeFrame(Uint8List.fromList((d as List).cast<int>()));
          if (f.payload != null) ackPayloads.add(utf8.decode(f.payload!));
        } catch (_) {}
      }, onDone: () {}, onError: (_) {});
      // 两帧不同"事件"的分片都没有 message_id header（header 缺省场景）。
      // 旧实现共用空串键 buffer：{0:'{"evil":', 1:'1}'} 凑满 sum=2 →
      // 拼出一个从不存在的假事件派发；修复后分片直接丢弃。
      FeishuWsFrame frame(int seq, String part) => FeishuWsFrame()
        ..seqId = 10 + seq
        ..logId = 1
        ..service = 1
        ..method = 1
        ..headers = [
          FeishuWsHeader('type', 'event'),
          FeishuWsHeader('sum', '2'),
          FeishuWsHeader('seq', '$seq'),
          // message_id header 整体缺省 → msgId 空串。
        ]
        ..payload = Uint8List.fromList(utf8.encode(part));
      sock.add(encodeFrame(frame(0, '{"evil":')));
      sock.add(encodeFrame(frame(1, '1}')));
    });
    addTearDown(() async {
      await server.close(force: true);
    });

    final c = FeishuWsClient(
      appId: 'a',
      appSecret: 'b',
      onEvent: events.add,
      httpClient: _EndpointFakeHttp('ws://127.0.0.1:${server.port}'),
    );
    addTearDown(c.dispose);
    await c.start();
    // 留足处理窗口：修复前空串 buffer 已凑齐派发假事件。
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(events, isEmpty,
        reason: 'A4-5：msgId 缺省分片必须丢弃，不得拼出垃圾 payload 派发');
    expect(c.fragmentCountForTest, 0,
        reason: 'A4-5：空 msgId 分片不得进组包 map');
    // 无效分片 ack（对齐 D21「无效帧 ack 停重投」口径），服务端不无限重投。
    expect(
      ackPayloads.where((p) => p.contains('"code":200')).length,
      greaterThanOrEqualTo(2),
      reason: 'A4-5：丢弃分片须回 ack，服务端停止重投',
    );
  });
}
