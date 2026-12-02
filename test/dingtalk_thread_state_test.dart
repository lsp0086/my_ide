// A4-3 / A4-4 回归：
// - A4-3 钉钉 thread 状态三 map（webhook/expire/type）各自按上限独立
//   逐出 → 键位漂移：type 条目被单独逐出后，webhook 过期走 REST 兜底
//   误判 isSingle=false 按群聊发 staffId 失败。修复后合并为单一
//   _BoundThread struct map，同键整体写入/逐出/查询；过期仅摘 webhook
//   票据，type 保留供 REST 兜底单聊路由。
// - A4-4 出站回显防护误杀同文消息：回显判定此前对所有入站生效，用户
//   在同会话发送与机器人最近 200 条出站完全同文的文本（如"好的"）被
//   静默丢弃。修复后回显判定仅对机器人自身 senderId（chatbotUserId，
//   帧缺失时用学习值比对）的入站帧生效，真实用户 sender 恒不判回显。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:my_ide/ai/dingtalk_connector.dart';
import 'package:my_ide/ai/remote_channel.dart';

/// 记录 REST 发送目标与负载的假 client（oauth2 换 token 正常应答）。
class _RecordingRestHttp implements http.Client {
  final requests = <({Uri url, Map<String, dynamic> body})>[];

  @override
  Future<http.Response> post(
    Uri url, {
    Map<String, String>? headers,
    Object? body,
    Encoding? encoding,
  }) async {
    final decoded =
        body is String ? jsonDecode(body) as Map : <String, dynamic>{};
    requests.add((url: url, body: Map<String, dynamic>.from(decoded)));
    if (url.path.contains('oauth2/accessToken')) {
      return http.Response(
        jsonEncode({'expireIn': 7200, 'accessToken': 'tk-a43'}),
        200,
        headers: const {'content-type': 'application/json'},
      );
    }
    return http.Response(
      jsonEncode({'errcode': 0, 'errmsg': 'ok'}),
      200,
      headers: const {'content-type': 'application/json'},
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('测试桩未实现：${invocation.memberName}');
}

void main() {
  test('A4-3 webhook 过期后 REST 兜底仍按单聊路由（type 不随票据丢失）',
      () async {
    final fake = _RecordingRestHttp();
    final conn = DingTalkConnector(
      clientId: 'ck',
      clientSecret: 'cs',
      onMessage: (_) {},
      httpClient: fake,
    );
    addTearDown(conn.close);
    await conn.connect(() {});

    // 先灌 499 条无关会话（type-only），再登记目标会话（单聊 + webhook
    // 票据 100ms 后过期）——目标条目保持最末插入位，容量逐出碰不到它。
    for (var i = 0; i < 499; i++) {
      conn.handleCallbackDataForTest({
        'msgId': 'm-flood-$i',
        'conversationType': '0',
        'conversationId': 'cid-flood-$i',
        'senderStaffId': 'staff-flood-$i',
        'text': {'content': 'hi $i'},
        'chatbotUserId': 'bot-1',
      });
    }
    final webhookExpire =
        DateTime.now().add(const Duration(milliseconds: 100));
    conn.handleCallbackDataForTest({
      'msgId': 'm-target',
      'conversationType': '1',
      'conversationId': 'cid-single',
      'senderStaffId': 'staff-single',
      'text': {'content': 'seed'},
      'sessionWebhook': 'http://127.0.0.1:1/webhook',
      'sessionWebhookExpiredTime': webhookExpire.millisecondsSinceEpoch,
      'chatbotUserId': 'bot-1',
    });
    expect(conn.threadStateSizeForTest, 500,
        reason: 'A4-3：单 struct map 容量 500');
    // 等票据过期，再写一条触发过期清理（新口径：摘 webhook 票据、保 type）。
    await Future<void>.delayed(const Duration(milliseconds: 200));
    conn.handleCallbackDataForTest({
      'msgId': 'm-trigger',
      'conversationType': '0',
      'conversationId': 'cid-trigger',
      'senderStaffId': 'staff-trigger',
      'text': {'content': 'trigger'},
      'chatbotUserId': 'bot-1',
    });

    // 发送：webhook 已过期 → REST 兜底。type 保留 → 单聊 oToMessages
    //（userIds=[staff-single]）；旧三 map 实现在键位漂移下会把 type 单独
    // 逐出误判群聊（groupMessages + openConversationId=staffId 必失败）。
    await conn.send(RemoteOutbound(threadId: 'staff-single', text: '回复'));
    final rest = fake.requests
        .where((r) => r.url.path.contains('robot/'))
        .toList();
    expect(rest, hasLength(1));
    expect(rest.single.url.path, contains('oToMessages/batchSend'),
        reason: 'A4-3：type 同键保留，REST 兜底按单聊 oToMessages 路由');
    expect((rest.single.body['userIds'] as List).single, 'staff-single');
  });

  test('A4-3 源码口径：三 map 已合并为单一 _BoundThread struct', () {
    final src =
        File('lib/ai/dingtalk_connector.dart').readAsStringSync();
    expect(src.contains('_webhookByThread'), isFalse);
    expect(src.contains('_webhookExpireByThread'), isFalse);
    expect(src.contains('_typeByThread'), isFalse,
        reason: 'A4-3：三 map 独立逐出即键位漂移，必须整体迁移');
    expect(src.contains('class _BoundThread'), isTrue);
    expect(src.contains('final Map<String, _BoundThread> _threadState'),
        isTrue);
  });

  test('A4-4 用户同文消息不判回显；机器人自身帧（学习 id）仍判回显', () async {
    final inbounds = <RemoteInbound>[];
    final conn = DingTalkConnector(
      clientId: 'ck',
      clientSecret: 'cs',
      onMessage: inbounds.add,
      httpClient: _RecordingRestHttp(),
    );
    addTearDown(conn.close);
    await conn.connect(() {});
    // 先由带 chatbotUserId 的帧学习机器人自身 senderId（bot-1）。
    conn.handleCallbackDataForTest({
      'msgId': 'm-seed',
      'conversationType': '0',
      'conversationId': 'cid-echo',
      'senderStaffId': 'staff-1',
      'text': {'content': 'seed'},
      'chatbotUserId': 'bot-1',
    });
    // 机器人发送"好的"（出站登记）。
    await conn.send(RemoteOutbound(threadId: 'cid-echo', text: '好的'));
    // 用户在同一会话发送与出站完全同文的"好的"：senderId（staff-9）≠
    // 机器人 id → 恒不判回显，不得静默丢弃（A4-4 缺陷点）。
    conn.handleCallbackDataForTest({
      'msgId': 'm-user',
      'conversationType': '0',
      'conversationId': 'cid-echo',
      'senderStaffId': 'staff-9',
      'text': {'content': '好的'},
      // chatbotUserId 缺失帧：修复前命中出站登记被误吞。
    });
    expect(inbounds.map((e) => e.text), contains('好的'),
        reason: 'A4-4：用户 sender 恒不判回显，同文消息不再误吞');
    // 机器人自身帧（chatbotUserId 缺失但 senderId 命中学习值 bot-1）：
    // 命中出站登记仍判回显丢弃（D6-M6 二级防护不回归）。
    conn.handleCallbackDataForTest({
      'msgId': 'm-bot-echo',
      'conversationType': '0',
      'conversationId': 'cid-echo',
      'senderStaffId': 'bot-1',
      'text': {'content': '好的'},
    });
    expect(inbounds.map((e) => e.text), ['seed', '好的'],
        reason: 'D6-M6：机器人自身 senderId 命中出站登记仍过滤（自激回环防护）'
            '；seed 与用户同文「好的」均已入站，机器人回显帧被滤');
  });
}
