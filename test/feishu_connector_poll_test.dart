// 飞书轮询翻页中断回归：第 2 页传输断连时，第 1 页已收集消息的去重键
// 必须回滚（_seen.remove），否则下轮重拉被去重挡住、消息永久丢失。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/feishu_connector.dart';
import 'package:my_ide/ai/remote_channel.dart';

void main() {
  test('翻页中途连接断开：已收集消息下轮重拉可重新投递', () async {
    var page1Served = 0;
    final server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((req) async {
      req.response.headers.contentType = ContentType.json;
      if (req.uri.path.endsWith('tenant_access_token/internal')) {
        req.response.write(
          jsonEncode({
            'code': 0,
            'tenant_access_token': 'tk-1',
            'expire': 7200,
          }),
        );
        await req.response.close();
        return;
      }
      if (req.uri.path.startsWith('/open-apis/im/v1/messages') &&
          req.uri.queryParameters['container_id'] == 'oc_1') {
        if (req.uri.queryParameters['page_token'] == 'p2') {
          // 第 2 页：模拟网关断连——不带响应字节直接销毁连接。
          final socket = await req.response.detachSocket();
          socket.destroy();
          return;
        }
        page1Served++;
        req.response.write(
          jsonEncode({
            'code': 0,
            'data': {
              'items': [
                {
                  'message_id': 'om_1',
                  'msg_type': 'text',
                  'create_time': '1700000000001',
                  'body': {
                    'content': jsonEncode({'text': '消息1'}),
                  },
                  'sender': {'id': 'u1', 'sender_type': 'user'},
                },
              ],
              // 首页强制翻页（has_more + p2），次页单页收尾。
              'has_more': page1Served == 1,
              'page_token': page1Served == 1 ? 'p2' : '',
            },
          }),
        );
        await req.response.close();
        return;
      }
      req.response.statusCode = 404;
      await req.response.close();
    });
    addTearDown(() async {
      await server.close(force: true);
    });

    final received = <RemoteInbound>[];
    final conn = FeishuConnector(
      appId: 'a',
      appSecret: 'b',
      onMessage: received.add,
      host: 'http://127.0.0.1:${server.port}',
    );
    addTearDown(conn.close);
    await conn.connect(() {});

    // 第 1 轮：第 2 页断连 → 异常上抛（第 1 页收集到的 om_1 未派发、
    // 水位未推进）。修复前 om_1 的去重键留在 _seen，第 2 轮被去重丢弃。
    await expectLater(conn.pollOnce(chatId: 'oc_1'), throwsA(anything));
    expect(received, isEmpty, reason: '断连轮未派发任何消息');

    // 第 2 轮：单页收尾，om_1 应重新投递而非被 _seen 拦截。
    final out = await conn.pollOnce(chatId: 'oc_1');
    expect(out.map((m) => m.messageId), ['om_1']);
    expect(received.map((m) => m.messageId), ['om_1']);
  });

  test('长连接退避只在稳定连接 30s 后重置（飞书/钉钉源码口径）', () {
    for (final path in const [
      'lib/ai/feishu_ws_client.dart',
      'lib/ai/dingtalk_connector.dart',
    ]) {
      final src = File(path).readAsStringSync();
      expect(
        src,
        contains('final connectedAt = DateTime.now();'),
        reason: '$path 连接一建立就重置退避会导致断线风暴（2s 恒定重连）',
      );
      expect(
        src,
        contains('difference(connectedAt)'),
        reason: '$path 须按连接存活时长决定是否重置退避',
      );
      expect(
        src,
        contains('Duration(seconds: 30)'),
        reason: '$path 稳定连接门槛 30s',
      );
      expect(
        src,
        contains('_maxBackoffSeconds = 60'),
        reason: '$path 退避上限 60s，避免无限增长',
      );
      expect(
        src,
        contains('_backoffSeconds * 2 > _maxBackoffSeconds'),
        reason: '$path 每次断开后按 2→4→8…递增，到上限封顶',
      );
    }
  });
}
